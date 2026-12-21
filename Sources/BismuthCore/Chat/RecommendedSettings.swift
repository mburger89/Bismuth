import Foundation

/// Where the sampling values on screen come from.
public enum SamplingSource: Equatable, Sendable {
    case family(ModelFamily), modelFile, defaults, custom
}

public enum RecommendedSettings {
    public static let contextCap = 32_768, contextFloor = 8_192
    public static let contextSteps = [8_192, 16_384, 32_768]

    /// Spec ruling 1: a known family's set wins whole; otherwise the file's keys win key by key over today's defaults.
    public static func recommendedSampling(family: ModelFamily?, file: FileSampling?, thinking: Bool, fileType: UInt32?)
        -> (set: SamplingSet, source: SamplingSource) {
        if let family, let set = SamplingTable.set(for: family, thinking: thinking, fileType: fileType) {
            return (set, .family(family))
        }
        if let file, !file.isEmpty {
            var set = SamplingTable.todaysDefaults
            if let v = file.temperature { set.temperature = v }
            if let v = file.topP { set.topP = v }
            if let v = file.topK { set.topK = v }
            if let v = file.minP { set.minP = v }
            if let v = file.presencePenalty { set.presencePenalty = v }
            return (set, .modelFile)
        }
        return (SamplingTable.todaysDefaults, .defaults)
    }

    /// The largest step (8,192, 16,384, 32,768, plus the trained length when between them) whose estimate `.fits`.
    /// Never `.fitsIfLimitRaised`. Capped at the trained length and 32,768; never below 8,192, nor below the trained
    /// length when that is smaller. With no info: 8,192.
    /// `projectorBytes` is the vision projector's file size (0 for none): its weights and compute buffer are counted.
    public static func fitContext(info: GGUFInfo?, format: ModelFormat, kvCache: KVCacheType, budget: MemoryBudget,
                                  projectorBytes: UInt64 = 0) -> Int {
        guard let info else { return ModelSettings.defaultContext(trained: 0) }
        let trained = info.contextLength
        if trained > 0 && trained < contextFloor { return trained }
        var candidates = contextSteps
        if trained > 0 {
            candidates = candidates.filter { $0 <= trained }
            if trained > contextFloor && trained < contextCap { candidates.append(trained) }
        }
        for candidate in candidates.sorted(by: >) {
            var estimate = format == .mlx
                ? FitEstimator.estimateMLX(info, contextLength: candidate)
                : FitEstimator.estimate(info, contextLength: candidate, kvCache: kvCache)
            if projectorBytes > 0 { estimate.computeBytes += FitEstimator.projectorBytes(fileBytes: projectorBytes) }
            if FitEstimator.verdict(estimate, budget: budget) == .fits { return candidate }
        }
        return contextFloor
    }

    /// R4. `stored` nil gives `defaults(for: info)`. `thinking` nil keeps the stored value. Custom fields stay as saved;
    /// the rest follow the recommended set for the Thinking value, and the fit rule for the context.
    /// `canThink` false (the template has no thinking) picks the no-thinking set whatever the Thinking value, which stays as it is.
    public static func resolve(stored: ModelSettings?, info: GGUFInfo?, format: ModelFormat, family: ModelFamily?,
                               budget: MemoryBudget, thinking: Bool? = nil,
                               canThink: Bool = true, projectorBytes: UInt64 = 0) -> (settings: ModelSettings, source: SamplingSource) {
        let base = stored ?? ModelSettings.defaults(for: info)
        var custom: Set<SettingField>
        if let flags = base.custom {
            custom = flags
        } else {
            custom = ModelSettings.legacyCustom(base, trained: info?.contextLength ?? 0)
            // Without the model's info the trained length is unknown, so the context cannot be judged: follow the fit rule.
            if info == nil { custom.remove(.contextLength) }
        }
        let isThinking = thinking ?? base.thinking
        let rec = recommendedSampling(family: family, file: info?.sampling, thinking: isThinking && canThink, fileType: info?.fileType)

        var out = base
        out.thinking = isThinking
        out.custom = custom
        if !custom.contains(.temperature) { out.sampling.temperature = rec.set.temperature }
        if !custom.contains(.topP) { out.sampling.topP = rec.set.topP }
        if !custom.contains(.topK) { out.sampling.topK = rec.set.topK }
        if !custom.contains(.minP) { out.sampling.minP = rec.set.minP }
        if !custom.contains(.presencePenalty) { out.sampling.presencePenalty = rec.set.presencePenalty }
        if !custom.contains(.contextLength) {
            out.contextLength = fitContext(info: info, format: format, kvCache: base.kvCache, budget: budget, projectorBytes: projectorBytes)
        }
        let source: SamplingSource = custom.isDisjoint(with: SettingField.sampling) ? rec.source : .custom
        return (out, source)
    }

    /// The source line's copy; nil for today's defaults.
    public static func label(_ source: SamplingSource, thinking: Bool) -> String? {
        switch source {
        case .custom: "Custom"
        case .modelFile: "From the model file"
        case .defaults: nil
        case .family(let f):
            SamplingTable.differsByThinking(f)
                ? "Recommended for \(f.displayName) (\(thinking ? "thinking" : "no thinking"))"
                : "Recommended for \(f.displayName)"
        }
    }
}
