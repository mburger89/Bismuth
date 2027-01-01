import BismuthCore
import BismuthEngineCommon
import Foundation
import llama

/// One llama context over a model: decodes a prompt and streams the sampled reply. Not thread safe; the engine runs one
/// generation at a time.
final class LlamaGeneration: @unchecked Sendable {
    let model: LlamaModel
    let context: OpaquePointer
    private let batch: OpaquePointer
    let batchSize: Int
    /// The n_ubatch the context actually runs with. Stage 1 checkpoints (no task card) sit on its boundaries; a card cut is
    /// placed exactly at the cut and the decode is split there.
    private let microBatchSize: Int
    /// Items (text tokens and whole images) whose keys/values are in the KV cache, in order. Empty after a decode error;
    /// a cancel keeps what was decoded.
    var cachedItems: [PromptItem] = []
    /// Recurrent (Mamba-style) and hybrid models cannot drop the tail of their state, so a partial rollback fails.
    /// For them a snapshot of the whole sequence state is taken shortly before the end of each prompt, and the next turn
    /// rolls back to it.
    let needsCheckpoints: Bool
    /// The items the checkpoint covers; nil while there is no valid checkpoint. The checkpoint itself is sequence 1 of
    /// the context's memory (a device-side copy of sequence 0's state made with llama_memory_seq_cp), so nothing is
    /// copied through host memory. Generation and decoding only ever use sequence 0.
    private(set) var checkpointItems: [PromptItem]?
    /// The chat whose content the state is, from where its prompt took the state over; a save of any other has nothing here.
    private(set) var owner: UUID?
    var startEnds = StartEnds()
    /// Positions the checkpoint covers and the highest position its sequence holds (they differ after an M-RoPE image).
    private var checkpointPositions = 0
    private var checkpointPosMax: llama_pos = -1
    /// The drafter's mark at the checkpoint; non-nil only while its cache holds the checkpoint's tokens. The mark for the
    /// end of the last reply is the drafter itself, which keeps its length and hidden state between replies.
    var checkpointMark: DraftMark?
    /// A windowed drafter's cache at the checkpoint, copied while a chat can be saved: it moves on with the reply.
    private(set) var checkpointDraft: Data?
    /// What the request in hand can restore from and keep copies for (`LlamaGeneration+Saving`).
    var saving: SaveTarget?
    var turnStart: HeldPoint?
    var start: HeldPoint?
    /// Positions the last run read from disk; nil when nothing was restored.
    private var restoredPositions: Int?
    static let checkpointSeq: llama_seq_id = 1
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

