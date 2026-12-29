import Foundation
import Testing
@testable import BismuthCore

private let gib: UInt64 = 1 << 30

private func fitInfo(trained: Int = 262_144) -> GGUFInfo {
    GGUFInfo(architecture: "qwen3", blockCount: 10, contextLength: trained, embeddingLength: 1024, headCount: 8,
             headCountKV: [8], keyLength: 128, valueLength: 128, fileSize: Int64(2 * gib))
}
private func budget(gpu: UInt64) -> MemoryBudget {
    MemoryBudget(physicalBytes: 64 * gib, gpuWorkingSetBytes: gpu)
}
private func set(_ t: Double, _ p: Double, _ k: Int, _ m: Double, _ pr: Double) -> SamplingSet {
    SamplingSet(temperature: t, topP: p, topK: k, minP: m, presencePenalty: pr)
}
private func sampling(_ s: Sampling) -> SamplingSet {
    SamplingSet(temperature: s.temperature, topP: s.topP, topK: s.topK, minP: s.minP, presencePenalty: s.presencePenalty ?? 0)
}

@Suite struct RecommendedSettingsTests {
    // Resolution
    @Test func familyWinsWhole() {
        let r = RecommendedSettings.recommendedSampling(
            family: .qwen36, file: FileSampling(temperature: 0.4), thinking: true, fileType: nil)
        #expect(r.set == set(0.6, 0.95, 20, 0, 1.5))
        #expect(r.source == .family(.qwen36))
    }
    @Test func fileWinsKeyByKey() {
        let r = RecommendedSettings.recommendedSampling(
            family: nil, file: FileSampling(temperature: 0.4, topK: 30), thinking: true, fileType: nil)
        #expect(r.set == set(0.4, 0.95, 30, 0.05, 0))
        #expect(r.source == .modelFile)
    }
    @Test func inklingUsesFileKeys() {
        let r = RecommendedSettings.recommendedSampling(
            family: .inkling2, file: FileSampling(minP: 0.2), thinking: true, fileType: nil)
        #expect(r.set == set(0.7, 0.95, 40, 0.2, 0))
        #expect(r.source == .modelFile)
    }
    @Test func defaultsOtherwise() {
        let r = RecommendedSettings.recommendedSampling(family: nil, file: nil, thinking: true, fileType: nil)
        #expect(r.set == SamplingTable.todaysDefaults && r.source == .defaults)
        let e = RecommendedSettings.recommendedSampling(family: .inkling2, file: FileSampling(), thinking: false, fileType: nil)
        #expect(e.source == .defaults)
    }

    private func stored(custom: Set<SettingField>, temperature: Double = 0.3, thinking: Bool = true) -> ModelSettings {
        var s = ModelSettings.defaults(for: nil)
        s.sampling.temperature = temperature
        s.thinking = thinking
        s.custom = custom
        return s
    }

