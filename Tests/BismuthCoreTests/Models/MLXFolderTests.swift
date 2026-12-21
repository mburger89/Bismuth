import Foundation
import Testing
@testable import BismuthCore

@Suite struct MLXFolderTests {
    private let fm = FileManager.default

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("mlxfolder-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func plain(layers: Int = 4, extra: [String: Any] = [:]) -> [String: Any] {
        var config: [String: Any] = ["model_type": "llama", "num_hidden_layers": layers, "num_key_value_heads": 8,
                                     "hidden_size": 4096, "num_attention_heads": 32]
        for (key, value) in extra { config[key] = value }
        return config
    }

    @Test func readsQwen35StyleConfig() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: MLXFixture.qwen35Config,
                                   tokenizer: ["eos_token": "<|im_end|>", "bos_token": NSNull()],
                                   weights: ["model.safetensors": 2_900_000_000])
        let folder = try #require(MLXFolder.read(temp))
        #expect(folder.modelType == "qwen3_5")
        #expect(folder.info.architecture == "qwen3_5")
        #expect(folder.info.blockCount == 32)
        #expect(folder.info.headCountKV.count == 32)
        #expect(folder.info.headCountKV.filter { $0 > 0 } == Array(repeating: 4, count: 8))
        #expect(folder.info.keyLength == 256)
        #expect(folder.info.contextLength == 262_144)
        #expect(folder.info.fileSize == 2_900_000_000)
        #expect(folder.chatTemplate == "{{ messages }}")
        #expect(folder.info.chatTemplate == "{{ messages }}")
        #expect(folder.eosToken == "<|im_end|>")
        #expect(folder.bosToken == "")
        #expect(folder.missingWeights == nil)
    }

    private func folderWithGeneration(_ temp: URL, _ generation: [String: Any]?) throws -> MLXFolderInfo {
        try MLXFixture.writeFolder(temp, config: plain())
        if let generation {
            try JSONSerialization.data(withJSONObject: generation)
                .write(to: temp.appendingPathComponent("generation_config.json"))
        }
        return try #require(MLXFolder.read(temp))
    }

    @Test func mlxGenerationConfigRead() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let folder = try folderWithGeneration(temp, ["temperature": 0.7, "top_p": 0.8, "top_k": 20, "presence_penalty": 1.5])
        #expect(folder.info.sampling == FileSampling(temperature: 0.7, topP: 0.8, topK: 20, minP: nil, presencePenalty: 1.5))
    }

    @Test func mlxWithoutGenerationConfigIsNil() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        #expect(try folderWithGeneration(temp, nil).info.sampling == nil)
    }

    @Test func mlxNonsenseKeysDroppedOneByOne() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let folder = try folderWithGeneration(temp, ["temperature": 50, "top_p": "high", "min_p": 0.05])
        #expect(folder.info.sampling == FileSampling(minP: 0.05))
    }

    @Test func fullAttentionIntervalWithoutLayerTypes() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let config = plain(layers: 8, extra: ["num_key_value_heads": 2, "full_attention_interval": 4])
        try MLXFixture.writeFolder(temp, config: config)
        #expect(MLXFolder.read(temp)?.info.headCountKV == [0, 0, 0, 2, 0, 0, 0, 2])
    }

    @Test func plainConfigCountsEveryLayer() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain())
        let folder = try #require(MLXFolder.read(temp))
        #expect(folder.info.headCountKV == [8, 8, 8, 8])
        #expect(folder.info.keyLength == 128)
        #expect(folder.info.valueLength == 128)
    }

    @Test func templateFromTokenizerConfigWhenNoJinjaFile() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(), tokenizer: ["chat_template": "S"], template: nil)
        #expect(MLXFolder.read(temp)?.chatTemplate == "S")
        let list: [[String: String]] = [["name": "tool_use", "template": "A"], ["name": "default", "template": "B"]]
        try MLXFixture.writeFolder(temp, config: plain(), tokenizer: ["chat_template": list], template: nil)
        #expect(MLXFolder.read(temp)?.chatTemplate == "B")
    }

    @Test func bosAndEosAsObjects() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(),
                                   tokenizer: ["bos_token": ["content": "<s>"], "eos_token": ["content": "</s>"]])
        let folder = try #require(MLXFolder.read(temp))
        #expect(folder.bosToken == "<s>")
        #expect(folder.eosToken == "</s>")
    }

    @Test func contextFallsBackToModelMaxLengthThen8192() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(), tokenizer: ["model_max_length": 32768])
        #expect(MLXFolder.read(temp)?.info.contextLength == 32768)
        try MLXFixture.writeFolder(temp, config: plain(), tokenizer: ["model_max_length": 1_000_000_000_000_000])
        #expect(MLXFolder.read(temp)?.info.contextLength == 8192)
        try MLXFixture.writeFolder(temp, config: plain(), tokenizer: [:])
        #expect(MLXFolder.read(temp)?.info.contextLength == 8192)
    }

    @Test func unsupportedModelTypeIsNotAModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(extra: ["model_type": "not_a_model"]))
        #expect(MLXFolder.read(temp) == nil)
    }

    @Test func noSafetensorsIsNotAModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(), weights: [:])
        #expect(MLXFolder.read(temp) == nil)
    }

    @Test func noTokenizerIsNotAModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain())
        try fm.removeItem(at: temp.appendingPathComponent("tokenizer.json"))
        #expect(MLXFolder.read(temp) == nil)
    }

    @Test func missingShardIsUnavailable() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(), weights: ["model-00001-of-00002.safetensors": 1000])
        let index: [String: Any] = ["weight_map": ["a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors"]]
        try JSONSerialization.data(withJSONObject: index).write(to: temp.appendingPathComponent("model.safetensors.index.json"))
        #expect(MLXFolder.read(temp)?.missingWeights == "Missing weight file model-00002-of-00002.safetensors")
    }

    @Test func danglingWeightSymlinkIsUnavailable() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeFolder(temp, config: plain(), weights: [:])
        try fm.createSymbolicLink(atPath: temp.appendingPathComponent("model.safetensors").path, withDestinationPath: "missing-blob")
        let folder = try #require(MLXFolder.read(temp))
        #expect(folder.missingWeights == "Missing weight file model.safetensors")
    }

    @Test func weightsSizeFollowsSymlinks() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try MLXFixture.writeHFRepo(root: temp, org: "o", repo: "r", snapshots: ["abc"], main: "abc", config: plain(),
                                   weights: ["model.safetensors": 5_000_000])
        let snap = temp.appendingPathComponent("models--o--r/snapshots/abc")
        #expect(MLXFolder.read(snap)?.info.fileSize == 5_000_000)
    }

    @Test func hostileNumbersNeverTrap() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hostile: [Any] = [1e30, -4, 1_000_000_000_000, "32", NSNull(), -1e30]
        for value in hostile {
            try MLXFixture.writeFolder(temp, config: plain(extra: ["num_hidden_layers": value]))
            #expect(MLXFolder.read(temp) == nil)
            try MLXFixture.writeFolder(temp, config: plain(extra: ["num_key_value_heads": value, "hidden_size": value,
                                                                   "max_position_embeddings": value]))
            _ = MLXFolder.read(temp)
            try MLXFixture.writeFolder(temp, config: plain(), tokenizer: ["model_max_length": value])
            _ = MLXFolder.read(temp)
        }
    }
}

