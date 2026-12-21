import BismuthCore
import BismuthEngineCommon
import Foundation
import llama

/// One llama context over a model: decodes a prompt and streams the sampled reply. Not thread safe; the engine runs one
/// generation at a time.
final class LlamaGeneration: @unchecked Sendable {
    private let model: LlamaModel
    private let context: OpaquePointer
    private let batch: OpaquePointer
    private let batchSize: Int
    /// The n_ubatch the context actually runs with. Stage 1 checkpoints (no task card) sit on its boundaries; a card cut is
    /// placed exactly at the cut and the decode is split there.
    private let microBatchSize: Int
    /// Items (text tokens and whole images) whose keys/values are in the KV cache, in order. Empty after a decode error;
    /// a cancel keeps what was decoded.
    private var cachedItems: [PromptItem] = []
    /// Recurrent (Mamba-style) and hybrid models cannot drop the tail of their state, so a partial rollback fails.
    /// For them a snapshot of the whole sequence state is taken shortly before the end of each prompt, and the next turn
    /// rolls back to it.
    let needsCheckpoints: Bool
    /// The items the checkpoint covers; nil while there is no valid checkpoint. The checkpoint itself is sequence 1 of
    /// the context's memory (a device-side copy of sequence 0's state made with llama_memory_seq_cp), so nothing is
    /// copied through host memory. Generation and decoding only ever use sequence 0.
    private var checkpointItems: [PromptItem]?
    /// Positions the checkpoint covers and the highest position its sequence holds (they differ after an M-RoPE image).
    private var checkpointPositions = 0
    private var checkpointPosMax: llama_pos = -1
    private static let checkpointSeq: llama_seq_id = 1
    private static let checkpointMargin = 32
    private static let checkpointMinimum = 256
    /// Tokens kept back from the end of the stable prefix before a card checkpoint. The card starts in the middle of the
    /// newest tool or user message, so the next step's text (the message's own end, then the next turn) follows the cut
    /// and a tokenizer merge across it can change the last few tokens of the prefix.
    static let cardHeaderMargin = 16
    /// The n_ubatch of a checkpointed (recurrent/hybrid) model; other models keep llama.cpp's default and never set it.
    /// Without a card the checkpoint is taken on a micro-batch boundary, so it never forces an extra decode pass (each pass
    /// streams all weights again, about 55 ms on a 4B model); 256 keeps boundaries close to the prompt end. With a task card the
    /// checkpoint is taken at exactly the card cut instead, which splits the decode there and can cost one extra short pass. Mixture-of-experts
    /// models use 512: a 256-token micro-batch touches nearly every expert, roughly doubling weight traffic per prompt
    /// token (Qwen3.6 35B-A3B, 2,885-token prompt: 512 is 15 to 22% faster cold TTFT). n_batch stays at the default.
    static func microBatch(hasExperts: Bool) -> Int { hasExperts ? 512 : 256 }

    /// Where to checkpoint a prompt of `promptCount` tokens of which `reused` are already in the cache: the last
    /// micro-batch boundary (counted from `reused`) at or before `promptCount - margin`, or nil when that is not past
    /// both `reused` and `minimum`. The tokens after it are re-decoded on the next turn, so earlier means slightly less reuse.
    static func checkpointPosition(promptCount: Int, reused: Int, microBatch: Int,
                                   margin: Int = checkpointMargin, minimum: Int = checkpointMinimum) -> Int? {
        let room = promptCount - margin - reused
        guard microBatch > 0, room >= microBatch else { return nil }
        let position = reused + room / microBatch * microBatch
        return position >= minimum && position > reused ? position : nil
    }
    /// The checkpoint to take for `items`, of which the first `reusedItems` are already in the cache. Without `end` it is the
    /// stage 1 position (`checkpointPosition`, in positions). With `end` (a position, the card cut: the stable prefix less the
    /// header margin) it is exactly `end`, clamped to the prompt, and the decode is split there. Either way it moves back to
    /// the item boundary before an image it would fall inside, and is nil when it is not past both the reused prefix and
    /// `minimum`. For a text-only prompt items and positions are the same count.
    static func checkpointPlan(items: [PromptItem], reusedItems: Int, microBatch: Int, end: Int? = nil,
                               margin: Int = checkpointMargin, minimum: Int = checkpointMinimum) -> (items: Int, position: Int)? {
        let reusedPositions = positionCount(of: items[0..<reusedItems])
        let base: Int
        if let end {
            base = min(end, positionCount(of: items[...]))
            guard base > reusedPositions, base >= minimum else { return nil }
        } else {
            guard let stage1 = checkpointPosition(promptCount: positionCount(of: items[...]), reused: reusedPositions,
                                                  microBatch: microBatch, margin: margin, minimum: minimum) else { return nil }
            base = stage1
        }
        var position = 0
        var count = 0
        for item in items {
            let next = position + positionCount(of: item)
            if next > base { break }
            position = next
            count += 1
        }
        return position >= minimum && position > reusedPositions ? (count, position) : nil
    }

