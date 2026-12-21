import Foundation

/// The five sampling values a family recommends. `topK` 0 means off.
public struct SamplingSet: Equatable, Sendable {
    public var temperature: Double, topP: Double
    public var topK: Int
    public var minP: Double, presencePenalty: Double

    public init(temperature: Double, topP: Double, topK: Int, minP: Double, presencePenalty: Double) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.presencePenalty = presencePenalty
    }
}

/// Recommended sampling per model family, from Unsloth's published values (inference_defaults.json, its Qwen sampling
/// table and the Qwen4 docs). Where code and docs disagree the code wins.
public enum SamplingTable {
    public static let todaysDefaults = SamplingSet(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, presencePenalty: 0)

    /// nil for Inkling 2, which has no set. `fileType` picks Qwen4's low-bit change (IQ2_XXS 19, IQ1_S 24, IQ1_M 31).
    public static func set(for family: ModelFamily, thinking: Bool, fileType: UInt32?) -> SamplingSet? {
        func s(_ t: Double, _ p: Double, _ k: Int, _ m: Double, _ pr: Double) -> SamplingSet {
            SamplingSet(temperature: t, topP: p, topK: k, minP: m, presencePenalty: pr)
        }
        switch family {
        case .qwen25: return s(0.7, 0.8, 20, 0, 0)
        case .qwen3: return thinking ? s(0.6, 0.95, 20, 0, 0) : s(0.7, 0.8, 20, 0, 0)
        case .qwen35, .qwen36, .qwen38: return thinking ? s(0.6, 0.95, 20, 0, 1.5) : s(0.7, 0.8, 20, 0, 1.5)
        case .qwen4:
            var set = thinking ? s(1.0, 0.95, 20, 0, 0) : s(0.7, 0.8, 20, 0, 1.5)
            if let fileType, [19, 24, 31].contains(fileType) {
                set.minP = 0.01
                set.presencePenalty = 1.5
            }
            return set
        case .gemma2, .gemma3, .gemma4: return s(1.0, 0.95, 64, 0, 0)
        case .gptOSS: return s(1.0, 1.0, 0, 0.01, 0)
        case .deepseekR1, .deepseekV3: return s(0.6, 0.95, 0, 0.01, 0)
        case .deepseekV4: return s(1.0, 1.0, 0, 0, 0)
        case .llama3: return s(1.5, 0.95, 0, 0.1, 0)
        case .llama4: return s(1.0, 0.9, 0, 0.01, 0)
        case .inkling2: return nil
        }
    }

    /// True when the family's thinking-on and thinking-off sets differ (derived from the table).
    public static func differsByThinking(_ family: ModelFamily) -> Bool {
        set(for: family, thinking: true, fileType: nil) != set(for: family, thinking: false, fileType: nil)
    }
}
