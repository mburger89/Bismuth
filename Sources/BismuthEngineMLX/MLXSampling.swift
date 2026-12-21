import BismuthCore
import MLX
import MLXLMCommon

enum MLXSampling {
    /// temperature, topP, topK, minP; seed → UInt64; maxTokens nil (the loop enforces it).
    static func parameters(_ s: Sampling) -> GenerateParameters {
        GenerateParameters(maxTokens: nil, temperature: Float(s.temperature), topP: Float(s.topP), topK: s.topK,
                           minP: Float(s.minP),
                           presencePenalty: s.activePresence, presenceContextSize: Sampling.presenceWindow, seed: s.seed.map { UInt64($0) })
    }

    /// eosTokenIds ∪ tokenizer.eosTokenId ∪ extraEOSTokens ids.
    static func stopTokens(configuration: ModelConfiguration, tokenizer: any MLXLMCommon.Tokenizer) -> Set<Int> {
        var ids = configuration.eosTokenIds
        if let eos = tokenizer.eosTokenId { ids.insert(eos) }
        for token in configuration.extraEOSTokens {
            if let id = tokenizer.convertTokenToId(token) { ids.insert(id) }
        }
        return ids
    }
}

/// Sets the logits of the stop tokens to -inf, so a reply never ends by sampling one (`ignoreEOS`).
struct EOSBanProcessor: LogitProcessor {
    private let stopTokens: [Int32]

    init(stopTokens: Set<Int>) {
        self.stopTokens = stopTokens.sorted().map { Int32($0) }
    }

    mutating func prompt(_ prompt: MLXArray) {}

    func process(logits: MLXArray) -> MLXArray {
        let vocab = logits.dim(-1)
        let ids = stopTokens.filter { Int($0) < vocab }
        guard !ids.isEmpty else { return logits }
        var banned = logits
        banned[0..., MLXArray(ids)] = MLXArray(-Float.infinity)
        return banned
    }

    mutating func didSample(token: MLXArray) {}
}
