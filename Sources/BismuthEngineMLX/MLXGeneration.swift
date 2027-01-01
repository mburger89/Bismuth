import BismuthCore
import BismuthEngineCommon
import Foundation
import MLX
import MLXLMCommon

/// The token loop, independent of MLX so it can be unit-tested. Mirrors `LlamaGeneration.runGeneration`.
enum MLXGeneration {
    /// `next` yields sampled token ids (nil = the iterator ended). Tokens are decoded to text by `decode`; `finishDecode`
    /// flushes what the decoder still holds.
    static func run(promptCount: Int, contextLength: Int, sampling: Sampling, stopTokens: Set<Int>,
                    next: () throws -> Int?, decode: (Int) -> String, finishDecode: () -> String,
                    isCancelled: () -> Bool, emit: (String) -> Void,
                    clock: () -> ContinuousClock.Instant = { .now },
                    start startedAt: ContinuousClock.Instant? = nil) rethrows -> EngineGenerateResult {
        // `startedAt` is taken before the TokenIterator is built, because its constructor runs the prefill.
        let start = startedAt ?? clock()
        if promptCount >= contextLength {
            return EngineGenerateResult(stopReason: .contextFull, promptTokens: promptCount, generatedTokens: 0,
                                  timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0, cachedPromptTokens: 0)
        }
        var generated = 0
        var firstPiece: ContinuousClock.Instant?
        var firstSample: ContinuousClock.Instant?
        var lastSample: ContinuousClock.Instant?
        var reason = StopReason.endOfText
        let limit = sampling.maxTokens ?? Int.max
        while true {
            if isCancelled() { reason = .cancelled; break }
            if generated >= limit { reason = .maxTokens; break }
            guard let token = try next() else { reason = .endOfText; break }
            if stopTokens.contains(token), sampling.ignoreEOS != true { reason = .endOfText; break }
            generated += 1
            lastSample = clock()
            if firstSample == nil { firstSample = lastSample }
            let text = decode(token)
            if !text.isEmpty {
                if firstPiece == nil { firstPiece = clock() }
                emit(text)
            }
            if promptCount + generated >= contextLength { reason = .contextFull; break }
        }
        let rest = finishDecode()
        if !rest.isEmpty {
            if firstPiece == nil { firstPiece = clock() }
            emit(rest)
        }
        let ttft = firstPiece.map { start.duration(to: $0).seconds * 1000 } ?? 0
        var tps = 0.0, promptTps = 0.0
        if let firstSample, let lastSample {
            let span = firstSample.duration(to: lastSample).seconds
            if generated > 1, span > 0 { tps = Double(generated - 1) / span }
            let prefill = start.duration(to: firstSample).seconds
            if prefill > 0 { promptTps = Double(promptCount) / prefill }
        }
        return EngineGenerateResult(stopReason: reason, promptTokens: promptCount, generatedTokens: generated,
                              timeToFirstTokenMs: ttft, tokensPerSecond: tps, promptTokensPerSecond: promptTps,
                              cachedPromptTokens: 0)
    }
}

extension MLXGeneration {
    /// Builds the token iterator (whose constructor prefills). A cancel before it starts, or a `CancellationError` thrown
    /// from the chunk loop, returns the "stopped" result instead of a value. Timing semantics are unchanged: the caller
    /// takes its start time before this call, so time to first token still includes the prefill.
    static func prefill<T>(promptCount: Int, isCancelled: () -> Bool, _ build: () throws -> T)
        throws -> (value: T?, stopped: EngineGenerateResult?) {
        let stopped = EngineGenerateResult(stopReason: .cancelled, promptTokens: promptCount, generatedTokens: 0,
                                           timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0,
                                           cachedPromptTokens: 0)
        if isCancelled() { return (nil, stopped) }
        do { return (try build(), nil) } catch is CancellationError { return (nil, stopped) }
    }

    static func cancelledResult(promptCount: Int) -> EngineGenerateResult {
        EngineGenerateResult(stopReason: .cancelled, promptTokens: promptCount, generatedTokens: 0, timeToFirstTokenMs: 0,
                             tokensPerSecond: 0, promptTokensPerSecond: 0, cachedPromptTokens: 0)
    }

