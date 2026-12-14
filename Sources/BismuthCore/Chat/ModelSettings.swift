import Foundation

public struct ModelSettings: Codable, Sendable, Equatable {
    public var contextLength: Int
    public var sampling: Sampling
    public var systemPrompt: String
    public var thinking: Bool
    public var kvCache: KVCacheType

    public init(contextLength: Int, sampling: Sampling, systemPrompt: String, thinking: Bool, kvCache: KVCacheType) {
        self.contextLength = contextLength
        self.sampling = sampling
        self.systemPrompt = systemPrompt
        self.thinking = thinking
        self.kvCache = kvCache
    }

    public static func defaults(for info: GGUFInfo?) -> ModelSettings {
        ModelSettings(
            contextLength: min(8192, info?.contextLength ?? 8192),
            sampling: Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, seed: nil, maxTokens: nil),
            systemPrompt: "", thinking: true, kvCache: .f16)
    }
}