    /// The text of a stable prefix after its last image marker (all of it when there is none): the part of the last text
    /// segment that comes before the card.
    static func textAfterLastMarker(_ text: String, marker: String) -> String {
        guard !marker.isEmpty, let range = text.range(of: marker, options: .backwards) else { return text }
        return String(text[range.upperBound...])
    }

    /// The card cut (a position) of an image prompt. The card is appended to the newest message, after every image, so it
    /// lies in the last text segment: the cut is where that segment starts plus its stable text (`stableTailTokens`) less
    /// the header margin. Nil when the prompt does not end in a text segment.
    static func mediaCardEnd(items: [PromptItem], segments: [(isImage: Bool, items: Range<Int>)],
                             stableTailTokens: Int, margin: Int = cardHeaderMargin) -> Int? {
        guard let last = segments.last, !last.isImage else { return nil }
        let start = positionCount(of: items[0..<last.items.lowerBound])
        return start + max(0, stableTailTokens - margin)
    }

    /// The prompt of a text-only request as cache items: one per token.
    static func promptItems(tokens: [llama_token]) -> [PromptItem] { tokens.map { .token($0) } }

    /// Positions the items span: 1 per token, `nPos` per image.
    static func positionCount(of items: ArraySlice<PromptItem>) -> Int {
        var total = 0
        for item in items { total += positionCount(of: item) }
        return total
    }

    private static func positionCount(of item: PromptItem) -> Int {
        switch item {
        case .token: 1
        case .image(_, let nPos): nPos
        }
    }

    /// The n_ctx to ask for: the new-chat default (never the model's own full window, which can be 1M) for a
    /// non-positive request, otherwise the request capped at the trained context when it is known, and always within UInt32.
    static func contextRequest(_ requested: Int, trained: Int) -> UInt32 {
        guard requested > 0 else { return UInt32(clamping: ModelSettings.defaultContext(trained: trained)) }
        let capped = trained > 0 ? min(requested, trained) : requested
        return UInt32(clamping: capped)
    }

    /// Whether `llama_tokenize` should add special tokens: not when the rendered prompt already starts with the
    /// vocab's BOS text (template-rendered Llama-3/Gemma prompts do), which would give a second BOS.
    static func addSpecial(prompt: String, bosText: String?) -> Bool {
        guard let bosText, !bosText.isEmpty else { return true }
        return !prompt.hasPrefix(bosText)
    }

    /// Seconds the last run spent encoding and decoding image chunks (0 when it reused them all or had none).
    private(set) var imageEvalSeconds = 0.0

    /// The context length llama.cpp actually gave us.
    let contextLength: Int