    /// The prompt's ids: cut at the mark, so that no control token's text in a message is read as one.
    static func promptTokens(_ prompt: String, mark: Unicode.Scalar?, mode: PieceEncoding.Mode,
                             tokenizer: any MLXLMCommon.Tokenizer) -> [Int] {
        // The template carries BOS itself, as transformers does.
        PieceEncoding.encode(prompt, mark: mark, mode: mode) { tokenizer.encode(text: $0, addSpecialTokens: false) }
    }

    /// Runs one reply on the model. All MLXArray work stays inside `container.perform`.
    static func generate(_ loaded: MLXLoadedModel, prompt: String, mark: Unicode.Scalar? = nil,
                         inputs: [EngineReply.MediaInput] = [], sampling: Sampling, inkling: Bool,
                         isCancelled: @escaping @Sendable () -> Bool,
                         emit: @escaping @Sendable (String) -> Void) async throws -> EngineGenerateResult {
        let contextLength = loaded.contextLength
        let started = ContinuousClock.now
        return try await loaded.container.perform { context in
            let tokens = promptTokens(prompt, mark: mark, mode: loaded.pieceMode, tokenizer: context.tokenizer)
            let stops = MLXSampling.stopTokens(configuration: context.configuration, tokenizer: context.tokenizer)
            var components = GenerationComponents()
            if sampling.ignoreEOS == true {
                components.logitProcessorFactory = { EOSBanProcessor(stopTokens: stops) }
            }
            // With pictures the model's own processor reads them and expands each marker, so the prompt is longer than `tokens`.
            var input = LMInput(tokens: MLXArray(tokens))
            var imageTokens: [Int]?
            var momentTokens: [Int]?
            var promptCount = tokens.count
            if !inputs.isEmpty, let prepared = loaded.prepared {
                if isCancelled() { return cancelledResult(promptCount: promptCount) }
                let made = try await MLXPictures.prepare(context: context, prepared: prepared, tokens: tokens,
                                                         inputs: inputs, limits: loaded.imageLimits,
                                                         tokenSide: loaded.imageTokenPixels)
                input = made.input
                imageTokens = made.imageTokens
                momentTokens = made.momentTokens
                promptCount = input.text.tokens.dim(-1)
            }
            if promptCount >= contextLength {
                var full = run(promptCount: promptCount, contextLength: contextLength, sampling: sampling, stopTokens: stops,
                               next: { nil }, decode: { _ in "" }, finishDecode: { "" }, isCancelled: isCancelled, emit: { _ in })
                full.imageTokens = imageTokens
                full.momentTokens = momentTokens
                return full
            }
            // The constructor prefills in chunks and checks the task's cancellation between them, so a cancelled task
            // stops the prefill at the next chunk boundary instead of after the whole prompt.
            let prefilled = try prefill(promptCount: promptCount, isCancelled: isCancelled) {
                try TokenIterator(input: input, model: context.model,
                                  parameters: MLXSampling.parameters(sampling), components: components)
            }
            guard var iterator = prefilled.value else {
                guard let stopped = prefilled.stopped else { preconditionFailure("prefill gives a value or the stopped result") }
                return stopped
            }
            var decoder = MLXStreamDecoder(tokenizer: context.tokenizer, keepSpecialTokens: inkling)
            var translator = inkling ? InklingStreamTranslator() : nil
            var result = try run(
                promptCount: promptCount, contextLength: contextLength, sampling: sampling, stopTokens: stops,
                next: { iterator.next() },
                decode: { decoder.append($0) },
                finishDecode: { decoder.finish() },
                isCancelled: isCancelled,
                emit: { text in
                    if let out = translator?.feed(text) {
                        if !out.isEmpty { emit(out) }
                    } else {
                        emit(text)
                    }
                },
                start: started)
            if let rest = translator?.finish(), !rest.isEmpty { emit(rest) }
            result.imageTokens = imageTokens
            result.momentTokens = momentTokens
            return result
        }
    }
}
