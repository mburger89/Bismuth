import Foundation

public struct ModelSettings: Codable, Sendable, Equatable {
    public var contextLength: Int
    public var sampling: Sampling
    public var systemPrompt: String
    public var thinking: Bool
    public var kvCache: KVCacheType
    /// Faster replies with MTP, for a model that has it. Like `kvCache`, it isn't a `SettingField`. Saved only when off.
    public var mtp: Bool
    /// Even faster replies with a DFlash 2 drafter, for a model it fits. Off until the user turns it on; saved only when on.
    public var dflash: Bool
    /// The fields the user set by hand; the others follow the recommended values. nil only for an entry written by an
    /// older build, whose flags are worked out on read (`legacyCustom`) and written at the next save.
    public var custom: Set<SettingField>?

    private enum CodingKeys: String, CodingKey { case contextLength, sampling, systemPrompt, thinking, kvCache, mtp, dflash, custom }

    /// Keys left out of the JSON at their default value: a saved entry must not carry an old value of one over.
    static let keysOmittedAtDefault = [CodingKeys.mtp.rawValue, CodingKeys.dflash.rawValue]

    public init(contextLength: Int, sampling: Sampling, systemPrompt: String, thinking: Bool, kvCache: KVCacheType,
                mtp: Bool = true, dflash: Bool = false, custom: Set<SettingField>? = []) {
        self.custom = custom
        self.contextLength = contextLength
        self.sampling = sampling
        self.systemPrompt = systemPrompt
        self.thinking = thinking
        self.kvCache = kvCache
        self.mtp = mtp
        self.dflash = dflash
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

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contextLength = try c.decode(Int.self, forKey: .contextLength)
        sampling = try c.decode(Sampling.self, forKey: .sampling)
        systemPrompt = try c.decode(String.self, forKey: .systemPrompt)
        thinking = try c.decode(Bool.self, forKey: .thinking)
        kvCache = try c.decode(KVCacheType.self, forKey: .kvCache)
        mtp = (try? c.decodeIfPresent(Bool.self, forKey: .mtp)) ?? true
        dflash = (try? c.decodeIfPresent(Bool.self, forKey: .dflash)) ?? false
        // Lenient: a field name from a newer build is dropped, and a malformed value reads as absent (nil).
        if let names = try? c.decodeIfPresent([String].self, forKey: .custom) {
            custom = Set(names.compactMap(SettingField.init(rawValue:)))
        } else {
            custom = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(contextLength, forKey: .contextLength)
        try c.encode(sampling, forKey: .sampling)
        try c.encode(systemPrompt, forKey: .systemPrompt)
        try c.encode(thinking, forKey: .thinking)
        try c.encode(kvCache, forKey: .kvCache)
        if !mtp { try c.encode(false, forKey: .mtp) }
        if dflash { try c.encode(true, forKey: .dflash) }
        try c.encodeIfPresent(custom?.map(\.rawValue).sorted(), forKey: .custom)
    }

    /// The flags for an entry saved before they existed: a field is custom when its value differs from the old default
    /// (today's sampling defaults; context `defaultContext(trained:)`). A saved context of 0 (v0.1.0's form for an
    /// unknown trained length) is never custom.
    public static func legacyCustom(_ saved: ModelSettings, trained: Int) -> Set<SettingField> {
        let d = SamplingTable.todaysDefaults
        var out: Set<SettingField> = []
        if saved.sampling.temperature != d.temperature { out.insert(.temperature) }
        if saved.sampling.topP != d.topP { out.insert(.topP) }
        if saved.sampling.topK != d.topK { out.insert(.topK) }
        if saved.sampling.minP != d.minP { out.insert(.minP) }
        if (saved.sampling.presencePenalty ?? 0) != d.presencePenalty { out.insert(.presencePenalty) }
        if saved.contextLength > 0, saved.contextLength != defaultContext(trained: trained) { out.insert(.contextLength) }
        return out
    }
}

/// A setting the user can change by hand. A changed field is "custom" and stops following the recommended value.
public enum SettingField: String, Codable, CaseIterable, Sendable {
    case temperature, topP, topK, minP, presencePenalty, contextLength

    public static let sampling: Set<SettingField> = [.temperature, .topP, .topK, .minP, .presencePenalty]
}
