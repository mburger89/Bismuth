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