// MARK: - Which folders can see

@Suite struct MLXVisionDetectionTests {
    private let fm = FileManager.default
    private static let visionNames = ["model.vision_tower.layers.0.weight", "model.language_model.layers.0.weight"]
    private static let textNames = ["model.language_model.layers.0.weight", "lm_head.weight"]

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("mlxvision-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A qwen3_vl-shaped folder; each option can be turned off to make one condition fail.
    private func folder(_ temp: URL, modelType: String = "qwen3_vl", visionConfig: Bool = true, processor: String? = "preprocessor_config.json",
                        index: [String]? = nil, header: [String]? = nil, rawLength: UInt64? = nil) throws -> MLXFolderInfo? {
        var config: [String: Any] = ["model_type": modelType, "num_hidden_layers": 4, "num_key_value_heads": 2,
                                     "hidden_size": 256, "num_attention_heads": 4]
        if visionConfig { config["vision_config"] = ["depth": 2] as [String: Any] }
        try MLXFixture.writeFolder(temp, config: config, weights: [:])
        let weights = temp.appendingPathComponent("model.safetensors")
        if let header { try MLXFixture.writeSafetensors(weights, tensors: header, rawLength: rawLength) }
        else if let rawLength { try MLXFixture.writeSafetensors(weights, tensors: [], rawLength: rawLength) }
        else { try MLXFixture.writeSafetensors(weights, tensors: Self.textNames) }
        if let index { try MLXFixture.writeIndex(temp, tensors: index) }
        if let processor { try Data("{}".utf8).write(to: temp.appendingPathComponent(processor)) }
        return MLXFolder.read(temp)
    }

    @Test func indexWithVisionWeightsCanSee() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, index: Self.visionNames))
        #expect(info.vision?.marker == "<|vision_start|><|image_pad|><|vision_end|>")
    }

    @Test func indexWithoutVisionWeightsIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        // The header would say yes; the index wins.
        let info = try #require(try folder(temp, index: Self.textNames, header: Self.visionNames))
        #expect(info.vision == nil)
    }

    @Test func headerWithVisionWeightsCanSee() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        #expect(try folder(temp, header: Self.visionNames)?.vision != nil)
    }

    @Test func headerWithoutVisionWeightsIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, header: Self.textNames))
        #expect(info.vision == nil)
    }

    @Test func everyKindOfVisionWeightNameCounts() throws {
        for name in ["a.vision_tower.w", "a.vision_model.w", "a.vision_encoder.w", "a.vision_embedder.w", "model.visual.blocks.0.w"] {
            let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
            #expect(try folder(temp, header: [name])?.vision != nil, "\(name)")
        }
    }

    @Test func noVisionConfigIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        // A conversion that kept the vision weights but dropped the config can't be run as a picture model.
        let info = try #require(try folder(temp, visionConfig: false, header: Self.visionNames))
        #expect(info.vision == nil)
    }

    @Test func visionConfigWithoutVisionWeightsIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, visionConfig: true, header: Self.textNames))
        #expect(info.vision == nil)
    }

    @Test func noProcessorFileIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, processor: nil, header: Self.visionNames))
        #expect(info.vision == nil)
    }

    @Test func processorConfigAlsoCounts() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        #expect(try folder(temp, processor: "processor_config.json", header: Self.visionNames)?.vision != nil)
    }

    @Test func pixtralStaysTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, modelType: "pixtral", header: Self.visionNames))
        #expect(info.vision == nil)
    }

    /// The library reads a prompt with a picture in one pass for Gemma 4 (scores for every position), so such a folder is text-only.
    @Test(arguments: ["gemma4", "gemma4_unified"]) func gemma4FoldersStayTextOnly(_ modelType: String) throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, modelType: modelType, header: Self.visionNames))
        #expect(info.vision == nil)
    }

    @Test func hostileHeaderLengthsAreTextOnlyAndDontTrap() throws {
        let lengths: [UInt64] = [UInt64.max, 0, 1 << 40, (64 << 20) + 1, 100_000]
        for length in lengths {
            let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
            let info = try #require(try folder(temp, header: [], rawLength: length), "length \(length)")
            #expect(info.vision == nil, "length \(length)")
        }
    }

    @Test func aTruncatedFileIsTextOnly() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let info = try #require(try folder(temp, header: Self.visionNames))
        try Data([1, 2, 3]).write(to: temp.appendingPathComponent("model.safetensors"))
        #expect(MLXFolder.read(temp)?.vision == nil)
        #expect(info.vision != nil)
    }

    @Test func guardedStringsCoverWhatAProcessorExpands() {
        let qwen = MLXVisionFamily.family(for: "qwen3_5")
        #expect(qwen?.isQwen == true)
        let guarded = Set(qwen?.guardedStrings ?? [])
        #expect(guarded.isSuperset(of: ["<|image_pad|>", "<|vision_start|>", "<|vision_end|>"]))
        #expect(MLXVisionFamily.family(for: "gemma3")?.isQwen == false)
        #expect(MLXVisionFamily.family(for: "gemma3")?.guardedStrings == ["<start_of_image>"])
    }

    @Test func markersByFamily() {
        let qwen = "<|vision_start|><|image_pad|><|vision_end|>"
        for type in ["qwen2_vl", "qwen2_5_vl", "qwen3_vl", "qwen3_5", "qwen3_5_moe", "qwen3_8", "qwen3_8_moe"] {
            #expect(MLXVisionFamily.family(for: type)?.marker == qwen, "\(type)")
        }
        #expect(MLXVisionFamily.family(for: "gemma3")?.marker == "<start_of_image>")
        // mistral3 takes one picture only and re-encodes the prompt, so it stays text-only.
        for type in ["mistral3", "paligemma", "idefics3", "pixtral", "llama", "qwen3", "gemma4", "gemma4_unified", "qwen3_vl_moe"] {
            #expect(MLXVisionFamily.family(for: type) == nil, "\(type)")
        }
    }
}
