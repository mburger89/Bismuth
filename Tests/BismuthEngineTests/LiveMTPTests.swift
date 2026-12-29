import Accelerate
import BismuthCore
import BismuthEngineCommon
import Foundation
import Testing
import llama
@testable import BismuthEngine

struct MTPRequestTests {
    @Test func environmentTurnsMTPOff() {
        let asked = MTPParams(path: "mtp-model.gguf")
        #expect(EngineState.mtpRequest(asked, environment: [:]) == asked)
        #expect(EngineState.mtpRequest(asked, environment: ["BISMUTH_ENGINE_MTP": "1"]) == asked)
        #expect(EngineState.mtpRequest(asked, environment: ["BISMUTH_ENGINE_MTP": "0"]) == nil)
        #expect(EngineState.mtpRequest(nil, environment: [:]) == nil)
    }
}

struct MTPLoadTests {
    private struct Failed: Error, Equatable {
        var call: String
    }

    /// Runs `loadModels` with a loader that records its calls and throws for those in `failing`. A "model" is its call.
    private func load(mtp: MTPParams?, failing: Set<String> = []) -> (calls: [String], outcome: Result<String, Error>) {
        var calls: [String] = []
        let outcome = Result {
            let loaded = try EngineState.loadModels(path: "model", mtp: mtp) { path, loadMTP in
                let call = loadMTP ? "\(path)+mtp" : path
                calls.append(call)
                if failing.contains(call) { throw Failed(call: call) }
                return call
            }
            return "\(loaded.model) \(loaded.mtpFile ?? "-") \(loaded.wantsMTP)"
        }
        return (calls, outcome)
    }

    private func error(_ outcome: Result<String, Error>) -> Failed? {
        if case .failure(let error) = outcome { error as? Failed } else { nil }
    }

    @Test func withoutMTPTheModelIsLoadedOnce() {
        let loaded = load(mtp: nil)
        #expect(loaded.calls == ["model"])
        #expect((try? loaded.outcome.get()) == "model - false")
        #expect(load(mtp: nil, failing: ["model"]).calls == ["model"])
    }

    @Test func builtInLayerLoadsWithTheModel() {
        let loaded = load(mtp: MTPParams())
        #expect(loaded.calls == ["model+mtp"])
        #expect((try? loaded.outcome.get()) == "model+mtp - true")
    }

    @Test func builtInLayerThatDoesNotLoadLeavesTheModel() {
        let loaded = load(mtp: MTPParams(), failing: ["model+mtp"])
        #expect(loaded.calls == ["model+mtp", "model"])
        #expect((try? loaded.outcome.get()) == "model - false")
    }

    @Test func modelThatLoadsNeitherWayThrowsTheSecondError() {
        let loaded = load(mtp: MTPParams(), failing: ["model+mtp", "model"])
        #expect(loaded.calls == ["model+mtp", "model"])
        #expect(error(loaded.outcome) == Failed(call: "model"))
    }

    @Test func separateFileIsLoadedBesideTheModel() {
        let loaded = load(mtp: MTPParams(path: "file"))
        #expect(loaded.calls == ["file+mtp", "model"])
        #expect((try? loaded.outcome.get()) == "model file+mtp true")
    }

    @Test func separateFileThatDoesNotLoadLeavesTheModel() {
        let loaded = load(mtp: MTPParams(path: "file"), failing: ["file+mtp"])
        #expect(loaded.calls == ["file+mtp", "model"])
        #expect((try? loaded.outcome.get()) == "model - false")
    }

    @Test func brokenModelBesideAGoodFileIsTriedOnce() {
        let loaded = load(mtp: MTPParams(path: "file"), failing: ["model"])
        #expect(loaded.calls == ["file+mtp", "model"])
        #expect(error(loaded.outcome) == Failed(call: "model"))
    }
}

