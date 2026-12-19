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

    /// The context a new chat gets: 8192, or the trained length when that is smaller. 0 (or less) trained means unknown.
    /// Also what the engines use when asked for "no particular context", so a missing request never allocates a 1M window.
    public static func defaultContext(trained: Int) -> Int {
        let limit = 8192
        return trained > 0 ? min(limit, trained) : limit
    }

    public static func defaults(for info: GGUFInfo?) -> ModelSettings {
        ModelSettings(
            contextLength: defaultContext(trained: info?.contextLength ?? 0),
            sampling: Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, seed: nil, maxTokens: nil),
            systemPrompt: "", thinking: true, kvCache: .f16)
    }
}