    init(model: LlamaModel, contextLength: Int, kvCache: KVCacheType) throws {
        _ = LlamaRuntime.shared
        var params = llama_context_default_params()
        params.n_ctx = Self.contextRequest(contextLength, trained: model.trainedContext)
        let cacheType = Self.ggmlType(kvCache)
        params.type_k = cacheType
        params.type_v = cacheType
        params.flash_attn_type = kvCache == .f16 ? LLAMA_FLASH_ATTN_TYPE_AUTO : LLAMA_FLASH_ATTN_TYPE_ENABLED
        let checkpointed = llama_model_is_recurrent(model.pointer) || llama_model_is_hybrid(model.pointer)
        if checkpointed {
            params.n_seq_max = 2  // sequence 0 generates, sequence 1 holds the checkpoint
            params.kv_unified = true
        }
        var micro = 0  // 0 = llama.cpp default
        if checkpointed {
            micro = Self.microBatch(hasExperts: model.hasExperts)
            params.n_ubatch = UInt32(micro)
        }
        params.n_threads = LlamaRuntime.threadCount
        params.n_threads_batch = LlamaRuntime.threadCount
        params.no_perf = true
        guard let context = llama_init_from_model(model.pointer, params) else {
            throw LlamaModel.failure("could not create context")
        }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            throw LlamaEngineError(description: "could not create batch")
        }
        self.model = model
        self.needsCheckpoints = checkpointed
        self.context = context
        self.batch = batch
        self.contextLength = Int(llama_n_ctx(context))
        self.microBatchSize = max(1, Int(llama_n_ubatch(context)))
        self.batchSize = max(1, Int(llama_n_batch(context)))
    }

    deinit {
        llama_batch_ext_free(batch)
        llama_free(context)
    }

    private static func ggmlType(_ kv: KVCacheType) -> ggml_type {
        switch kv {
        case .f16: GGML_TYPE_F16
        case .q8_0: GGML_TYPE_Q8_0
        case .q4_0: GGML_TYPE_Q4_0
        }
    }

    // MARK: - Generation

    /// `vision` and `inputs` come together: a prompt with image markers is tokenized by mtmd into text and image
    /// chunks. Text and image prompts share one cache of items, so a follow-up reuses everything up to the first
    /// difference, an image counting whole.
    /// What wakes the lazy tool grammar: a regex over the generated text, or one special token.
    enum GrammarTrigger: Equatable {
        case pattern(String)
        case token(String)
    }

    /// `translateInkling` renders control tokens as text and translates Inkling 2's stream to `<think>` and `<tool_call>`
    /// text before it is emitted; `grammarTrigger` says what wakes `grammar`.
    func run(prompt: String, sampling: Sampling, grammar: String? = nil, grammarTrigger: GrammarTrigger = .pattern(ToolGrammar.triggerPattern),
             translateInkling: Bool = false, vision: VisionSupport? = nil, inputs: [EngineReply.MediaInput] = [],
             stablePrefix: String? = nil, prefillOnly: Bool = false, isCancelled: () -> Bool,
             emit: (String) -> Void) throws -> GenerateResult {
        do {
            var media: MediaPrompt?
            var result = try runGeneration(prompt: prompt, sampling: sampling, grammar: grammar, grammarTrigger: grammarTrigger,
                                           translateInkling: translateInkling, vision: vision, inputs: inputs,
                                           stablePrefix: stablePrefix, prefillOnly: prefillOnly, media: &media,
                                           isCancelled: isCancelled, emit: emit)
            let split = Self.splitMediaTokens(inputs: inputs, chunkTokens: media?.imageTokenCounts ?? [])
            result.imageTokens = split.images
            result.momentTokens = split.moments
            return result
        } catch {
            // Whatever went wrong, trust neither sequence 0's bookkeeping nor the checkpoint (which pins KV cells).
            cachedItems = []
            dropCheckpoint()
            throw error
        }
    }

    private func runGeneration(prompt: String, sampling: Sampling, grammar: String?, grammarTrigger: GrammarTrigger,
                               translateInkling: Bool, vision: VisionSupport?, inputs: [EngineReply.MediaInput],
                               stablePrefix: String?, prefillOnly: Bool, media: inout MediaPrompt?, isCancelled: () -> Bool,
                               emit: (String) -> Void) throws -> GenerateResult {
        let start = ContinuousClock.now
        imageEvalSeconds = 0
        if !inputs.isEmpty {
            guard let vision else { throw LlamaEngineError(description: "This model can't see images.") }
            media = try vision.tokenize(prompt: prompt, inputs: inputs)
        }
        let tokens = media == nil ? try tokenize(prompt) : []
        let items = media?.items ?? Self.promptItems(tokens: tokens)
        let promptCount = media?.tokenCount ?? tokens.count
        // A prompt that fills the context leaves no room for a reply: answer without decoding.
        if promptCount >= contextLength || (media?.positionCount ?? 0) >= contextLength {
            return GenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                  timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)
        }
        let memory = llama_get_memory(context)
        var reusedItems = Self.commonPrefixLength(cachedItems, items)
        var reused = Self.positionCount(of: items[0..<reusedItems])
        // Drop everything after the shared prefix. Recurrent or sliding-window memory cannot do a partial removal.
        if reusedItems > 0, !llama_memory_seq_rm(memory, 0, llama_pos(reused), -1) { reusedItems = 0; reused = 0 }
        if reusedItems == 0 {
            // Drop sequence 0 only: sequence 1 is the checkpoint.
            llama_memory_seq_rm(memory, 0, -1, -1)
            (reusedItems, reused) = restoreCheckpoint(for: items)
            // The checkpoint lives in sequence 1 and holds its cells; an unrelated prompt must not inherit that.
            if reusedItems == 0 { dropCheckpoint() }
        }
        cachedItems = []  // trusted again only once this prompt is fully decoded
        let sampler = try makeSampler(sampling, grammar: grammar, trigger: grammarTrigger, items: items)
        defer { llama_sampler_free(sampler) }

        // Prompt: n_batch-sized chunks past the reused prefix, logits only for the last item. A text prompt is one text
        // segment; an image prompt alternates text segments and whole images.
        let promptStart = ContinuousClock.now
        var position = reused
        var itemIndex = reusedItems
        // A task card is appended to the newest tool or user message and changes each step (after Continue the model's partial
        // reply follows it), so the checkpoint goes before it: exactly at the stable prefix (the text shared with the render
        // without the card) less the cardHeaderMargin guard against tokenizer merges at the cut, and the decode is split there. Prompts without a card keep the stage 1 rule (a micro-batch boundary).
        var cardEnd: Int?
        if needsCheckpoints, let stablePrefix {
            if let media, let vision {
                // The card sits in the last text segment, after the newest image: count only the stable text after the last marker.
                let tail = Self.textAfterLastMarker(stablePrefix, marker: vision.marker)
                cardEnd = Self.mediaCardEnd(items: items, segments: media.segments, stableTailTokens: try tokenize(tail, parseSpecial: true).count)
            } else if media == nil {
                cardEnd = max(0, try tokenize(stablePrefix).count - Self.cardHeaderMargin)
            }
        }
        let checkpointPlan = needsCheckpoints
            ? Self.checkpointPlan(items: items, reusedItems: reusedItems, microBatch: microBatchSize, end: cardEnd) : nil
        // A read of the next prompt stops at the checkpoint: there is nothing to read past it, and nothing to sample. With no
        // checkpoint to take (the prefix is already cached) there is nothing to do at all.
        if prefillOnly, checkpointPlan == nil {
            cachedItems = Array(items[0..<reusedItems])
            return Self.prefillResult(promptCount: promptCount, reused: reused)
        }
        if Self.debug, let cardEnd { Self.diagnostic("card start \(cardEnd + Self.cardHeaderMargin), checkpoint \(checkpointPlan?.position ?? -1)") }
        let segments: [(isImage: Bool, items: Range<Int>)] = media?.segments ?? [(false, 0..<items.count)]
        for (segmentIndex, segment) in segments.enumerated() where segment.items.upperBound > reusedItems {
            if segment.isImage, let media, let vision {
                // An image chunk is all or nothing: a cancel lands before it, never inside.
                if isCancelled() {
                    cachedItems = Array(items[0..<itemIndex])
                    return finish(.cancelled, promptCount, 0, start, promptStart, promptStart, nil, (nil, nil), reused: reused)
                }
                let chunkStart = ContinuousClock.now
                let (next, status) = vision.evaluate(chunk: segmentIndex, of: media, context: context, position: position,
                                                     batchSize: batchSize, logitsLast: segment.items.upperBound == items.count)
                imageEvalSeconds += chunkStart.duration(to: .now).seconds
                if Self.debug {
                    let ms = chunkStart.duration(to: .now).seconds * 1000
                    Self.diagnostic("media chunk \(segmentIndex) evaluated in \(String(format: "%.0f", ms)) ms, status \(status), position \(position) -> \(next)")
                }
                switch MediaDecision.decide(status: status, isImage: true, outOfMemory: LlamaRuntime.sawOutOfMemory) {
                case .ok: break
                case .needsReload(let message): throw EngineNeedsReload(message: message)
                case .contextFull:
                    cachedItems = []
                    dropCheckpoint()
                    return GenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                          timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)
                case .failed:
                    let cause = LlamaRuntime.takeLastError()
                    throw LlamaEngineError(description: cause.isEmpty ? "image evaluation failed (\(status))"
                                                                       : "image evaluation failed: \(cause)")
                }
                position = next
                itemIndex = segment.items.upperBound
                if let checkpointPlan, itemIndex == checkpointPlan.items {
                    takeCheckpoint(items[0..<itemIndex], positions: position)
                    if prefillOnly {
                        cachedItems = Array(items[0..<itemIndex])
                        return Self.prefillResult(promptCount: promptCount, reused: reused)
                    }
                }
                continue
            }
            // Text: decode the segment's tokens from where the reused prefix ends inside it.
            itemIndex = max(itemIndex, segment.items.lowerBound)
            while itemIndex < segment.items.upperBound {
                if isCancelled() {
                    // Everything decoded so far is in the cache and still describes `items[0..<itemIndex]`.
                    cachedItems = Array(items[0..<itemIndex])
                    return finish(.cancelled, promptCount, 0, start, promptStart, promptStart, nil, (nil, nil), reused: reused)
                }
                // A read of the next prompt decodes micro-batch by micro-batch, so a cancel lands within one.
                var end = min(itemIndex + (prefillOnly ? microBatchSize : batchSize), segment.items.upperBound)
                if let checkpointPlan, itemIndex < checkpointPlan.items { end = min(end, checkpointPlan.items) }
                let run = items[itemIndex..<end].map { item -> llama_token in
                    if case .token(let token) = item { return token }
                    return 0  // unreachable: a text segment holds only tokens
                }
                do {
                    try decode(run, from: position, logitsOnLast: end == items.count)
                } catch DecodeError.noKVSlot {
                    // The prompt does not fit the cache: the same outcome as a prompt longer than the context.
                    cachedItems = []
                    dropCheckpoint()
                    return GenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                          timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)
                }
                position += end - itemIndex
                itemIndex = end
                if let checkpointPlan, itemIndex == checkpointPlan.items {
                    takeCheckpoint(items[0..<itemIndex], positions: position)
                    if prefillOnly {
                        cachedItems = Array(items[0..<itemIndex])
                        return Self.prefillResult(promptCount: promptCount, reused: reused)
                    }
                }
            }
        }
        cachedItems = items
        let promptEnd = ContinuousClock.now
        if reused > 0, Self.debug { Self.diagnostic("prefix reuse: \(reused) of \(position) prompt positions") }

        var assembler = UTF8Assembler()
        var inkling = translateInkling ? InklingStreamTranslator() : nil
        var piece = [UInt8](repeating: 0, count: 256)
        var generated = 0
        var firstPiece: ContinuousClock.Instant?
        var firstSample: ContinuousClock.Instant?
        var lastSample: ContinuousClock.Instant?
        var reason = StopReason.endOfText
        let limit = sampling.maxTokens ?? Int.max
        var next = position  // position of the next token to decode
        while true {
            if isCancelled() { reason = .cancelled; break }
            if generated >= limit { reason = .maxTokens; break }
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(model.vocab, token) { reason = .endOfText; break }
            generated += 1
            lastSample = .now
            if firstSample == nil { firstSample = lastSample }
            let count = pieceBytes(token, into: &piece, special: translateInkling || model.markerTokens.contains(token))
            var text = assembler.append(piece[0..<count])
            if inkling != nil { text = inkling!.feed(text) }
            if !text.isEmpty {
                if firstPiece == nil { firstPiece = .now }
                emit(text)
            }
            if next >= contextLength { reason = .contextFull; break }
            if isCancelled() { reason = .cancelled; break }
            do { try decodeOne(token, at: next) } catch DecodeError.noKVSlot {
                reason = .contextFull
                break
            } catch {
                cachedItems = []
                throw error
            }
            cachedItems.append(.token(token))
            next += 1
        }
        _ = assembler.finish()
        if inkling != nil {
            let rest = inkling!.finish()
            if !rest.isEmpty {
                if firstPiece == nil { firstPiece = .now }
                emit(rest)
            }
        }
        // A cancel lands between tokens, so the cache still matches `cachedItems`; only a decode error clears it.
        return finish(reason, promptCount, generated, start, promptStart, promptEnd, firstPiece, (firstSample, lastSample), reused: reused)
    }

    /// The result of a read of the next prompt: nothing generated.
    static func prefillResult(promptCount: Int, reused: Int) -> GenerateResult {
        GenerateResult(stopReason: .maxTokens, promptTokens: promptCount, generatedTokens: 0, timeToFirstTokenMs: 0,
                       tokensPerSecond: 0, promptTokensPerSecond: 0, cachedPromptTokens: reused)
    }

    /// The cells of each chunk split into the pictures' (`imageTokens`) and the video moments' (`momentTokens`), both in
    /// prompt order. A picture and a moment (merged or sent as a picture) are one chunk each; when the chunk count does not
    /// match (two frames of a moment that differ in size are not merged), a prompt of pictures alone keeps the chunk list
    /// as it always was and anything with videos reports nothing.
    static func splitMediaTokens(inputs: [EngineReply.MediaInput], chunkTokens: [Int]) -> (images: [Int]?, moments: [Int]?) {
        if inputs.isEmpty { return (nil, nil) }
        let hasMoments = inputs.contains { if case .moment = $0 { true } else { false } }
        if !hasMoments { return (chunkTokens, nil) }
        guard chunkTokens.count == inputs.count else { return (nil, nil) }
        var images: [Int] = [], moments: [Int] = []
        for (input, tokens) in zip(inputs, chunkTokens) {
            if case .picture = input { images.append(tokens) } else { moments.append(tokens) }
        }
        return (images.isEmpty ? nil : images, moments)
    }

    enum MediaOutcome: Equatable { case ok, contextFull, failed }

    /// What an mtmd chunk evaluation status means: 0 is success. 1 is "no KV slot" from a text chunk's decode, but on an
    /// image chunk it is the helper's generic error (the encoder failed), so it is a failure there.
    static func mediaOutcome(status: Int32, isImage: Bool) -> MediaOutcome {
        switch status {
        case 0: .ok
        case 1: isImage ? .failed : .contextFull
        default: .failed
        }
    }

    /// How many leading items of `new` can be taken from a cache holding `cached`. At least one item of `new` is left
    /// to decode, because only a decoded token yields the logits the first reply token is sampled from. An image matches
    /// only whole, by id and size.
    static func commonPrefixLength<Item: Equatable>(_ cached: [Item], _ new: [Item]) -> Int {
        var common = 0
        let limit = min(cached.count, new.count - 1)
        while common < limit, cached[common] == new[common] { common += 1 }
        return max(0, common)
    }

    /// Copies sequence 0 (which holds exactly `prefix`, `positions` positions) to the checkpoint sequence.
    private func takeCheckpoint(_ prefix: ArraySlice<PromptItem>, positions: Int) {
        let started = ContinuousClock.now
        let memory = llama_get_memory(context)
        checkpointItems = nil  // invalid until the copy is verified
        llama_memory_seq_rm(memory, Self.checkpointSeq, -1, -1)
        llama_memory_seq_cp(memory, 0, Self.checkpointSeq, -1, -1)
        // A token ends at position `positions - 1`; after an M-RoPE image the highest position is the image's start, so
        // the copy is checked against the source instead.
        let copied = llama_memory_seq_pos_max(memory, Self.checkpointSeq)
        var endsWithToken = false
        if case .token? = prefix.last { endsWithToken = true }
        let expected = endsWithToken ? llama_pos(positions - 1) : llama_memory_seq_pos_max(memory, 0)
        if copied == expected {
            checkpointItems = Array(prefix)
            checkpointPositions = positions
            checkpointPosMax = copied
        } else {
            llama_memory_seq_rm(memory, Self.checkpointSeq, -1, -1)
        }
        if Self.debug {
            let ms = started.duration(to: .now).seconds * 1000
            Self.diagnostic("checkpoint: \(prefix.count) items, \(positions) positions, valid \(checkpointItems != nil), \(String(format: "%.1f", ms)) ms")
        }
    }

    private static let debug = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_DEBUG"] == "1"

    /// Forgets the checkpoint and frees the KV/state cells sequence 1 holds.
    private func dropCheckpoint() {
        checkpointItems = nil
        llama_memory_seq_rm(llama_get_memory(context), Self.checkpointSeq, -1, -1)
    }

    /// Copies the checkpoint into the emptied sequence 0 when it is a prefix of `items`; returns the items and positions
    /// it covers.
    private func restoreCheckpoint(for items: [PromptItem]) -> (items: Int, positions: Int) {
        guard let checkpointItems else { return (0, 0) }
        let usable = Self.commonPrefixLength(checkpointItems, items)
        guard usable == checkpointItems.count else {
            dropCheckpoint()
            return (0, 0)
        }
        let memory = llama_get_memory(context)
        llama_memory_seq_cp(memory, Self.checkpointSeq, 0, -1, -1)
        if llama_memory_seq_pos_max(memory, 0) != checkpointPosMax {
            // The copy did not take: start from nothing, and forget the checkpoint.
            llama_memory_clear(memory, false)
            self.checkpointItems = nil
            return (0, 0)
        }
        return (usable, checkpointPositions)
    }

    private static func diagnostic(_ line: String) {
        FileHandle.standardError.write(Data("bismuth-engine: \(line)\n".utf8))
    }

    /// Timing definitions. TTFT: first emitted piece minus run start. Prompt tok/s: tokens actually decoded (past the
    /// reused prefix) over the prompt phase. Generation tok/s counts generated - 1 tokens over the interval from the
    /// first to the last sampled token (G samples bound G - 1 token intervals; the decode after the last sample is
    /// excluded). It does not start at the end of the prompt decode: Metal runs asynchronously, so `llama_process`
    /// returns before the prompt's compute is done and the wait lands in the first sample; that wait is prompt time,
    /// not generation time. (llama-bench and LM Studio count generation the same way.)
    private func finish(_ reason: StopReason, _ promptTokens: Int, _ generated: Int, _ start: ContinuousClock.Instant,
                        _ promptStart: ContinuousClock.Instant, _ promptEnd: ContinuousClock.Instant,
                        _ firstPiece: ContinuousClock.Instant?,
                        _ samples: (first: ContinuousClock.Instant?, last: ContinuousClock.Instant?),
                        reused: Int) -> GenerateResult {
        let now = ContinuousClock.now
        let promptSeconds = promptStart.duration(to: promptEnd).seconds
        var generationSeconds = 0.0
        if let first = samples.first, let last = samples.last { generationSeconds = first.duration(to: last).seconds }
        return GenerateResult(
            stopReason: reason, promptTokens: promptTokens, generatedTokens: generated,
            timeToFirstTokenMs: firstPiece.map { start.duration(to: $0).seconds * 1000 } ?? 0,
            tokensPerSecond: generated > 1 && generationSeconds > 0 ? Double(generated - 1) / generationSeconds : 0,
            promptTokensPerSecond: promptSeconds > 0 ? Double(promptTokens - reused) / promptSeconds : 0,
            cachedPromptTokens: reused)
    }

    // MARK: - Pieces

    /// `parseSpecial` reads control-token text such as `<|content_invoke_tool_json|>` as the token; no BOS is added then.
    func tokenize(_ text: String, parseSpecial: Bool = false) throws -> [llama_token] {
        var utf8 = Array(text.utf8)
        guard utf8.count < Int(Int32.max) / 2 else { throw LlamaEngineError(description: "prompt too large to tokenize") }
        let length = Int32(utf8.count)
        let special = parseSpecial ? false : Self.addSpecial(prompt: text, bosText: model.bosText)
        var capacity = utf8.count / 2 + 16
        while true {
            var out = [llama_token](repeating: 0, count: capacity)
            let count = utf8.withUnsafeMutableBytes { raw -> Int32 in
                let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                return llama_tokenize(model.vocab, base, length, &out, Int32(capacity), special, true)
            }
            if count >= 0 { return Array(out[0..<Int(count)]) }
            if count == Int32.min { throw LlamaEngineError(description: "prompt too large to tokenize") }
            capacity = Int(-count)
        }
    }

    /// Writes the token's bytes into `buffer` (growing it when needed) and returns how many.
    /// `special` renders control tokens as their text (`<|content_thinking|>`); otherwise they render as nothing.
    private func pieceBytes(_ token: llama_token, into buffer: inout [UInt8], special: Bool = false) -> Int {
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                llama_token_to_piece(model.vocab, token, raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                                     Int32(raw.count), 0, special)
            }
            if count >= 0 { return Int(count) }
            buffer = [UInt8](repeating: 0, count: Int(-count))
        }
    }

    // MARK: - Decode

    private enum DecodeError: Error { case noKVSlot }

    private func decode(_ tokens: some Collection<llama_token>, from firstPosition: Int, logitsOnLast: Bool) throws {
        llama_batch_ext_clear(batch)
        var index: Int32 = 0
        let last = Int32(tokens.count) - 1
        for token in tokens {
            guard llama_batch_ext_add_token(batch, 0, token) >= 0 else {
                throw LlamaEngineError(description: "batch rejected a token")
            }
            var position = llama_pos(firstPosition) + index
            llama_batch_ext_set_pos(batch, index, &position)
            llama_batch_ext_set_output_logits(batch, index, logitsOnLast && index == last)
            index += 1
        }
        try process()
    }

    /// One generated token, without building a collection.
    private func decodeOne(_ token: llama_token, at position: Int) throws {
        llama_batch_ext_clear(batch)
        guard llama_batch_ext_add_token(batch, 0, token) >= 0 else {
            throw LlamaEngineError(description: "batch rejected a token")
        }
        var pos = llama_pos(position)
        llama_batch_ext_set_pos(batch, 0, &pos)
        llama_batch_ext_set_output_logits(batch, 0, true)
        try process()
    }

    private func process() throws {
        let status = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
        switch DecodeOutcome(status: status) {
        case .ok: return
        case .noKVSlot: throw DecodeError.noKVSlot
        case .aborted: throw LlamaEngineError(description: "decode failed (\(status))")
        case .fatal(let code):
            throw EngineNeedsReload(message: DecodeFailureText.message(status: code, outOfMemory: LlamaRuntime.sawOutOfMemory))
        }
    }

    // MARK: - Sampling

    /// Forbids every end-of-generation token (logit -inf), the llama.cpp way of "ignore EOS".
    private func addEOSBan(to chain: UnsafeMutablePointer<llama_sampler>) {
        let vocabSize = llama_vocab_n_tokens(model.vocab)
        var bans: [llama_logit_bias] = []
        for token in 0..<vocabSize where llama_vocab_is_eog(model.vocab, token) {
            bans.append(llama_logit_bias(token: token, bias: -Float.infinity))
        }
        guard !bans.isEmpty else { return }
        llama_sampler_chain_add(chain, llama_sampler_init_logit_bias(vocabSize, Int32(bans.count), bans))
    }

    /// Adds the lazy tool-call grammar, which constrains output only once the model writes `<tool_call>`. If llama
    /// refuses the grammar, one line goes to stderr and generation continues without it.
    private func addToolGrammar(_ gbnf: String, trigger: GrammarTrigger, to chain: UnsafeMutablePointer<llama_sampler>) {
        let sampler: UnsafeMutablePointer<llama_sampler>?
        switch trigger {
        case .pattern(let text):
            sampler = text.withCString { pattern -> UnsafeMutablePointer<llama_sampler>? in
                var patterns: [UnsafePointer<CChar>?] = [pattern]
                return llama_sampler_init_grammar_lazy_patterns(model.vocab, gbnf, "root", &patterns, 1, nil, 0)
            }
        case .token(let text):
            // The trigger must be exactly one token; the grammar's first literal is that token's text.
            guard let tokens = try? tokenize(text, parseSpecial: true), tokens.count == 1 else {
                Self.diagnostic("tool grammar trigger \(text) is not a single token; generating without the grammar")
                return
            }
            var triggers = tokens
            sampler = llama_sampler_init_grammar_lazy_patterns(model.vocab, gbnf, "root", nil, 0, &triggers, 1)
        }
        guard let sampler else {
            Self.diagnostic("tool grammar rejected by llama; generating without it")
            return
        }
        llama_sampler_chain_add(chain, sampler)
    }

    enum SamplerStage: Equatable {
        case grammar, eosBan, penalties(lastN: Int32, presence: Float), greedy
        case topK(Int32), topP(Float), minP(Float), temperature(Float), dist(UInt32)
    }

    static let penaltyLastN = Int32(Sampling.presenceWindow)

    /// The chain, in llama.cpp's own order: grammar, EOS ban, penalties, then greedy or top_k, top_p, min_p, temperature, dist.
    static func samplerStages(_ s: Sampling, hasGrammar: Bool) -> [SamplerStage] {
        var stages: [SamplerStage] = []
        if hasGrammar { stages.append(.grammar) }
        if s.ignoreEOS == true { stages.append(.eosBan) }
        if let p = s.activePresence { stages.append(.penalties(lastN: penaltyLastN, presence: p)) }
        if s.temperature <= 0 { return stages + [.greedy] }
        if s.topK > 0 { stages.append(.topK(Int32(clamping: s.topK))) }
        if s.topP < 1 { stages.append(.topP(Float(s.topP))) }
        if s.minP > 0 { stages.append(.minP(Float(s.minP))) }
        stages.append(.temperature(Float(s.temperature)))
        stages.append(.dist(s.seed ?? UInt32(LLAMA_DEFAULT_SEED)))
        return stages
    }

    /// The last `penaltyLastN` text tokens of the prompt (images are skipped, as llama-server's null tokens are).
    static func penaltyPromptTail(_ items: [PromptItem]) -> [llama_token] {
        var tail: [llama_token] = []
        for item in items.reversed() {
            if case .token(let t) = item { tail.append(t) }
            if tail.count == Int(penaltyLastN) { break }
        }
        return tail.reversed()
    }

    private func makeSampler(_ s: Sampling, grammar: String?, trigger: GrammarTrigger, items: [PromptItem]) throws
        -> UnsafeMutablePointer<llama_sampler> {
        try Self.buildChain(Self.samplerStages(s, hasGrammar: grammar != nil), vocabSize: llama_vocab_n_tokens(model.vocab),
                            promptItems: items,
                            addGrammar: { chain in if let grammar { self.addToolGrammar(grammar, trigger: trigger, to: chain) } },
                            addEOSBan: { chain in self.addEOSBan(to: chain) })
    }

    /// Builds the chain from the stages. llama-server feeds the prompt's tokens to the sampler before generating
    /// (server-context.cpp init_sampler: common_sampler_accept with is_generated = false); the grammar ignores them, so
    /// only the penalties stage is fed the prompt's tail here. Needs no model for the stages that are not grammar or EOS ban.
    static func buildChain(_ stages: [SamplerStage], vocabSize: Int32, promptItems: [PromptItem],
                           addGrammar: (UnsafeMutablePointer<llama_sampler>) -> Void = { _ in },
                           addEOSBan: (UnsafeMutablePointer<llama_sampler>) -> Void = { _ in }) throws
        -> UnsafeMutablePointer<llama_sampler> {
        guard let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw LlamaEngineError(description: "could not create sampler")
        }
        for stage in stages {
            switch stage {
            case .grammar: addGrammar(chain)
            case .eosBan: addEOSBan(chain)
            case .penalties(let lastN, let presence):
                guard let penalties = llama_sampler_init_penalties(vocabSize, lastN, 1.0, 0.0, presence) else { continue }
                for token in penaltyPromptTail(promptItems) { llama_sampler_accept(penalties, token) }
                llama_sampler_chain_add(chain, penalties)
            case .greedy: llama_sampler_chain_add(chain, llama_sampler_init_greedy())
            case .topK(let k): llama_sampler_chain_add(chain, llama_sampler_init_top_k(k))
            case .topP(let p): llama_sampler_chain_add(chain, llama_sampler_init_top_p(p, 1))
            case .minP(let p): llama_sampler_chain_add(chain, llama_sampler_init_min_p(p, 1))
            case .temperature(let t): llama_sampler_chain_add(chain, llama_sampler_init_temp(t))
            case .dist(let seed): llama_sampler_chain_add(chain, llama_sampler_init_dist(seed))
            }
        }
        return chain
    }
}
