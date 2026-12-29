import BismuthCore
import llama

/// A round with a drafter: the drafter guesses ahead, the model reads the last token and the guesses in one batch, and the reply's
/// own sampler picks at each batch index until it disagrees. Only picked tokens are written, so the sampler sees the same
/// sequence as when writing one token at a time.
enum DraftRound {
    /// How many guesses a round may make: never past the reply limit or the context.
    static func allowed(planned: Int, generated: Int, limit: Int, position: Int, contextLength: Int) -> Int {
        // A round writes up to one token more than it guesses, and its batch is the last token plus the guesses.
        max(0, min(planned, limit - generated - 1, contextLength - position - 1))
    }

    struct Outcome {
        /// The tokens sent in this round.
        var written: [llama_token]
        var last: llama_token?
        /// Why the reply ends, nil when it goes on with `last`, which is not decoded yet.
        var stop: StopReason?
        /// How many of the batch's tokens (the last token plus the guesses) stay in the cache.
        var keep: Int
    }

    /// `sample(i)` picks at batch index i; `write` sends one token and returns false once cancelled.
    static func check(guesses: [llama_token], generated: Int, limit: Int, sample: (Int) -> llama_token,
                      isEnd: (llama_token) -> Bool, write: (llama_token) -> Bool) -> Outcome {
        var written: [llama_token] = []
        func outcome(_ stop: StopReason?, keep: Int) -> Outcome {
            Outcome(written: written, last: written.last, stop: stop, keep: keep)
        }
        // Index i is reached only when the first i guesses were right, so the batch up to i is what was written.
        for i in 0...guesses.count {
            if generated + i >= limit { return outcome(.maxTokens, keep: i + 1) }
            let pick = sample(i)
            if isEnd(pick) { return outcome(.endOfText, keep: i + 1) }
            written.append(pick)
            if !write(pick) { return outcome(.cancelled, keep: i + 1) }
            if i == guesses.count || pick != guesses[i] { break }
        }
        return outcome(nil, keep: written.count)
    }
}

/// What the drafter did in one reply.
struct DraftTally {
    var drafted = 0
    var accepted = 0
    /// The round in progress, costed when the next one starts: the model's compute is only waited for at its next pick.
    fileprivate var open: (guesses: Int, tokens: Int, start: ContinuousClock.Instant)?
}

/// What the drafter does when a prompt is about to be read: cut to `position`, going on with `state`.
struct DrafterAlignment: Equatable {
    enum State: Equatable {
        /// The one it has, which belongs to the end of what it covers.
        case live
        /// The checkpoint's mark's.
        case checkpoint
        /// Zeros: nothing was saved for this point.
        case unknown
    }

    var position: Int
    var state: State
    /// False when the checkpoint's mark no longer vouches for the drafter's cache.
    var keepsCheckpoint: Bool

    /// `reused` positions of the model's cache are kept (or restored from the checkpoint), and `shared` is how many the new
    /// prompt has in common with what the cache held before. The drafter covers `length`. `checkpoint` is the position of
    /// the checkpoint's mark, which is there only while the drafter's cache holds the checkpoint's tokens: without it, the
    /// drafter is known to hold the right tokens only as far as `shared`.
    static func plan(reused: Int, shared: Int, length: Int, checkpoint: Int?) -> DrafterAlignment {
        guard reused > 0, reused <= shared || checkpoint == reused else {
            return DrafterAlignment(position: 0, state: .unknown, keepsCheckpoint: false)
        }
        let state: State = length < reused ? .live : checkpoint == reused ? .checkpoint : length == reused ? .live : .unknown
        return DrafterAlignment(position: reused, state: state, keepsCheckpoint: checkpoint.map { $0 <= reused } ?? false)
    }
}

extension LlamaGeneration {
    /// Cuts the drafter's cache to what the model's holds as a prompt is about to be read (see `DrafterAlignment`).
    func alignDrafter(reused: Int, shared: Int) {
        guard let drafter else { return }
        let plan = DrafterAlignment.plan(reused: reused, shared: shared, length: drafter.length, checkpoint: checkpointMark?.position)
        let mark: DraftMark? = switch plan.state {
        case .live: drafter.mark()
        case .checkpoint: checkpointMark
        case .unknown: nil
        }
        drafter.rewind(to: plan.position, mark: mark)
        if !plan.keepsCheckpoint { checkpointMark = nil }
    }