    @Test func customFieldKept() {
        let r = RecommendedSettings.resolve(stored: stored(custom: [.temperature]), info: fitInfo(), format: .gguf,
                                            family: .qwen36, budget: budget(gpu: 5 * gib))
        #expect(sampling(r.settings.sampling) == set(0.3, 0.95, 20, 0, 1.5))
        #expect(r.source == .custom)
    }
    @Test func thinkingSwitchMovesOnlyNonCustom() {
        let r = RecommendedSettings.resolve(stored: stored(custom: [.temperature], thinking: false), info: fitInfo(),
                                            format: .gguf, family: .qwen36, budget: budget(gpu: 5 * gib))
        #expect(sampling(r.settings.sampling) == set(0.3, 0.8, 20, 0, 1.5))
        #expect(!r.settings.thinking)
    }
    @Test func thinkingOverrideWins() {
        let r = RecommendedSettings.resolve(stored: stored(custom: [], thinking: true), info: fitInfo(), format: .gguf,
                                            family: .qwen4, budget: budget(gpu: 5 * gib), thinking: false)
        #expect(sampling(r.settings.sampling) == set(0.7, 0.8, 20, 0, 1.5))
    }
    @Test func storedNilUsesDefaultsAndRecommended() {
        let r = RecommendedSettings.resolve(stored: nil, info: fitInfo(), format: .gguf, family: .gemma4,
                                            budget: budget(gpu: 5 * gib))
        #expect(sampling(r.settings.sampling) == set(1.0, 0.95, 64, 0, 0))
        #expect(r.settings.contextLength == 32_768)
        #expect(r.settings.custom == [])
        #expect(r.source == .family(.gemma4))
    }
    @Test func keepsSeedMaxTokensPromptKV() {
        var s = ModelSettings.defaults(for: nil)
        s.sampling.seed = 7; s.sampling.maxTokens = 99; s.systemPrompt = "hi"; s.kvCache = .q8_0
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: nil, budget: budget(gpu: 5 * gib))
        #expect(r.settings.sampling.seed == 7 && r.settings.sampling.maxTokens == 99)
        #expect(r.settings.systemPrompt == "hi" && r.settings.kvCache == .q8_0)
    }

    @Test func followingRecommendedValuesKeepsTheMTPSwitch() {
        var s = stored(custom: [])
        s.mtp = false
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: nil, budget: MemoryBudget(
            physicalBytes: 64 << 30, gpuWorkingSetBytes: 48 << 30))
        #expect(!r.settings.mtp)
        #expect(r.settings.custom == [])
    }

    @Test func labels() {
        #expect(RecommendedSettings.label(.family(.qwen4), thinking: true) == "Recommended for Qwen4 (thinking)")
        #expect(RecommendedSettings.label(.family(.qwen4), thinking: false) == "Recommended for Qwen4 (no thinking)")
        #expect(RecommendedSettings.label(.family(.gemma4), thinking: true) == "Recommended for Gemma 4")
        #expect(RecommendedSettings.label(.modelFile, thinking: true) == "From the model file")
        #expect(RecommendedSettings.label(.custom, thinking: false) == "Custom")
        #expect(RecommendedSettings.label(.defaults, thinking: true) == nil)
    }

    // Fit
    @Test func fitPicksLargestStep() {
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: budget(gpu: 4 * gib)) == 16_384)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: budget(gpu: 5 * gib)) == 32_768)
    }
    @Test func fitStepIncludesTrainedBetweenSteps() {
        #expect(RecommendedSettings.fitContext(info: fitInfo(trained: 20_000), format: .gguf, kvCache: .f16,
                                               budget: budget(gpu: 5 * gib)) == 20_000)
    }
    @Test func fitNeverUsesLimitRaise() {
        // The physical memory would allow it, the GPU working set does not.
        let b = MemoryBudget(physicalBytes: 64 * gib, gpuWorkingSetBytes: 3 * gib)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: b) == 8_192)
    }
    @Test func customContextKept() {
        var s = ModelSettings.defaults(for: nil)
        s.contextLength = 65_536
        s.custom = [.contextLength]
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: nil, budget: budget(gpu: 5 * gib))
        #expect(r.settings.contextLength == 65_536)
    }
    @Test func fitFloors() {
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: budget(gpu: 3 * gib)) == 8_192)
        for gpu in [UInt64(1), 3, 100] {
            #expect(RecommendedSettings.fitContext(info: fitInfo(trained: 4_096), format: .gguf, kvCache: .f16,
                                                   budget: budget(gpu: gpu * gib)) == 4_096)
        }
        #expect(RecommendedSettings.fitContext(info: fitInfo(trained: 0), format: .gguf, kvCache: .f16,
                                               budget: budget(gpu: 100 * gib)) == 32_768)
        #expect(RecommendedSettings.fitContext(info: nil, format: .gguf, kvCache: .f16, budget: budget(gpu: 100 * gib)) == 8_192)
    }
    @Test func fitMLXUsesMLXEstimate() {
        // The 16K step is 3.63 GiB as GGUF but about 3.89 GiB with MLX's 10% headroom; the set is 3.8 GiB.
        let gpu = UInt64(3.8 * Double(gib))
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: budget(gpu: gpu)) == 16_384)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .mlx, kvCache: .f16, budget: budget(gpu: gpu)) == 8_192)
    }

    // Legacy
    @Test func legacyEntryInfersCustom() throws {
        let json = """
        {"contextLength":16384,"sampling":{"temperature":0.3,"topP":0.95,"topK":40,"minP":0.05},
         "systemPrompt":"","thinking":true,"kvCache":"f16"}
        """
        let s = try JSONDecoder().decode(ModelSettings.self, from: Data(json.utf8))
        #expect(s.custom == nil)
        #expect(ModelSettings.legacyCustom(s, trained: 262_144) == [.temperature, .contextLength])
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: .qwen36, budget: budget(gpu: 5 * gib))
        #expect(r.settings.custom == [.temperature, .contextLength])
        #expect(r.settings.sampling.temperature == 0.3 && r.settings.contextLength == 16_384)
        #expect(r.settings.sampling.topP == 0.95 && r.settings.sampling.topK == 20)
    }
    @Test func legacyDefaultsFollowRecommended() throws {
        let json = """
        {"contextLength":8192,"sampling":{"temperature":0.7,"topP":0.95,"topK":40,"minP":0.05},
         "systemPrompt":"","thinking":true,"kvCache":"f16"}
        """
        let s = try JSONDecoder().decode(ModelSettings.self, from: Data(json.utf8))
        #expect(ModelSettings.legacyCustom(s, trained: 262_144) == [])
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: .qwen36, budget: budget(gpu: 5 * gib))
        #expect(r.settings.custom == [])
        #expect(sampling(r.settings.sampling) == set(0.6, 0.95, 20, 0, 1.5))
        #expect(r.settings.contextLength == 32_768)
        #expect(r.source == .family(.qwen36))
    }
    @Test func unknownCustomFieldIsIgnored() throws {
        let json = """
        {"contextLength":8192,"sampling":{"temperature":0.7,"topP":0.95,"topK":40,"minP":0.05},
         "systemPrompt":"","thinking":true,"kvCache":"f16","custom":["topK","futureKnob"]}
        """
        let s = try JSONDecoder().decode(ModelSettings.self, from: Data(json.utf8))
        #expect(s.custom == [.topK])
    }

    private func legacy(context: Int, presence: Double? = nil) throws -> ModelSettings {
        var s = try JSONDecoder().decode(ModelSettings.self, from: Data("""
        {"contextLength":\(context),"sampling":{"temperature":0.7,"topP":0.95,"topK":40,"minP":0.05},
         "systemPrompt":"","thinking":true,"kvCache":"f16"}
        """.utf8))
        s.sampling.presencePenalty = presence
        return s
    }
    @Test func legacyZeroContextIsNeverCustom() throws {
        let s = try legacy(context: 0)
        #expect(ModelSettings.legacyCustom(s, trained: 0) == [])
        #expect(ModelSettings.legacyCustom(s, trained: 262_144) == [])
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: nil, budget: budget(gpu: 5 * gib))
        #expect(r.settings.custom == [] && r.settings.contextLength == 32_768)
    }
    @Test func legacyWithoutInfoDoesNotInferContext() throws {
        let s = try legacy(context: 4_096)
        let r = RecommendedSettings.resolve(stored: s, info: nil, format: .gguf, family: nil, budget: budget(gpu: 5 * gib))
        #expect(r.settings.custom == [])
        #expect(r.settings.contextLength == 8_192)
    }
    @Test func legacyDifferingContextIsCustomWithInfo() throws {
        let s = try legacy(context: 4_096)
        #expect(ModelSettings.legacyCustom(s, trained: 262_144) == [.contextLength])
        #expect(ModelSettings.legacyCustom(s, trained: 4_096) == [])
    }
    @Test func legacyNonZeroPresenceIsCustom() throws {
        let s = try legacy(context: 8_192, presence: 0.5)
        #expect(ModelSettings.legacyCustom(s, trained: 262_144) == [.presencePenalty])
    }
    @Test func customContextAloneKeepsFamilyLabel() {
        var s = ModelSettings.defaults(for: nil)
        s.contextLength = 65_536
        s.custom = [.contextLength]
        let r = RecommendedSettings.resolve(stored: s, info: fitInfo(), format: .gguf, family: .gemma4, budget: budget(gpu: 5 * gib))
        #expect(r.source == .family(.gemma4))
    }
    @Test func malformedCustomDecodesAsNil() throws {
        let json = """
        {"contextLength":8192,"sampling":{"temperature":0.7,"topP":0.95,"topK":40,"minP":0.05},
         "systemPrompt":"","thinking":true,"kvCache":"f16","custom":"topK"}
        """
        let s = try JSONDecoder().decode(ModelSettings.self, from: Data(json.utf8))
        #expect(s.custom == nil)
    }

    @Test func aVisionModelFitsOneStepLowerAtTheLine() {
        let b = budget(gpu: 5 * gib)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: b) == 32_768)
        // A 512 MiB projector file and the picture compute buffer (another 512 MiB) push 32,768 past the line.
        let size: UInt64 = 512 << 20
        #expect(FitEstimator.projectorBytes(fileBytes: size) == size + FitEstimator.projectorComputeBytes)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: b, projectorBytes: size) == 16_384)
        #expect(RecommendedSettings.fitContext(info: fitInfo(), format: .gguf, kvCache: .f16, budget: b, projectorBytes: 0) == 32_768)
    }

    @Test func resolveCountsTheProjector() {
        let b = budget(gpu: 5 * gib)
        let plain = RecommendedSettings.resolve(stored: nil, info: fitInfo(), format: .gguf, family: nil, budget: b)
        let vision = RecommendedSettings.resolve(stored: nil, info: fitInfo(), format: .gguf, family: nil, budget: b, projectorBytes: 512 << 20)
        #expect(plain.settings.contextLength == 32_768)
        #expect(vision.settings.contextLength == 16_384)
    }
}