    /// With a drafter (`hasMTP`) a recurrent or hybrid model's context keeps snapshots, so a prompt that parts from the cache within its
    /// last few tokens could be rolled back where the same context without MTP goes to the checkpoint. It goes to the
    /// checkpoint too: a checkpoint is only taken past the reused prefix, so keeping more here would skip one that a later
    /// turn needs.
    static func restoresInsteadOfCutting(hasMTP: Bool, needsCheckpoints: Bool, reusedItems: Int, cachedCount: Int) -> Bool {
        hasMTP && needsCheckpoints && reusedItems < cachedCount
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

    /// Snapshots of the recurrent state per sequence, so guessed tokens can be rolled back; only with MTP.
    private static let rollbackSnapshots = UInt32(DraftPlanner.maximum)

    /// The model's MTP layer; nil when not asked for or when it could not start.
    private(set) var mtp: MTPDrafter?
    /// The DFlash 2 drafter; nil when not asked for or when it could not start, and always beside a nil `mtp`.
    private(set) var dflash: DFlashDrafter?
    /// Why DFlash 2 was asked for and did not start.
    private(set) var dflashFailure: String?
    /// The drafter that runs, if any.
    var drafter: (any Drafter)? { dflash ?? mtp }
    /// How far the MTP layer guesses, learnt across replies for as long as the model stays loaded.
    var draftPlanner = DraftPlanner(fixed: DraftPlanner.fixedCount(environment: ProcessInfo.processInfo.environment))
    /// For tests: called with each pick and the scores it was made from.
    var observePick: ((llama_token, UnsafeMutablePointer<Float>) -> Void)?
    /// For tests: makes a round's rollback fail.
    var failsRollbacks = false
    /// For tests: how often a failed rollback made a reply read its chat again.
    var rereads = 0

    /// The settings the model's context and its MTP context share.
    static func contextParams(contextLength: UInt32, kvCache: KVCacheType) -> llama_context_params {
        var params = llama_context_default_params()
        params.n_ctx = contextLength
        let cacheType = ggmlType(kvCache)
        params.type_k = cacheType
        params.type_v = cacheType
        params.flash_attn_type = kvCache == .f16 ? LLAMA_FLASH_ATTN_TYPE_AUTO : LLAMA_FLASH_ATTN_TYPE_ENABLED
        params.n_threads = LlamaRuntime.threadCount
        params.n_threads_batch = LlamaRuntime.threadCount
        params.no_perf = true
        return params
    }

    /// `wantsMTP` starts the model's MTP layer, from `mtpFile` when it is in its own file. Failing to is not an error:
    /// the context is then the same as without it and `mtp` stays nil. `dflashModel` starts DFlash 2 instead, in the same way;
    /// `dflashFailure` says why it did not.
    init(model: LlamaModel, contextLength: Int, kvCache: KVCacheType, wantsMTP: Bool = false, mtpFile: LlamaModel? = nil,
         dflashModel: LlamaModel? = nil) throws {
        _ = LlamaRuntime.shared
        var params = Self.contextParams(contextLength: Self.contextRequest(contextLength, trained: model.trainedContext),
                                        kvCache: kvCache)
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
        var created: OpaquePointer?
        var mtp: MTPDrafter?
        var dflash: DFlashDrafter?
        var failure: String?
        if wantsMTP || dflashModel != nil {
            var rollback = params
            rollback.n_rs_seq = Self.rollbackSnapshots
            if let context = llama_init_from_model(model.pointer, rollback) {
                if let dflashModel {
                    do {
                        dflash = try DFlashDrafter(target: context, targetModel: model, draft: dflashModel)
                    } catch {
                        failure = "\(error)"
                    }
                } else {
                    mtp = MTPDrafter(target: context, targetModel: model, file: mtpFile,
                                     contextLength: Int(llama_n_ctx(context)), kvCache: kvCache)
                }
                if mtp != nil || dflash != nil { created = context } else { llama_free(context) }
            } else {
                let cause = LlamaRuntime.takeLastError()
                let reason = "could not create a context that can roll back\(cause.isEmpty ? "" : ": \(cause)")"
                if dflashModel != nil { failure = reason } else { Self.diagnostic("\(BenchMTP.offPrefix): \(reason)") }
            }
            if let failure { Self.diagnostic("\(BenchDFlash.offPrefix): \(failure)") }
            // What the failed attempt logged must not be read as the cause of a later failure.
            if mtp == nil, dflash == nil { LlamaRuntime.beginLoad() }
        }
        guard let context = created ?? llama_init_from_model(model.pointer, params) else {
            throw LlamaModel.failure("could not create context")
        }
        guard let batch = llama_batch_ext_init(context) else {
            (mtp, dflash) = (nil, nil)  // they refer to the context
            llama_free(context)
            throw LlamaEngineError(description: "could not create batch")
        }
        self.model = model
        self.needsCheckpoints = checkpointed
        self.context = context
        self.batch = batch
        self.mtp = mtp
        self.dflash = dflash
        self.dflashFailure = failure
        self.contextLength = Int(llama_n_ctx(context))
        self.microBatchSize = max(1, Int(llama_n_ubatch(context)))
        self.batchSize = max(1, Int(llama_n_batch(context)))
    }

    deinit {
        (mtp, dflash) = (nil, nil)  // a drafter's context refers to this one, so it goes first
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
             stablePrefix: String? = nil, prefillOnly: Bool = false, chat: UUID? = nil, mark: Unicode.Scalar? = nil,
             isCancelled: () -> Bool, emit: (String) -> Void) throws -> GenerateResult {
        do {
            var media: MediaPrompt?
            restoredPositions = nil
            var result = try runGeneration(prompt: prompt, sampling: sampling, grammar: grammar, grammarTrigger: grammarTrigger,
                                           translateInkling: translateInkling, vision: vision, inputs: inputs,
                                           stablePrefix: stablePrefix, prefillOnly: prefillOnly, chat: chat, mark: mark,
                                           media: &media, isCancelled: isCancelled, emit: emit)
            let split = Self.splitMediaTokens(inputs: inputs, chunkTokens: media?.imageTokenCounts ?? [])
            result.imageTokens = split.images
            result.momentTokens = split.moments
            result.restoredTokens = restoredPositions
            return result
        } catch {
            // Whatever went wrong, trust neither sequence 0's bookkeeping nor the checkpoint (which pins KV cells).
            cachedItems = []
            owner = nil
            dropCheckpoint()
            throw error
        }
    }

    private func runGeneration(prompt: String, sampling: Sampling, grammar: String?, grammarTrigger: GrammarTrigger,
                               translateInkling: Bool, vision: VisionSupport?, inputs: [EngineReply.MediaInput],
                               stablePrefix: String?, prefillOnly: Bool, chat: UUID?, mark: Unicode.Scalar?, media: inout MediaPrompt?,
                               isCancelled: () -> Bool, emit: (String) -> Void) throws -> GenerateResult {
        let start = ContinuousClock.now
        imageEvalSeconds = 0
        if !inputs.isEmpty {
            guard let vision else { throw LlamaEngineError(description: "This model can't see images.") }
            media = try vision.tokenize(prompt: prompt, inputs: inputs, mark: mark)
        }
        let tokens = media == nil ? try tokenize(prompt, mark: mark) : []
        let items = media?.items ?? Self.promptItems(tokens: tokens)
        let promptCount = media?.tokenCount ?? tokens.count
        // A prompt that fills the context leaves no room for a reply: answer without decoding.
        if promptCount >= contextLength || (media?.positionCount ?? 0) >= contextLength {
            return GenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                  timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)
        }
        // From here the state is this prompt's: before, it stays whose it was.
        owner = chat
        let memory = llama_get_memory(context)
        var reusedItems = Self.commonPrefixLength(cachedItems, items)
        let shared = Self.positionCount(of: items[0..<reusedItems])
        var reused = shared
        // Drop everything after the shared prefix. Recurrent or sliding-window memory cannot do a partial removal.
        if reusedItems > 0,
           Self.restoresInsteadOfCutting(hasMTP: drafter != nil, needsCheckpoints: needsCheckpoints, reusedItems: reusedItems,
                                         cachedCount: cachedItems.count)
            || !llama_memory_seq_rm(memory, 0, llama_pos(reused), -1) {
            reusedItems = 0
            reused = 0
        }
        if reusedItems == 0 {
            // Drop sequence 0 only: sequence 1 is the checkpoint.
            llama_memory_seq_rm(memory, 0, -1, -1)
            (reusedItems, reused) = restoreCheckpoint(for: items)
            // The checkpoint lives in sequence 1 and holds its cells; an unrelated prompt must not inherit that.
            if reusedItems == 0 { dropCheckpoint() }
        }
        // The drafter's cache holds the right tokens as far as this.
        var known = shared
        if let restored = restoreSaved(items, reused: reused) {
            (reusedItems, reused) = (restored.items, restored.positions)
            known = restored.drafter ? reused : 0
            if reused > 0 { restoredPositions = reused }
        }
        alignDrafter(reused: reused, shared: known)
        var mediaContext: (prompt: MediaPrompt, vision: VisionSupport)?
        if let media, let vision { mediaContext = (media, vision) }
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
                var tail = Self.textAfterLastMarker(stablePrefix, marker: vision.marker)
                var tailMark = mark
                // Counted as the picture prompt was tokenized (VisionSupport).
                if model.pieceMode != .plain { (tail, tailMark) = (Self.hiding(mark, in: tail), nil) }
                let stableTail = try tokenize(tail, parseSpecial: true, mark: tailMark).count
                cardEnd = Self.mediaCardEnd(items: items, segments: media.segments, stableTailTokens: stableTail)
            } else if media == nil {
                cardEnd = max(0, try tokenize(stablePrefix, mark: mark).count - Self.cardHeaderMargin)
            }
        }
        let checkpointPlan = needsCheckpoints
            ? Self.checkpointPlan(items: items, reusedItems: reusedItems, microBatch: microBatchSize, end: cardEnd) : nil
        let startCut = try startCut(items, reused: reused)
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
                // The drafter reads the same embeddings as the model. A picture that ends the prompt is decoded the old
                // way, so the drafter falls behind and the reply is written without guesses.
                var onDecoded: ((mtmd_helper_embd_batch) -> Bool)?
                if let drafter, drafter.covers(position), segment.items.upperBound < items.count,
                   let chunk = mtmd_input_chunks_get(media.chunks, segmentIndex) {
                    let start = position
                    let end = position + Int(mtmd_input_chunk_get_n_pos(chunk))
                    onDecoded = { drafter.follow(embeddings: $0, chunkStart: start, nextPosition: end) }
                }
                let (next, status) = vision.evaluate(chunk: segmentIndex, of: media, context: context, position: position,
                                                     batchSize: batchSize, logitsLast: segment.items.upperBound == items.count,
                                                     onDecoded: onDecoded)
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
                    throw Self.imageFailure(status: status, cause: cause)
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
                if let startCut, itemIndex < startCut { end = min(end, startCut) }
                let run = items[itemIndex..<end].map { item -> llama_token in
                    if case .token(let token) = item { return token }
                    return 0  // unreachable: a text segment holds only tokens
                }
                do {
                    try decode(run, from: position, logitsOnLast: end == items.count)
                    // Straight after the decode. A drafter that does not cover what came before refuses, and stays out.
                    _ = drafter?.follow(tokens: run[...], from: position)
                } catch DecodeError.noKVSlot {
                    // The prompt does not fit the cache: the same outcome as a prompt longer than the context.
                    cachedItems = []
                    dropCheckpoint()
                    return GenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                          timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)
                }
                position += end - itemIndex
                itemIndex = end
                if itemIndex == startCut { keepStart(items[0..<itemIndex], positions: position) }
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
        // llama_decode returns while Metal is still computing: the reading ends when the results are there. The first pick
        // would wait for them anyway, so this costs no time.
        llama_synchronize(context)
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
        var tally = DraftTally()
        // A drafter that does not cover the whole prompt stays out of this reply.
        let guesser = drafter.flatMap { $0.covers(position) ? $0 : nil }
        /// Sends one written token; false once the reply is cancelled.
        func write(_ token: llama_token) -> Bool {
            generated += 1
            lastSample = .now
            if firstSample == nil { firstSample = lastSample }
            let count = pieceBytes(token, into: &piece, special: translateInkling || model.markerTokens.contains(token))
            var text = assembler.append(piece[0..<count])
            if let translated = inkling?.feed(text) { text = translated }
            if !text.isEmpty {
                if firstPiece == nil { firstPiece = .now }
                emit(text)
            }
            return !isCancelled()
        }
        while true {
            if isCancelled() { reason = .cancelled; break }
            if generated >= limit { reason = .maxTokens; break }
            let token = pick(sampler, at: -1)
            if llama_vocab_is_eog(model.vocab, token) { reason = .endOfText; break }
            let goesOn = write(token)
            if next >= contextLength { reason = .contextFull; break }
            if !goesOn { reason = .cancelled; break }
            do {
                if let guesser {
                    if let stop = try writeAhead(after: token, drafter: guesser, sampler: sampler, media: mediaContext,
                                                 next: &next, generated: generated, limit: limit, tally: &tally,
                                                 isCancelled: isCancelled, write: write) {
                        reason = stop
                        break
                    }
                } else {
                    try decodeOne(token, at: next)
                    cachedItems.append(.token(token))
                    next += 1
                }
            } catch DecodeError.noKVSlot {
                reason = .contextFull
                break
            } catch {
                cachedItems = []
                throw error
            }
        }
        _ = assembler.finish()
        if let rest = inkling?.finish(), !rest.isEmpty {
            if firstPiece == nil { firstPiece = .now }
            emit(rest)
        }
        // A cancel lands between tokens, so the cache still matches `cachedItems`; only a decode error clears it.
        var result = finish(reason, promptCount, generated, start, promptStart, promptEnd, firstPiece, (firstSample, lastSample), reused: reused)
        if drafter != nil { (result.draftedTokens, result.acceptedTokens) = (tally.drafted, tally.accepted) }
        return result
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

    static func imageFailure(status: Int32, cause: String) -> LlamaEngineError {
        LlamaEngineError(description: cause.isEmpty ? "image evaluation failed (\(status))" : "image evaluation failed: \(cause)")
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
    func takeCheckpoint(_ prefix: ArraySlice<PromptItem>, positions: Int) {
        let started = ContinuousClock.now
        let memory = llama_get_memory(context)
        checkpointItems = nil  // invalid until the copy is verified
        checkpointMark = nil
        checkpointDraft = nil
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
            // Straight after the follow of the decode that ends here.
            checkpointMark = drafter.flatMap { $0.covers(positions) ? $0.mark() : nil }
            if saving?.chat != nil, let drafter, drafter.isWindowed, ChatSaver.hasMemory(0) {
                checkpointDraft = drafter.copyState(upTo: positions)
            }
        } else {
            llama_memory_seq_rm(memory, Self.checkpointSeq, -1, -1)
        }
        if Self.debug {
            let ms = started.duration(to: .now).seconds * 1000
            Self.diagnostic("checkpoint: \(prefix.count) items, \(positions) positions, valid \(checkpointItems != nil), \(String(format: "%.1f", ms)) ms")
        }
    }

    static let debug = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_DEBUG"] == "1"

    /// Forgets the checkpoint and frees the KV/state cells sequence 1 holds.
    func dropCheckpoint() {
        checkpointItems = nil
        checkpointDraft = nil
        checkpointMark = nil
        llama_memory_seq_rm(llama_get_memory(context), Self.checkpointSeq, -1, -1)
    }

    /// Copies the checkpoint into the emptied sequence 0 when it is a prefix of `items`; returns the items and positions
    /// it covers.
    func restoreCheckpoint(for items: [PromptItem]) -> (items: Int, positions: Int) {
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
            checkpointMark = nil
            return (0, 0)
        }
        return (usable, checkpointPositions)
    }

    static func diagnostic(_ line: String) {
        FileHandle.standardError.write(Data("bismuth-engine: \(line)\n".utf8))
    }

    /// Timing definitions. TTFT: first emitted piece minus run start. Prompt tok/s: tokens actually decoded (past the
    /// reused prefix) over the prompt phase, which ends after `llama_synchronize`, once the prompt is computed. Generation
    /// tok/s counts generated - 1 tokens over the interval from the first to the last sampled token (G samples bound G - 1
    /// token intervals; the decode after the last sample is excluded). (llama-bench and LM Studio count generation the same way.)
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
    /// With a `mark` (ControlTokenGuard) the text is tokenized in pieces, so what was marked stays text.
    func tokenize(_ text: String, parseSpecial: Bool = false, mark: Unicode.Scalar? = nil) throws -> [llama_token] {
        let special = parseSpecial ? false : Self.addSpecial(prompt: text, bosText: model.bosText)
        let vocab = model.vocab
        guard let mark else { return try LlamaModel.tokenIDs(vocab, text, addSpecial: special) }
        guard text.utf8.count < Int(Int32.max) / 2 else { throw LlamaEngineError(description: "prompt too large to tokenize") }
        // Never `addSpecial` on a piece: that would put an end token in the middle.
        return try Self.pieceTokens(text, mark: mark, mode: model.pieceMode,
                                    bos: special && llama_vocab_get_add_bos(vocab) ? llama_vocab_bos(vocab) : nil,
                                    eos: special && llama_vocab_get_add_eos(vocab) ? llama_vocab_eos(vocab) : nil) {
            try LlamaModel.tokenIDs(vocab, $0, addSpecial: false)
        }
    }

    /// The pieces of a marked text, joined, between the BOS and EOS given.
    static func pieceTokens(_ text: String, mark: Unicode.Scalar, mode: PieceEncoding.Mode, bos: llama_token?, eos: llama_token?,
                            encode: (String) throws -> [llama_token]) rethrows -> [llama_token] {
        var tokens = bos.map { [$0] } ?? []
        tokens += try PieceEncoding.encode(text, mark: mark, mode: mode, encode: encode)
        if let eos { tokens.append(eos) }
        return tokens
    }

    /// `text` with a zero-width space at each mark, for where a prompt can't be tokenized in pieces.
    static func hiding(_ mark: Unicode.Scalar?, in text: String) -> String {
        guard mark != nil else { return text }
        return PieceEncoding.pieces(text, mark: mark).joined(separator: PieceEncoding.hidden)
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

    enum DecodeError: Error { case noKVSlot }

    func decode(_ tokens: some Collection<llama_token>, from firstPosition: Int, logitsOnLast: Bool,
                logitsOnAll: Bool = false) throws {
        llama_batch_ext_clear(batch)
        var index: Int32 = 0
        let last = Int32(tokens.count) - 1
        for token in tokens {
            guard llama_batch_ext_add_token(batch, 0, token) >= 0 else {
                throw LlamaEngineError(description: "batch rejected a token")
            }
            var position = llama_pos(firstPosition) + index
            llama_batch_ext_set_pos(batch, index, &position)
            llama_batch_ext_set_output_logits(batch, index, logitsOnAll || (logitsOnLast && index == last))
            index += 1
        }
        try process()
    }

    /// One generated token, without building a collection.
    func decodeOne(_ token: llama_token, at position: Int) throws {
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

    /// The chain's choice at batch index `index` (-1: the last one), which it also accepts.
    func pick(_ sampler: UnsafeMutablePointer<llama_sampler>, at index: Int32) -> llama_token {
        guard let observePick else { return llama_sampler_sample(sampler, context, index) }
        let logits = llama_get_logits_ith(context, index)
        let token = llama_sampler_sample(sampler, context, index)
        if let logits { observePick(token, logits) }
        return token
    }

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
    func addToolGrammar(_ gbnf: String, trigger: GrammarTrigger, to chain: UnsafeMutablePointer<llama_sampler>) {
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