    /// Decodes `token`, the last one written, which belongs at position `next`, with the drafter's guesses after it. Rounds
    /// go on for as long as there are guesses. Returns why the reply ends, or nil once a lone token has been decoded and
    /// the next one is to be sampled from it.
    func writeAhead(after token: llama_token, drafter: any Drafter, sampler: UnsafeMutablePointer<llama_sampler>,
                    media: (prompt: MediaPrompt, vision: VisionSupport)?, next: inout Int, generated: Int, limit: Int,
                    tally: inout DraftTally, isCancelled: () -> Bool,
                    write: (llama_token) -> Bool) throws -> StopReason? {
        var token = token
        var generated = generated
        while true {
            let start = ContinuousClock.now
            if let round = tally.open {
                draftPlanner.record(count: round.guesses, tokens: round.tokens,
                                    milliseconds: round.start.duration(to: start).seconds * 1000)
                tally.open = nil
            }
            let count = DraftRound.allowed(planned: drafter.fixedGuesses ?? draftPlanner.next, generated: generated, limit: limit, position: next,
                                           contextLength: contextLength)
            var guesses = count > 0 ? drafter.draft(after: token, at: next, count: count) : []
            var batch = [token] + guesses
            var full = false
            if !guesses.isEmpty {
                do { try decode(batch, from: next, logitsOnLast: true, logitsOnAll: true) } catch DecodeError.noKVSlot {
                    // No room for the guesses: the token alone may still fit.
                    (guesses, batch, full) = ([], [token], true)
                }
            }
            if guesses.isEmpty {
                try decodeOne(token, at: next)
                _ = drafter.follow(tokens: batch[...], from: next)
                cachedItems.append(.token(token))
                next += 1
                // Only a drafter without a fixed count is planned for.
                if !full, drafter.fixedGuesses == nil { tally.open = (0, 1, start) }
                return nil
            }

            // A cancel that came while drafting or decoding lands before anything is picked.
            let outcome = isCancelled()
                ? DraftRound.Outcome(written: [], last: nil, stop: .cancelled, keep: 1)
                : DraftRound.check(guesses: guesses, generated: generated, limit: limit,
                                   sample: { pick(sampler, at: Int32($0)) },
                                   isEnd: { llama_vocab_is_eog(model.vocab, $0) }, write: write)
            generated += outcome.written.count
            tally.drafted += guesses.count
            tally.accepted += zip(outcome.written, guesses).prefix { $0 == $1 }.count

            let kept = batch[0..<outcome.keep]
            // Straight after the model's decode of this batch, before its cache changes.
            _ = drafter.follow(tokens: kept, from: next)
            cachedItems += kept.map { .token($0) }
            next += kept.count
            var reread = false
            if kept.count < batch.count, !rollBack(to: next) {
                if outcome.stop == nil {
                    reread = true
                    if try !readAgain(media: media, isCancelled: isCancelled) { return .cancelled }
                } else {
                    cachedItems = []  // the next turn reads again
                }
            }
            if let stop = outcome.stop { return stop }
            guard let last = outcome.last else { return .endOfText }  // unreachable: no stop means something was written
            if next >= contextLength { return .contextFull }
            token = last
            // A re-read's time says nothing about what a round of this size costs.
            if !reread, drafter.fixedGuesses == nil { tally.open = (guesses.count, outcome.written.count, start) }
        }
    }

    /// Drops the model's cache from `position` on. A hybrid model can do that only inside its last batch, as here.
    private func rollBack(to position: Int) -> Bool {
        !failsRollbacks && llama_memory_seq_rm(llama_get_memory(context), 0, llama_pos(position), -1)
    }

    /// Reads `cachedItems` again from the checkpoint or from nothing, for a cache that could not be cut back to them.
    /// Its pictures are those of the reply's own prompt, `media`. The drafter's cache already matches, so nothing is
    /// followed. False when cancelled between batches or pictures: `cachedItems` is then empty, so the next turn reads
    /// from the checkpoint or from nothing.
    private func readAgain(media: (prompt: MediaPrompt, vision: VisionSupport)?, isCancelled: () -> Bool) throws -> Bool {
        EngineState.diagnostic(BenchMTP.rollbackLine)
        rereads += 1
        let items = cachedItems
        cachedItems = []
        llama_memory_seq_rm(llama_get_memory(context), 0, -1, -1)
        var (index, position) = restoreCheckpoint(for: items)
        while index < items.count {
            if isCancelled() { return false }
            var run: [llama_token] = []
            while index < items.count, run.count < batchSize, case .token(let token) = items[index] {
                run.append(token)
                index += 1
            }
            if !run.isEmpty {
                try decode(run, from: position, logitsOnLast: false)
                position += run.count
                continue
            }
            guard let media, let chunk = media.prompt.segments.firstIndex(where: { $0.isImage && $0.items.lowerBound == index })
            else { throw LlamaEngineError(description: "image evaluation failed") }
            let (next, status) = media.vision.evaluate(chunk: chunk, of: media.prompt, context: context, position: position,
                                                       batchSize: batchSize, logitsLast: false)
            switch MediaDecision.decide(status: status, isImage: true, outOfMemory: LlamaRuntime.sawOutOfMemory) {
            case .ok: break
            case .needsReload(let message): throw EngineNeedsReload(message: message)
            case .contextFull: throw DecodeError.noKVSlot
            case .failed: throw Self.imageFailure(status: status, cause: LlamaRuntime.takeLastError())
            }
            position = next
            index += 1
        }
        cachedItems = items
        return true
    }
}