/// MTP with real models. Gated by `BISMUTH_LIVE=1`; run alone:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 swift test --no-parallel --filter LiveMTPTests`.
/// - `BISMUTH_TEST_MTP_MODEL`: a model with a built-in MTP layer.
/// - `BISMUTH_TEST_MTP_FILE`: an `mtp-*.gguf` of a different model, with a different layer width.
/// - `BISMUTH_TEST_MTP_PAIR_MODEL` and `BISMUTH_TEST_MTP_PAIR_FILE`: a model and its own `mtp-*.gguf`.
/// Each test is skipped when a variable it needs is missing.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveMTPTests {
    static func variable(_ name: String) -> String { ProcessInfo.processInfo.environment[name] ?? "" }
    static var model: String { variable("BISMUTH_TEST_MTP_MODEL") }
    static var otherFile: String { variable("BISMUTH_TEST_MTP_FILE") }
    static var pairModel: String { variable("BISMUTH_TEST_MTP_PAIR_MODEL") }
    static var pairFile: String { variable("BISMUTH_TEST_MTP_PAIR_FILE") }

    /// Loads `path` with `mtp`, checks that a reply arrives and returns what the load reported.
    private static func loadAndReply(_ client: EngineClient, _ path: String, mtp: MTPParams?) async throws -> Bool? {
        let loaded = try await client.load(LoadParams(path: path, contextLength: 8192, kvCache: .f16, gpuLayers: -1, mtp: mtp))
        var sampling = LiveEngineTests.sampling
        sampling.maxTokens = 24
        let (pieces, result) = try await LiveEngineTests.collect(
            await client.generate(LiveEngineTests.request("mtp", "Count from one to ten.", sampling: sampling)))
        #expect(!pieces.isEmpty)
        #expect((result?.generatedTokens ?? 0) > 0)
        let resident = try await client.status().residentBytes
        print("LIVE_MTP asked=\(mtp != nil) active=\(String(describing: loaded.mtpActive)) resident=\(resident / 1_048_576)MiB")
        return loaded.mtpActive
    }

    private static func withClient(_ body: (EngineClient) async throws -> Void) async throws {
        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            try await body(client)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    @Test(.enabled(if: !model.isEmpty)) func mtpLoadsAndReportsActive() async throws {
        try await Self.withClient { client in
            let with = try await Self.loadAndReply(client, Self.model, mtp: MTPParams())
            #expect(with == true)
            let without = try await Self.loadAndReply(client, Self.model, mtp: nil)
            #expect(without == nil)
        }
    }

    @Test(.enabled(if: !model.isEmpty && !otherFile.isEmpty)) func mtpFileOfAnotherModelLeavesTheModelWorking() async throws {
        try await Self.withClient { client in
            let other = try await Self.loadAndReply(client, Self.model, mtp: MTPParams(path: Self.otherFile))
            #expect(other == false)
        }
    }

    /// Also covers freeing: loading again drops the MTP context, the model's context and then both models.
    @Test(.enabled(if: !pairModel.isEmpty && !pairFile.isEmpty)) func mtpFromAFileBesideStarts() async throws {
        try await Self.withClient { client in
            let beside = try await Self.loadAndReply(client, Self.pairModel, mtp: MTPParams(path: Self.pairFile))
            #expect(beside == true)
            let plain = try await Self.loadAndReply(client, Self.pairModel, mtp: nil)
            #expect(plain == nil)
            try await client.unload()
        }
    }

    static let counting = (1...200).map { "\($0)," }.joined(separator: " ")

    /// With MTP the context keeps recurrent-state snapshots, so llama.cpp could drop up to seven tokens where without MTP
    /// the checkpoint is restored. Between turns it isn't done: a turn whose prompt parts from the cache just before its
    /// end reuses the same with and without MTP, after a prompt and after a reply.
    @Test(.enabled(if: !model.isEmpty)) func turnPartingNearTheEndReusesAsWithoutMTP() throws {
        let model = try Self.loadWithMTP()
        let tokenizer = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
        let base = try tokenizer.tokenize(Self.counting).count
        func turn(_ prompt: String, _ maxTokens: Int, _ temperature: Double) -> Turn {
            Turn(prompt: { _ in prompt }, sampling: Self.seeded(maxTokens, temperature: temperature))
        }
        for dropped in 1...DraftPlanner.maximum {
            // The second turn decodes `dropped + 1` new tokens in one batch; the third keeps only the first of them.
            let longer = Self.counting + String(repeating: " red", count: dropped + 1)
            try #require(try tokenizer.tokenize(longer).count == base + dropped + 1)
            for temperature in [0, 0.7] {
                let turns = [turn(Self.counting, 0, temperature), turn(longer, 0, temperature),
                             turn(Self.counting + " red blue", 32, temperature)]
                let on = try Self.expectSame("parting \(dropped)", model, turns)
                #expect((on[2].result.cachedPromptTokens ?? 0) < base)  // restored, not rolled back
                #expect((on[2].result.acceptedTokens ?? 0) > 0)
            }
        }
        for temperature in [0, 0.7] {
            let on = try Self.expectSame("parting after a reply", model,
                                         [turn(Self.counting, 12, temperature), turn(Self.counting + " blue", 32, temperature)])
            let cached = on[1].result.cachedPromptTokens ?? 0
            #expect(cached > 0 && cached < base)
        }
    }

    /// A turn that parts just before the cache's end, with room for a new checkpoint before that point, takes it; a later
    /// turn that goes back to before the point then starts from it.
    @Test(.enabled(if: !model.isEmpty)) func partingNearTheEndTakesTheSameCheckpoint() throws {
        let model = try Self.loadWithMTP()
        let micro = LlamaGeneration.microBatch(hasExperts: model.hasExperts)
        let tokenizer = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
        let base = try tokenizer.tokenize(Self.counting).count
        let first = try #require(LlamaGeneration.checkpointPosition(promptCount: base, reused: 0, microBatch: micro))
        let second = first + micro
        // The second turn's end: far enough for the second checkpoint, too little new for the second turn to take one.
        let end = second + 48
        try #require(end - 32 - base < micro && end - 2 > second + 32 && end + 64 < 2048)
        func counted(_ count: Int, _ tail: String) throws -> String {
            let prompt = Self.counting + String(repeating: " red", count: count - base - 1) + tail
            try #require(try tokenizer.tokenize(prompt).count == count)
            return prompt
        }
        let prompts = [Self.counting, try counted(end, " red"), try counted(end, " blue"), try counted(second + 16, " green")]
        let turns = prompts.map { prompt in Turn(prompt: { _ in prompt }, sampling: Self.seeded(0, temperature: 0)) }
        let on = try Self.expectSame("parting checkpoint", model, turns)
        let cached = on.map { $0.result.cachedPromptTokens ?? 0 }
        print("LIVE_MTP parting checkpoint cached=\(cached) checkpoints \(first), \(second)")
        #expect(on[2].dropped >= 1 && on[2].dropped <= 4)
        #expect(cached == [0, base, first, second])
    }

    /// The drafter in this process, against the model's own greedy choices: it reads what the model decoded, guesses,
    /// leaves no trace of the guessing, and can be rewound.
    @Test(.enabled(if: !model.isEmpty)) func drafterFollowsDraftsAndRewinds() throws {
        try Self.withRawContext { model, context, decode in
            let greedy = try #require(llama_sampler_chain_init(llama_sampler_chain_default_params()))
            llama_sampler_chain_add(greedy, llama_sampler_init_greedy())
            defer { llama_sampler_free(greedy) }

            let generation = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
            let prompt = try generation.tokenize(Self.counting)
            // Longer than one micro-batch, so the hidden states come from several of them.
            try #require(prompt.count > Int(llama_n_ubatch(context)) && prompt.count < 2000)
            // Its own scope: the drafter refers to `context`, so it has to be gone before the deferred frees.
            do {
                let mtp = try #require(MTPDrafter(target: context, targetModel: model, file: nil, contextLength: 2048, kvCache: .f16))
                try decode(prompt, 0)
                #expect(mtp.follow(tokens: prompt[...], from: 0))
                let position = prompt.count
                #expect(mtp.length == position)

                let last = llama_sampler_sample(greedy, context, -1)
                let guesses = mtp.draft(after: last, at: position, count: 4)
                #expect(guesses.count == 4)
                #expect(mtp.length == position)
                #expect(mtp.draft(after: last, at: position, count: 4) == guesses)
                #expect(mtp.draft(after: last, at: position + 1, count: 4).isEmpty)
                #expect(!mtp.follow(tokens: [last][...], from: position + 1))  // a hole
                #expect(mtp.length == position)

                let mark = mtp.mark()
                try decode([last], position)
                #expect(mtp.follow(tokens: [last][...], from: position))
                // Counting is predictable enough that the layer's top guess is what the model writes.
                #expect(llama_sampler_sample(greedy, context, -1) == guesses.first)
                #expect(mtp.length == position + 1)

                mtp.rewind(to: position, mark: mark)
                #expect(mtp.length == position)
                #expect(mtp.draft(after: last, at: position, count: 4) == guesses)

                mtp.reset()
                #expect(mtp.length == 0)
            }
        }
    }

    /// A model loaded with MTP and a bare context over it, as the drafter's target. `decode` reads tokens from a position
    /// on, with logits for the last one.
    private static func withRawContext(
        _ body: (LlamaModel, OpaquePointer, _ decode: ([llama_token], Int) throws -> Void) throws -> Void
    ) throws {
        let model = try loadWithMTP()
        // Deferred blocks run last first: the model outlives both contexts.
        defer { withExtendedLifetime(model) {} }
        var params = LlamaGeneration.contextParams(contextLength: 2048, kvCache: .f16)
        params.n_rs_seq = UInt32(DraftPlanner.maximum)
        let context = try #require(llama_init_from_model(model.pointer, params))
        defer { llama_free(context) }
        let batch = try #require(llama_batch_ext_init(context))
        defer { llama_batch_ext_free(batch) }
        try body(model, context) { tokens, position in
            llama_batch_ext_clear(batch)
            for (i, token) in tokens.enumerated() {
                let index = llama_batch_ext_add_token(batch, 0, token)
                try #require(index >= 0)
                var pos = llama_pos(position + i)
                llama_batch_ext_set_pos(batch, index, &pos)
                llama_batch_ext_set_output_logits(batch, index, i == tokens.count - 1)
            }
            try #require(llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0)
        }
    }

    /// A picture chunk the drafter can't read, here one of another width, after part of it was followed: the whole chunk
    /// goes, and nothing more is followed or guessed until a rewind.
    @Test(.enabled(if: !model.isEmpty)) func aChunkThatCannotBeFollowedStopsTheDrafterUntilARewind() throws {
        try Self.withRawContext { model, context, decode in
            let generation = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
            let prompt = try generation.tokenize(Self.counting)
            let mtp = try #require(MTPDrafter(target: context, targetModel: model, file: nil, contextLength: 2048, kvCache: .f16))
            try decode(prompt, 0)
            try #require(mtp.follow(tokens: prompt[...], from: 0))
            let chunkStart = prompt.count - 8

            let row: [Float] = [0]
            let positions: [llama_pos] = [llama_pos(chunkStart)]
            let followed = row.withUnsafeBufferPointer { row in
                positions.withUnsafeBufferPointer { positions in
                    var chunk = mtmd_helper_embd_batch()
                    chunk.n_tokens = 1
                    chunk.n_embd = 1
                    chunk.n_pos = 1
                    chunk.embd = row.baseAddress
                    chunk.pos = positions.baseAddress
                    return mtp.follow(embeddings: chunk, chunkStart: chunkStart, nextPosition: chunkStart + 20)
                }
            }
            #expect(!followed)
            #expect(mtp.length == chunkStart)
            #expect(!mtp.covers(chunkStart))
            #expect(mtp.draft(after: prompt[chunkStart], at: chunkStart, count: 4).isEmpty)
            #expect(!mtp.follow(tokens: prompt[chunkStart...], from: chunkStart))
            #expect(mtp.length == chunkStart)

            mtp.rewind(to: chunkStart, mark: nil)
            #expect(mtp.covers(chunkStart))
            #expect(mtp.draft(after: prompt[chunkStart], at: chunkStart, count: 4).count == 4)
        }
    }

    /// With room in the cache for one more token but not for a round's batch, the round writes its token alone.
    @Test(.enabled(if: !model.isEmpty)) func aRoundWithoutRoomForItsGuessesWritesTheTokenAlone() throws {
        let model = try Self.loadWithMTP()
        let generation = try LlamaGeneration(model: model, contextLength: 512, kvCache: .f16, wantsMTP: true)
        // The cells are taken up in sequence 1, which only a checkpointed context has.
        try #require(generation.mtp != nil && generation.needsCheckpoints)
        let prompt = Self.chat("Count from one to thirty.")
        let tokens = try generation.tokenize(prompt)
        let filler = generation.contextLength - tokens.count - 1
        try #require(filler > 0)
        let batch = try #require(llama_batch_ext_init(generation.context))
        defer { llama_batch_ext_free(batch) }
        var filled = false
        let result = try generation.run(prompt: prompt, sampling: Self.seeded(20, temperature: 0), isCancelled: { false }) { _ in
            guard !filled else { return }
            filled = true
            // As the first token is sent, before its round: every free cell but one is taken.
            llama_memory_seq_rm(llama_get_memory(generation.context), 1, -1, -1)
            llama_batch_ext_clear(batch)
            for i in 0..<filler {
                let index = llama_batch_ext_add_token(batch, 1, tokens[0])
                var position = llama_pos(i)
                llama_batch_ext_set_pos(batch, index, &position)
            }
            #expect(llama_process(generation.context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0)
        }
        // The first round had no room for its guesses and wrote on; the next had none for its token.
        #expect(result.stopReason == .contextFull)
        #expect(result.generatedTokens == 2)
        #expect(result.draftedTokens == 0)
    }

    // MARK: - Rounds: the same text with MTP as without

    static func chat(_ user: String, system: String? = nil) -> String {
        let head = system.map { "<|im_start|>system\n\($0)<|im_end|>\n" } ?? ""
        return head + "<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    static func seeded(_ maxTokens: Int, temperature: Double = 0.7, presence: Double? = nil) -> Sampling {
        var sampling = LiveEngineTests.sampling
        sampling.maxTokens = maxTokens
        sampling.temperature = temperature
        sampling.presencePenalty = presence
        return sampling
    }

    /// How a run's context is set up. `hiddenState` is a context without a drafter whose hidden states are switched on,
    /// which is all that MTP changes in the model's own computation besides the batch sizes.
    enum Variant { case plain, hiddenState, mtp, dflash }

    struct Turn {
        /// Built from the reply to the turn before (empty for the first).
        var prompt: (String) -> String
        var sampling: Sampling
        var grammar: String?
        /// Cancels once this many pieces have been sent.
        var cancelAfter: Int?
        /// A card turn's render without the card.
        var stablePrefix: String?
        /// A read of the next prompt: nothing is generated.
        var prefillOnly = false
        /// Files the prompt's image markers stand for.
        var pictures: [String] = []
        /// The pictures are a video's frames, two to a moment.
        var video = false
        /// Cancels as soon as a failed rollback has the chat read again.
        var cancelOnReread = false
        /// Once this many pieces have been sent, the drafter loses its cache, as if it had failed: it is left behind the
        /// model, so it follows and guesses nothing for the rest of the reply.
        var loseDrafterAfter: Int?
    }

    struct Reply {
        var prompt = ""
        var text = ""
        /// Every pick, including an end of text.
        var tokens: [llama_token] = []
        /// The highest scores each pick was made from, kept as it was made: a second run need not batch the same way
        /// (the guess counts follow the clock), so its scores may not be the ones behind a pick.
        var scores: [[llama_token_data]] = []
        var result: GenerateResult
        /// How many of the items cached before the turn its prompt does not share: where it parts from the cache.
        var dropped = 0
        /// How often a failed rollback made this turn read its chat again.
        var rereads = 0
        /// Items in the cache after the turn.
        var cached = 0
    }

    /// How many scores are kept of a pick: far more than top-k and the penalty's window reach, and enough for a grammar
    /// that rules out most of the leaders.
    private static let keptScores = 4096

    /// The highest scores of a row over the vocabulary.
    private static func leaders(_ logits: UnsafeBufferPointer<Float>) -> [llama_token_data] {
        var sorted = Array(logits)
        vDSP.sort(&sorted, sortOrder: .descending)
        let least = sorted[min(keptScores, sorted.count) - 1]
        var kept: [llama_token_data] = []
        kept.reserveCapacity(keptScores)
        for (token, logit) in logits.enumerated() where logit >= least {
            kept.append(llama_token_data(id: llama_token(token), logit: logit, p: 0))
        }
        return kept
    }

    /// Runs `turns` in turn on one new context.
    static func run(_ model: LlamaModel, _ variant: Variant, _ turns: [Turn],
                            failRollbacks: Bool = false, vision: VisionSupport? = nil, draft: LlamaModel? = nil,
                            contextLength: Int = 2048) throws -> [Reply] {
        let generation = try LlamaGeneration(model: model, contextLength: contextLength, kvCache: .f16, wantsMTP: variant == .mtp,
                                             dflashModel: variant == .dflash ? try #require(draft) : nil)
        try #require((generation.mtp != nil) == (variant == .mtp))
        try #require((generation.dflash != nil) == (variant == .dflash), "\(generation.dflashFailure ?? "")")
        if variant == .hiddenState { llama_set_embeddings_nextn(generation.context, true, false) }
        generation.failsRollbacks = failRollbacks
        let vocabSize = Int(llama_vocab_n_tokens(model.vocab))
        var replies: [Reply] = []
        for turn in turns {
            let prompt = turn.prompt(replies.last?.text ?? "")
            var text = ""
            var tokens: [llama_token] = []
            var scores: [[llama_token_data]] = []
            var pieces = 0
            let cached = generation.cachedItems
            let inputs: [EngineReply.MediaInput] = turn.video
                ? stride(from: 0, to: turn.pictures.count, by: 2).map { .moment(frames: Array(turn.pictures[$0..<$0 + 2]), merged: true) }
                : turn.pictures.map { .picture($0) }
            let items = try turn.pictures.isEmpty
                ? LlamaGeneration.promptItems(tokens: generation.tokenize(prompt))
                : #require(vision).tokenize(prompt: prompt, inputs: inputs).items
            let dropped = cached.count - LlamaGeneration.commonPrefixLength(cached, items)
            let rereadsBefore = generation.rereads
            generation.observePick = { token, logits in
                scores.append(leaders(UnsafeBufferPointer(start: logits, count: vocabSize)))
                tokens.append(token)
            }
            let result = try generation.run(prompt: prompt, sampling: turn.sampling, grammar: turn.grammar, vision: vision,
                                            inputs: inputs, stablePrefix: turn.stablePrefix,
                                            prefillOnly: turn.prefillOnly,
                                            isCancelled: {
                                                turn.cancelOnReread && generation.rereads > rereadsBefore
                                                    || turn.cancelAfter.map { pieces >= $0 } ?? false
                                            },
                                            emit: {
                                                text += $0
                                                pieces += 1
                                                if pieces == turn.loseDrafterAfter { generation.drafter?.rewind(to: 0, mark: nil) }
                                            })
            let rereads = generation.rereads - rereadsBefore
            // Unforced, every rollback in a round has to work: a re-read costs the speed MTP is for.
            if !failRollbacks { #expect(rereads == 0, "a rollback failed") }
            replies.append(Reply(prompt: prompt, text: text, tokens: tokens, scores: scores, result: result, dropped: dropped,
                                 rereads: rereads, cached: generation.cachedItems.count))
        }
        return replies
    }

    // MARK: Near ties

    /// Scores may differ between two computations of the same thing by float rounding, about 0.01 as measured. A logit
    /// error of 0.03 (three times that) at temperature 0.7 moves a cumulative probability by at most (e^(2×0.03/0.7) − 1)/4,
    /// about 0.022. So two picks under one draw are a near tie only when the draw is this close to the other pick.
    private static let nearTie = 0.025
    /// Rounding keeps the top candidates' scores this close; a wrong cache moves them by whole units.
    private static let roundingBound: Float = 0.05

    /// The largest difference over `a`'s highest scores; infinite when one of them is not among `b`'s.
    private static func largestDifference(_ a: [llama_token_data], _ b: [llama_token_data], top: Int = 8) -> Float {
        let other = Dictionary(uniqueKeysWithValues: b.map { ($0.id, $0.logit) })
        return a.sorted { $0.logit > $1.logit }.prefix(top)
            .map { candidate in other[candidate.id].map { abs($0 - candidate.logit) } ?? .infinity }.max() ?? .infinity
    }

    /// The draw that seed `seed` makes for pick number `index`, found by asking llama's own sampler which side of a split
    /// it falls on.
    private static func draw(seed: UInt32, index: Int) throws -> Double {
        let dist = try #require(llama_sampler_init_dist(seed))
        defer { llama_sampler_free(dist) }
        func first(_ sampler: UnsafeMutablePointer<llama_sampler>, split: Double) -> Bool {
            var data = [llama_token_data(id: 0, logit: Float(log(split)), p: 0),
                        llama_token_data(id: 1, logit: Float(log(1 - split)), p: 0)]
            return data.withUnsafeMutableBufferPointer { buffer in
                var array = llama_token_data_array(data: buffer.baseAddress, size: 2, selected: -1, sorted: false)
                llama_sampler_apply(sampler, &array)
                return array.selected == 0
            }
        }
        for _ in 0..<index { _ = first(dist, split: 0.5) }
        var low = 0.0, high = 1.0
        for _ in 0..<22 {
            let middle = (low + high) / 2
            let clone = try #require(llama_sampler_clone(dist))
            defer { llama_sampler_free(clone) }
            if first(clone, split: middle) { high = middle } else { low = middle }
        }
        return (low + high) / 2
    }

    /// Each candidate's share of 0..<1, in the order the draw walks them.
    private static func shares(_ candidates: [llama_token_data]) -> [(token: llama_token, range: Range<Double>)] {
        let highest = Double(candidates.map(\.logit).max() ?? 0)
        let weights = candidates.map { exp(Double($0.logit) - highest) }
        let total = weights.reduce(0, +)
        var low = 0.0
        return zip(candidates, weights).map { candidate, weight in
            defer { low += weight / total }
            return (candidate.id, low..<(low + weight / total))
        }
    }

    /// Shows the two picks made under one draw from two sets of scores, and requires that they are a near tie. When a
    /// sampler cutoff left one pick out of the other run's candidates, it has to be at that cutoff: a shift no larger
    /// than the one between the two runs brings it back, and it is then measured there.
    private static func expectNearTie(_ label: String, _ model: LlamaModel, _ turn: Turn, prompt: String,
                                      history: [llama_token], index: Int, a: (pick: llama_token, scores: [llama_token_data]),
                                      b: (pick: llama_token, scores: [llama_token_data])) throws {
        let u = try draw(seed: try #require(turn.sampling.seed), index: index)
        let difference = largestDifference(a.scores, b.scores)
        #expect(difference <= roundingBound, "\(label): top scores differ by \(difference)")
        try #require(turn.sampling.temperature > 0)
        let generation = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
        let promptItems = LlamaGeneration.promptItems(tokens: try generation.tokenize(prompt))
        /// The run's chain at this pick, of the stages given.
        func chain(_ stages: [LlamaGeneration.SamplerStage]) throws -> SamplerCut.Chain {
            let chain = try LlamaGeneration.buildChain(
                stages, vocabSize: llama_vocab_n_tokens(model.vocab), promptItems: promptItems,
                addGrammar: { if let grammar = turn.grammar { generation.addToolGrammar(grammar, trigger: .pattern(ToolGrammar.triggerPattern), to: $0) } })
            for token in history { llama_sampler_accept(chain, token) }
            return chain
        }
        // All but the draw.
        let stages = Array(LlamaGeneration.samplerStages(turn.sampling, hasGrammar: turn.grammar != nil).dropLast())
        let whole = try chain(stages)
        defer { llama_sampler_free(whole) }
        for (from, other) in [(a, b), (b, a)] {
            let own = try #require(shares(SamplerCut.candidates(from.scores, whole)).first { $0.token == from.pick })
            // The replay has to make the pick the run made, or it says nothing about the run.
            #expect(own.range.lowerBound - 1e-4 <= u && u < own.range.upperBound + 1e-4, "\(label): draw \(u), own \(own.range)")
            var rivals = shares(SamplerCut.candidates(from.scores, whole))
            if !rivals.contains(where: { $0.token == other.pick }) {
                // The cut token's own score has to be close in both runs: the other run picked it, so it has one there.
                let here = try #require(from.scores.first { $0.id == other.pick }, "\(label): \(other.pick) has no score")
                let there = try #require(other.scores.first { $0.id == other.pick }, "\(label): \(other.pick) has no score")
                let moved = abs(here.logit - there.logit)
                print("LIVE_MTP tie \(label) pick=\(index): \(other.pick) own score difference \(moved)")
                #expect(moved <= roundingBound, "\(label): \(other.pick) moved by \(moved)")
                let cut = try #require(try SamplerCut.find(other.pick, in: from.scores, stages: stages, shift: difference, chain: chain))
                let needed = try SamplerCut.shiftNeeded(other.pick, in: from.scores, stages: stages, chain: chain)
                print("LIVE_MTP tie \(label) pick=\(index): \(other.pick) was cut by \(cut.stage), "
                      + "back within a shift of \(difference): \(cut.restored), smallest shift that keeps it "
                      + (needed.map { "\($0)" } ?? "above 1"))
                try #require(SamplerCut.isCutoff(cut.stage) && cut.restored, "\(label): \(other.pick) is not at a cutoff")
                rivals = shares(SamplerCut.candidates(SamplerCut.favouring(other.pick, in: from.scores, by: difference), whole))
            }
            let rival = try #require(rivals.first { $0.token == other.pick }, "\(label): \(other.pick) is not a candidate")
            let distance = max(0, rival.range.lowerBound - u, u - rival.range.upperBound)
            print("LIVE_MTP tie \(label) pick=\(index) draw=\(u) picked \(from.pick) \(own.range), other \(other.pick) "
                  + "\(rival.range), distance \(distance), top difference \(difference)")
            #expect(distance <= nearTie, "\(label): not a near tie, \(distance)")
        }
    }

    /// The first pick at which two replies differ.
    static func firstDifference(_ a: Reply, _ b: Reply) -> Int? {
        a.tokens == b.tokens ? nil : zip(a.tokens, b.tokens).prefix { $0 == $1 }.count
    }

    /// The two replies to one prompt parted at pick `pick`: only a near tie may do that, and only in a seeded run.
    private static func expectTie(_ label: String, _ model: LlamaModel, _ turn: Turn, _ x: Reply, _ y: Reply, pick: Int) throws {
        try #require(turn.sampling.temperature > 0, "\(label): differs at temperature 0, pick \(pick)")
        try #require(pick < min(x.tokens.count, y.tokens.count), "\(label): one reply stopped early, at pick \(pick)")
        try expectNearTie(label, model, turn, prompt: x.prompt, history: Array(x.tokens[..<pick]), index: pick,
                          a: (x.tokens[pick], x.scores[pick]), b: (y.tokens[pick], y.scores[pick]))
    }

    /// Requires `variant` to write what the plain run writes: exactly at temperature 0, and in a seeded run either exactly
    /// or parting from it at a near tie. Every turn given the same prompt in both is checked. Past a tie the two replies
    /// have different histories and are not compared; the temperature-0 runs cover those picks. Returns `variant`'s replies.
    @discardableResult
    static func expectSame(_ label: String, _ model: LlamaModel, _ turns: [Turn], variant: Variant = .mtp,
                                   failRollbacks: Bool = false, vision: VisionSupport? = nil,
                                   draft: LlamaModel? = nil, contextLength: Int = 2048) throws -> [Reply] {
        let off = try run(model, .plain, turns, vision: vision, contextLength: contextLength)
        let on = try run(model, variant, turns, failRollbacks: failRollbacks, vision: vision, draft: draft,
                         contextLength: contextLength)
        let drafted = on.map { $0.result.draftedTokens ?? 0 }
        let accepted = on.map { $0.result.acceptedTokens ?? 0 }
        let cached = on.map { $0.result.cachedPromptTokens ?? 0 }
        print("LIVE_MTP \(label) \(variant) temperature=\(turns[0].sampling.temperature) tokens=\(on.map(\.tokens.count)) "
              + "drafted=\(drafted) accepted=\(accepted) cached=\(cached) same=\(on.map(\.tokens) == off.map(\.tokens))")
        for (index, (x, y)) in zip(off, on).enumerated() {
            try expectSameReply("\(label) turn \(index)", model, turns[index], x, y)
        }
        return on
    }

    /// Requires `y` to be what the plain run wrote as `x`: the same, or parting from it at a near tie.
    static func expectSameReply(_ label: String, _ model: LlamaModel, _ turn: Turn, _ x: Reply, _ y: Reply) throws {
        try #require(x.prompt == y.prompt, "\(label): given different prompts")
        #expect(x.result.cachedPromptTokens == y.result.cachedPromptTokens, "\(label): reused differently")
        guard let pick = firstDifference(x, y) else {
            #expect(x.text == y.text)
            #expect(x.result.stopReason == y.result.stopReason)
            #expect(x.result.generatedTokens == y.result.generatedTokens)
            return
        }
        try expectTie(label, model, turn, x, y, pick: pick)
    }

    private static func expectSameAtBothTemperatures(_ label: String, _ model: LlamaModel,
                                                     _ turns: (Double) -> [Turn]) throws {
        for temperature in [0, 0.7] {
            let on = try expectSame(label, model, turns(temperature))
            #expect((on.compactMap(\.result.acceptedTokens).reduce(0, +)) > 0)
        }
    }

    private static func loadWithMTP() throws -> LlamaModel {
        try LlamaModel(path: Self.model, gpuLayers: -1, loadMTP: true)
    }

    @Test(.enabled(if: !model.isEmpty)) func sameTextPlain() throws {
        try Self.expectSameAtBothTemperatures("plain", Self.loadWithMTP()) { temperature in
            [Turn(prompt: { _ in Self.chat("Explain how a lighthouse works, then count to twenty.") },
                  sampling: Self.seeded(200, temperature: temperature))]
        }
    }

    @Test(.enabled(if: !model.isEmpty)) func sameTextWithToolGrammar() throws {
        let model = try Self.loadWithMTP()
        let system = "You can call tools. To call one, write exactly <tool_call>{\"name\": \"get_weather\", "
            + "\"arguments\": {\"city\": \"...\"}}</tool_call>."
        let turns = { (temperature: Double) in
            [Turn(prompt: { _ in Self.chat("What is the weather in Paris, Tokyo and Cairo? Call the tool once for each.", system: system) },
                  sampling: Self.seeded(200, temperature: temperature),
                  grammar: ToolGrammar.gbnf(for: [], extraNames: ["get_weather"]))]
        }
        try Self.expectSameAtBothTemperatures("grammar", model, turns)
        // The grammar was in play.
        #expect(try Self.run(model, .mtp, turns(0))[0].text.contains("<tool_call>"))
    }

    @Test(.enabled(if: !model.isEmpty)) func sameTextWithPresencePenalty() throws {
        try Self.expectSameAtBothTemperatures("presence", Self.loadWithMTP()) { temperature in
            [Turn(prompt: { _ in Self.chat("Write ten short sentences that each start with the word The.") },
                  sampling: Self.seeded(200, temperature: temperature, presence: 1.0))]
        }
    }

    /// The first turn's long prompt leaves a checkpoint, which the second turn goes back to.
    @Test(.enabled(if: !model.isEmpty)) func stopMidReplyThenNextTurnMatches() throws {
        let model = try Self.loadWithMTP()
        let first = Self.chat("Here are some numbers: \(Self.counting)\nNow describe a lighthouse.")
        for temperature in [0, 0.7] {
            let stopped = Turn(prompt: { _ in first }, sampling: Self.seeded(200, temperature: temperature), cancelAfter: 20)
            // Both runs get the plain run's partial reply, so the second turn is compared even if the first one differs.
            let partial = try Self.run(model, .plain, [stopped])[0].text
            let turns = [
                stopped,
                Turn(prompt: { _ in first + partial + "<|im_end|>\n" + Self.chat("Say that again in one sentence.") },
                     sampling: Self.seeded(100, temperature: temperature)),
            ]
            let on = try Self.expectSame("stop", model, turns)
            #expect(on[0].result.stopReason == .cancelled)
            #expect((on[1].result.cachedPromptTokens ?? 0) > 0)
            #expect((on[1].result.acceptedTokens ?? 0) > 0)  // guessing resumed after the restore
        }
    }

    @Test(.enabled(if: !model.isEmpty)) func replyLimitIsExact() throws {
        let model = try Self.loadWithMTP()
        for limit in [1, 2, 3, 7] {
            for temperature in [0, 0.7] {
                let turns = [Turn(prompt: { _ in Self.chat("Count from one to thirty.") },
                                  sampling: Self.seeded(limit, temperature: temperature))]
                let on = try Self.expectSame("limit \(limit)", model, turns)
                #expect(on[0].result.stopReason == .maxTokens)
                #expect(on[0].result.generatedTokens == limit)
                #expect(on[0].tokens.count == limit)
            }
        }
    }

    /// A rollback that fails costs a re-read, not the reply.
    @Test(.enabled(if: !model.isEmpty)) func failedRollbackReadsAgain() throws {
        let model = try Self.loadWithMTP()
        let prompt = Self.chat("Here are some numbers: \(Self.counting)\nNow write a poem about the sea.")
        for temperature in [0, 0.7] {
            let turns = [Turn(prompt: { _ in prompt }, sampling: Self.seeded(80, temperature: temperature))]
            let on = try Self.expectSame("failed rollback", model, turns, failRollbacks: true)
            // Some guess was wrong, so a rollback was needed.
            #expect((on[0].result.draftedTokens ?? 0) > (on[0].result.acceptedTokens ?? 0))
            #expect(on[0].rereads > 0)
        }
    }

    /// A drafter that fails in the middle of a reply costs the speed, not the reply.
    @Test(.enabled(if: !model.isEmpty)) func drafterFailingMidReplyLeavesTheReplyWhole() throws {
        let model = try Self.loadWithMTP()
        for temperature in [0, 0.7] {
            let whole = Turn(prompt: { _ in Self.chat("Explain how a lighthouse works, then count to twenty.") },
                             sampling: Self.seeded(200, temperature: temperature))
            var failing = whole
            failing.loseDrafterAfter = 20
            let on = try Self.expectSame("drafter lost", model, [failing])[0]
            let drafted = try Self.run(model, .mtp, [whole])[0].result.draftedTokens ?? 0
            // It had guessed before it was lost, and did not after.
            #expect((on.result.acceptedTokens ?? 0) > 0)
            #expect((on.result.draftedTokens ?? 0) < drafted / 2)
        }
    }

    /// Without MTP the context keeps no rollback snapshots and has no drafter, also over a model that was loaded for MTP.
    @Test(.enabled(if: !model.isEmpty)) func contextWithoutMTPKeepsNoSnapshots() throws {
        let model = try Self.loadWithMTP()
        let without = try LlamaGeneration(model: model, contextLength: 512, kvCache: .f16)
        #expect(without.mtp == nil)
        #expect(llama_n_rs_seq(without.context) == 0)
        let with = try LlamaGeneration(model: model, contextLength: 512, kvCache: .f16, wantsMTP: true)
        #expect(with.mtp != nil)
        #expect(llama_n_rs_seq(with.context) > 0)
    }

    /// Stop while the chat is being read again ends the reply there, and the next turn starts from the checkpoint.
    @Test(.enabled(if: !model.isEmpty)) func stopDuringAReReadThenNextTurnMatches() throws {
        let model = try Self.loadWithMTP()
        let numbers = "Here are some numbers: \(Self.counting)\n"
        var stopped = Turn(prompt: { _ in Self.chat(numbers + "Now write a poem about the sea.") },
                           sampling: Self.seeded(80, temperature: 0))
        let next = Turn(prompt: { _ in Self.chat(numbers + "Now count from one to thirty.") },
                        sampling: Self.seeded(60, temperature: 0))
        // The plain run writes its first reply out in full, and restores the same checkpoint for the second.
        let off = try Self.run(model, .plain, [stopped, next])
        stopped.cancelOnReread = true
        let on = try Self.run(model, .mtp, [stopped, next], failRollbacks: true)
        #expect(on[0].rereads == 1)
        #expect(on[0].result.stopReason == .cancelled)
        #expect(on[0].cached == 0)
        #expect((on[1].result.cachedPromptTokens ?? 0) > 0)
        try Self.expectSameReply("after a stopped re-read", model, next, off[1], on[1])
    }

    // MARK: - Chat reuse, read-ahead and pictures

    /// Long enough to leave a checkpoint.
    static let preamble = "Here are some numbers: \(counting)\n"

    /// A turn that ends the user's message and opens a reply with its thinking.
    static func thinking(_ user: String) -> String {
        "<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n"
    }

    /// Both temperatures; each turn that writes after the first has reused something, and the last one has had guesses
    /// accepted. `turns` gets the plain run of its first turns when it has to quote a reply.
    @discardableResult
    static func expectReuse(_ label: String, _ model: LlamaModel, vision: VisionSupport? = nil,
                                    variant: Variant = .mtp, draft: LlamaModel? = nil,
                                    _ turns: (Double) throws -> [Turn]) throws -> [[Reply]] {
        var runs: [[Reply]] = []
        for temperature in [0, 0.7] {
            let on = try expectSame(label, model, turns(temperature), variant: variant, vision: vision, draft: draft)
            let last = try #require(on.last)
            #expect((last.result.cachedPromptTokens ?? 0) > 0)
            #expect((last.result.acceptedTokens ?? 0) > 0)
            runs.append(on)
        }
        return runs
    }

    @Test(.enabled(if: !model.isEmpty)) func secondTurnFromCheckpointMatches() throws {
        let model = try Self.loadWithMTP()
        let user = Self.preamble + "What is the largest one? Think briefly."
        let runs = try Self.expectReuse("second turn", model) { temperature in
            let first = Turn(prompt: { _ in Self.thinking(user) }, sampling: Self.seeded(120, temperature: temperature))
            // Both runs get the plain run's reply. The history keeps what follows the thinking, which is stripped.
            let reply = try Self.run(model, .plain, [first])[0].text
            let close = reply.range(of: "</think>")
            let thought = reply[..<(close?.lowerBound ?? reply.endIndex)]
            try #require(!thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "nothing to strip")
            let answer = close.map { String(reply[$0.upperBound...]) } ?? ""
            let second = "<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
                + answer.trimmingCharacters(in: .whitespacesAndNewlines) + "<|im_end|>\n"
                + Self.chat("Now count from one to twenty.")
            return [first, Turn(prompt: { _ in second }, sampling: Self.seeded(100, temperature: temperature))]
        }
        // The thinking was in the cache and the second prompt parted from it there.
        for run in runs { #expect(run[1].dropped > 4) }
    }

    @Test(.enabled(if: !model.isEmpty)) func readAheadThenReplyMatches() throws {
        let model = try Self.loadWithMTP()
        let history = "<|im_start|>system\n\(Self.preamble)<|im_end|>\n"
        try Self.expectReuse("read ahead", model) { temperature in
            [Turn(prompt: { _ in history + Self.chat("?") }, sampling: Self.seeded(100, temperature: temperature), prefillOnly: true),
             Turn(prompt: { _ in history + Self.chat("Count from one to thirty.") },
                  sampling: Self.seeded(100, temperature: temperature))]
        }
    }

    @Test(.enabled(if: !model.isEmpty)) func taskCardTurnMatches() throws {
        let model = try Self.loadWithMTP()
        let stable = "<|im_start|>user\n\(Self.preamble)Count to thirty, step by step."
        let close = "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        try Self.expectReuse("task card", model) { temperature in
            ["Step 1 of 2: count to fifteen.", "Step 2 of 2: count from sixteen to thirty."].map { card in
                Turn(prompt: { _ in stable + "\n" + card + close }, sampling: Self.seeded(80, temperature: temperature),
                     stablePrefix: stable + close)
            }
        }
    }

    static var projector: URL? {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_MTP_PROJECTOR"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return model.isEmpty ? nil : LiveVisionTests.projector(beside: URL(fileURLWithPath: model))
    }

    /// The model, its projector and a picture of an error message, removed afterwards.
    private static func withPicture(_ body: (LlamaModel, VisionSupport, String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-mtp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = try LiveVisionTests.writeFixture(in: directory)
        let model = try loadWithMTP()
        let projector = try #require(Self.projector)
        let vision = try #require(VisionSupport(projectorPath: projector.path, model: model))
        try body(model, vision, picture.path)
    }

    private static func pictureChat(_ vision: VisionSupport) -> String {
        chat(preamble + vision.marker + "\nWhat does the picture say? Then count to twenty.")
    }

    @Test(.enabled(if: !model.isEmpty && projector != nil)) func pictureReplyMatches() throws {
        try Self.withPicture { model, vision, picture in
            // The picture lies past the checkpoint, so a re-read has to read it again.
            let items = try vision.tokenize(prompt: Self.pictureChat(vision), inputs: [.picture(picture)]).items
            let checkpoint = try #require(LlamaGeneration.checkpointPlan(
                items: items, reusedItems: 0, microBatch: LlamaGeneration.microBatch(hasExperts: model.hasExperts)))
            let image = try #require(items.firstIndex { if case .image = $0 { true } else { false } })
            try #require(checkpoint.items <= image)
            for temperature in [0, 0.7] {
                let turns = [Turn(prompt: { _ in Self.pictureChat(vision) }, sampling: Self.seeded(100, temperature: temperature),
                                  pictures: [picture])]
                let on = try Self.expectSame("picture", model, turns, vision: vision)
                #expect((on[0].result.acceptedTokens ?? 0) > 0)
                let reread = try Self.expectSame("picture, failed rollback", model, turns, failRollbacks: true, vision: vision)
                // A guess was wrong, so the chat was read again, and guessing went on.
                #expect((reread[0].result.draftedTokens ?? 0) > (reread[0].result.acceptedTokens ?? 0))
                #expect((reread[0].result.acceptedTokens ?? 0) > 0)
                #expect(reread[0].rereads > 0)
            }
        }
    }

    @Test(.enabled(if: !model.isEmpty && projector != nil)) func afterPictureTextTurnMatches() throws {
        try Self.withPicture { model, vision, picture in
            let items = try vision.tokenize(prompt: Self.pictureChat(vision), inputs: [.picture(picture)]).items
            let image = try #require(items.firstIndex { if case .image = $0 { true } else { false } })
            let pictureEnd = LlamaGeneration.positionCount(of: items[...image])
            let runs = try Self.expectReuse("after a picture", model, vision: vision) { temperature in
                let first = Turn(prompt: { _ in Self.pictureChat(vision) }, sampling: Self.seeded(40, temperature: temperature),
                                 pictures: [picture])
                let reply = try Self.run(model, .plain, [first], vision: vision)[0].text
                let second = Self.pictureChat(vision) + reply + "<|im_end|>\n" + Self.chat("Say that again in one sentence.")
                return [first, Turn(prompt: { _ in second }, sampling: Self.seeded(80, temperature: temperature),
                                    pictures: [picture])]
            }
            // The picture itself was reused.
            for run in runs { #expect((run[1].result.cachedPromptTokens ?? 0) > pictureEnd) }
        }
    }

    // MARK: Where differences come from

    /// What hidden-state output the context gives. `everyRow` is what MTP asks for; `outputRows` only for the tokens
    /// that also have logits.
    private enum HiddenState { case off, everyRow, outputRows }

    /// The scores for the last token of `tokens`, read in batches that end at `splits`. `snapshots` is the context's
    /// `n_rs_seq`; `allOutputs` asks for logits of every token in the last batch, as a round does.
    private static func scores(_ model: LlamaModel, _ tokens: [llama_token], splits: [Int], hidden: HiddenState = .off,
                               snapshots: UInt32 = 0, allOutputs: Bool = false) throws -> [Float] {
        var params = LlamaGeneration.contextParams(contextLength: 2048, kvCache: .f16)
        params.n_seq_max = 2
        params.kv_unified = true
        params.n_rs_seq = snapshots
        params.n_ubatch = UInt32(LlamaGeneration.microBatch(hasExperts: model.hasExperts))
        let context = try #require(llama_init_from_model(model.pointer, params))
        defer { llama_free(context) }
        let batch = try #require(llama_batch_ext_init(context))
        defer { llama_batch_ext_free(batch) }
        if hidden != .off { llama_set_embeddings_nextn(context, true, hidden == .outputRows) }
        var start = 0
        var last: Int32 = 0
        for end in splits + [tokens.count] {
            llama_batch_ext_clear(batch)
            for i in start..<end {
                last = llama_batch_ext_add_token(batch, 0, tokens[i])
                try #require(last >= 0)
                var position = llama_pos(i)
                llama_batch_ext_set_pos(batch, last, &position)
                llama_batch_ext_set_output_logits(batch, last, i == tokens.count - 1 || (allOutputs && end == tokens.count))
            }
            try #require(llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0)
            start = end
        }
        let logits = try #require(llama_get_logits_ith(context, last))
        return Array(UnsafeBufferPointer(start: logits, count: Int(llama_vocab_n_tokens(model.vocab))))
    }

    private static func leaders(_ row: [Float]) -> [llama_token_data] {
        row.withUnsafeBufferPointer { leaders($0) }
    }

    /// Where hidden-state output, which MTP needs, moves scores, and that a seeded reply parts from the plain one only at
    /// a near tie. No drafter guesses here.
    ///
    /// The last layer normally works on the output rows alone; with every token's hidden state asked for, it works on
    /// every row of the micro-batch, which llama.cpp does with other matrix kernels that round differently (qwen35.cpp).
    /// So with the same rows either way, the output must not change a bit.
    @Test(.enabled(if: !model.isEmpty)) func differencesWithoutMTPAreTheSameSize() throws {
        let model = try Self.loadWithMTP()
        let turns = [Turn(prompt: { _ in Self.counting }, sampling: Self.seeded(12)),
                     Turn(prompt: { _ in Self.counting + " blue" }, sampling: Self.seeded(32))]
        let tokenizer = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16)
        let tokens = try tokenizer.tokenize(Self.counting + " blue")
        // Where the second turn's read starts: the first turn's checkpoint.
        let checkpoint = try #require(LlamaGeneration.checkpointPlan(
            items: LlamaGeneration.promptItems(tokens: try tokenizer.tokenize(Self.counting)), reusedItems: 0,
            microBatch: LlamaGeneration.microBatch(hasExperts: model.hasExperts))).position
        func read(_ splits: [Int], hidden: HiddenState = .off, snapshots: UInt32 = 0, allOutputs: Bool = false) throws -> [Float] {
            try Self.scores(model, tokens, splits: splits, hidden: hidden, snapshots: snapshots, allOutputs: allOutputs)
        }
        func difference(_ a: [Float], _ b: [Float]) -> Float { Self.largestDifference(Self.leaders(a), Self.leaders(b)) }

        let today = try read([checkpoint])
        let engine = try #require(try Self.run(model, .plain, turns)[1].scores.first)
        print("LIVE_MTP scores against the engine's own read: \(Self.largestDifference(Self.leaders(today), engine))")
        #expect(Self.largestDifference(Self.leaders(today), engine) <= Self.roundingBound)

        // The same rows go through the last layer: hidden-state output changes nothing.
        let allRows = try read([checkpoint], allOutputs: true)
        #expect(try read([checkpoint], hidden: .everyRow, allOutputs: true) == allRows)
        #expect(try read([checkpoint], hidden: .outputRows) == today)

        // Kernel choice alone, without MTP.
        let kernels = difference(today, allRows)
        print("LIVE_MTP scores logits on the last token against on all: \(kernels)")
        #expect(kernels <= Self.roundingBound)

        let unmasked = difference(today, try read([checkpoint], hidden: .everyRow))
        print("LIVE_MTP scores hidden-state difference \(unmasked)")
        #expect(unmasked <= Self.roundingBound)

        let n = tokens.count
        for splits in [[], [checkpoint, n - 1], [checkpoint, (checkpoint + n) / 2], [checkpoint, n - 2], [checkpoint, n - 5]] {
            let split = difference(today, try read(splits))
            print("LIVE_MTP scores split=\(splits) difference \(split)")
            #expect(split <= Self.roundingBound)
        }

        // What a round does: five tokens in one batch, each with logits, against one at a time, with rollback snapshots.
        let head = n - 5
        let together = try read([checkpoint, head], hidden: .everyRow, snapshots: 4, allOutputs: true)
        let singly = try read([checkpoint] + Array(head..<n), hidden: .everyRow, snapshots: 4)
        print("LIVE_MTP scores batch of 5 against 5 singles: \(difference(together, singly))")
        #expect(difference(together, singly) <= Self.roundingBound)

        // The seeded reply at 0.7 that differed: it has to differ still, and only at a near tie.
        let off = try Self.run(model, .plain, turns)
        let on = try Self.run(model, .hiddenState, turns)
        let parted = zip(off, on).enumerated().compactMap { turn, replies in
            Self.firstDifference(replies.0, replies.1).map { (turn: turn, pick: $0) }
        }
        let at = try #require(parted.first, "the seeded difference no longer happens: nothing shows the tie")
        try Self.expectTie("hidden state", model, turns[at.turn], off[at.turn], on[at.turn], pick: at.pick)
    }
}
