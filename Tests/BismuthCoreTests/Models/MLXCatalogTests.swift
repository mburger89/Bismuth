import Foundation
import Testing
@testable import BismuthCore

@Suite struct MLXCatalogTests {
    private let fm = FileManager.default
    private let config: [String: Any] = ["model_type": "llama", "num_hidden_layers": 4, "num_key_value_heads": 8,
                                         "hidden_size": 4096, "num_attention_heads": 32]

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("mlxcatalog-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func catalog(_ roots: ModelRoots, in temp: URL) -> ModelCatalog {
        ModelCatalog(roots: roots, cacheFile: temp.appendingPathComponent("cache/catalog.json"))
    }

    @Test func huggingFaceListsTheRefsMainSnapshot() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        // Two snapshots share weights written per snapshot; make the newer one differ by writing it separately.
        try MLXFixture.writeHFRepo(root: hub, org: "mlx-community", repo: "Qwen3.5-4B-MLX-4bit", snapshots: ["oldhash"],
                                   main: "oldhash", config: config, weights: ["model.safetensors": 1_000_000])
        let repo = hub.appendingPathComponent("models--mlx-community--Qwen3.5-4B-MLX-4bit")
        let newer = repo.appendingPathComponent("snapshots/newhash")
        try MLXFixture.writeFolder(newer, config: config, weights: ["model.safetensors": 9_000_000])
        let entries = catalog(ModelRoots(huggingFace: hub), in: temp).scan()
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.id == "hf:mlx-community/Qwen3.5-4B-MLX-4bit")
        #expect(entry.displayName == "Qwen3.5-4B-MLX-4bit")
        #expect(entry.source == .huggingFace)
        #expect(entry.format == .mlx)
        #expect(entry.fileURL.lastPathComponent == "oldhash")
        #expect(entry.info?.fileSize == 1_000_000)
    }

    /// Gemma 4 folders with vision weights load as text only (the library reads a picture prompt in one pass), so the library shows
    /// them as models that can't see; a Qwen3-VL folder of the same shape can.
    @Test(arguments: [("gemma4", false), ("gemma4_unified", false), ("qwen3_vl", true)]) func gemma4FoldersShowAsCantSee(_ type: String, _ sees: Bool) throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        var withVision = config
        withVision["model_type"] = type
        withVision["vision_config"] = ["depth": 2] as [String: Any]
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "r", snapshots: ["h"], main: "h", config: withVision)
        let snapshot = hub.appendingPathComponent("models--o--r/snapshots/h")
        try MLXFixture.writeSafetensors(snapshot.appendingPathComponent("model.safetensors"),
                                        tensors: ["model.vision_tower.layers.0.weight", "model.language_model.layers.0.weight"])
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("preprocessor_config.json"))
        let entry = try #require(catalog(ModelRoots(huggingFace: hub), in: temp).scan().first)
        #expect(entry.canSee == sees, "\(type)")
    }

    @Test func huggingFaceWithoutRefsUsesNewestSnapshot() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "r", snapshots: ["older", "newer"], main: nil, config: config)
        let repo = hub.appendingPathComponent("models--o--r/snapshots")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)], ofItemAtPath: repo.appendingPathComponent("older").path)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: repo.appendingPathComponent("newer").path)
        let entries = catalog(ModelRoots(huggingFace: hub), in: temp).scan()
        #expect(entries.first?.fileURL.lastPathComponent == "newer")
    }

    @Test func huggingFaceWithoutOrgDropsIt() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try MLXFixture.writeHFRepo(root: hub, org: "", repo: "gpt2", snapshots: ["h"], main: "h", config: config)
        #expect(catalog(ModelRoots(huggingFace: hub), in: temp).scan().first?.id == "hf:gpt2")
    }

    @Test func huggingFaceGGUFWithoutAChatTemplateIsNotListed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        let snap = hub.appendingPathComponent("models--o--g/snapshots/h")
        try fm.createDirectory(at: snap, withIntermediateDirectories: true)
        try GGUFFixture.write(to: snap.appendingPathComponent("x.gguf"),
                              kv: GGUFFixture.qwenKV().filter { $0.0 != "tokenizer.chat_template" })
        #expect(catalog(ModelRoots(huggingFace: hub), in: temp).scan().isEmpty)
    }

    @Test func lmStudioMLXFolderIsListed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try MLXFixture.writeFolder(lm.appendingPathComponent("mlx-community/Foo-MLX-4bit"), config: config)
        let entry = try #require(catalog(ModelRoots(lmStudio: lm), in: temp).scan().first)
        #expect(entry.id == "lmStudio:mlx-community/Foo-MLX-4bit")
        #expect(entry.displayName == "Foo-MLX-4bit")
        #expect(entry.format == .mlx)
        #expect(entry.projectorURL == nil)
        #expect(entry.knownVisionModel == nil)
    }

    @Test func extraFolderListsMLXAndGGUFSideBySide() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let extra = temp.appendingPathComponent("extra")
        try fm.createDirectory(at: extra, withIntermediateDirectories: true)
        try GGUFFixture.write(to: extra.appendingPathComponent("a.gguf"), kv: GGUFFixture.qwenKV())
        try MLXFixture.writeFolder(extra.appendingPathComponent("mlxmodel"), config: config)
        let entries = catalog(ModelRoots(extraFolders: [extra]), in: temp).scan()
        #expect(entries.count == 2)
        #expect(entries.filter { $0.format == .mlx }.count == 1)
        #expect(entries.filter { $0.format == .gguf }.count == 1)
    }

    @Test func unmountedHuggingFaceRootKeepsEntryOffline() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "r", snapshots: ["h"], main: "h", config: config)
        let cat = catalog(ModelRoots(huggingFace: hub), in: temp)
        let first = cat.scan()
        #expect(first.count == 1 && first[0].isOffline == false)
        try fm.removeItem(at: hub)
        let second = cat.scan()
        #expect(second.map(\.id) == first.map(\.id))
        #expect(second.first?.isOffline == true)
    }

    @Test func oldCacheWithoutFormatDecodesAsGGUF() throws {
        let entry = ModelEntry(id: "x", displayName: "x", source: .folder, fileURL: URL(fileURLWithPath: "/a.gguf"))
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        #expect(object["format"] != nil)
        object.removeValue(forKey: "format")
        let decoded = try JSONDecoder().decode(ModelEntry.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.format == .gguf)
    }

    @Test func seesWithoutProjectorRoundTripsAndOldCachesDecodeAsFalse() throws {
        var entry = ModelEntry(id: "x", displayName: "x", source: .folder, fileURL: URL(fileURLWithPath: "/m"), format: .mlx,
                               seesWithoutProjector: true)
        #expect(entry.canSee)
        let decoded = try JSONDecoder().decode(ModelEntry.self, from: JSONEncoder().encode(entry))
        #expect(decoded.seesWithoutProjector && decoded.canSee)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        object.removeValue(forKey: "seesWithoutProjector")
        let old = try JSONDecoder().decode(ModelEntry.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!old.seesWithoutProjector && !old.canSee)
        entry.seesWithoutProjector = false
        #expect(!entry.canSee)
        entry.projectorURL = URL(fileURLWithPath: "/p.gguf")
        #expect(entry.canSee, "a projector still counts")
    }

    @Test func sightedMLXFolderInAPlainRootCanSee() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try MLXFixture.writeSightedFolder(lm.appendingPathComponent("o/Eyes-MLX"))
        try MLXFixture.writeFolder(lm.appendingPathComponent("o/Blind-MLX"), config: config)
        let entries = catalog(ModelRoots(lmStudio: lm), in: temp).scan()
        #expect(entries.first { $0.displayName == "Eyes-MLX" }?.seesWithoutProjector == true)
        #expect(entries.first { $0.displayName == "Eyes-MLX" }?.projectorURL == nil)
        #expect(entries.first { $0.displayName == "Blind-MLX" }?.canSee == false)
    }

    @Test func sightedMLXFolderInTheHuggingFaceCacheCanSee() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "Eyes", snapshots: ["h"], main: "h", config: MLXFixture.visionConfig,
                                   extraFiles: ["preprocessor_config.json": [:]], tensorNames: MLXFixture.visionTensors)
        let entry = try #require(catalog(ModelRoots(huggingFace: hub), in: temp).scan().first)
        #expect(entry.seesWithoutProjector && entry.canSee)
    }

    @Test func standardRootsIncludeHuggingFaceCache() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let roots = ModelRoots.standard(home: home)
        #expect(roots.huggingFace == home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true))
        let cat = ModelCatalog(roots: roots, cacheFile: URL(fileURLWithPath: "/nonexistent/c.json"))
        #expect(cat.searchedFolders.contains(roots.huggingFace!))
    }

    @Test func halfDownloadedSnapshotsAreListedUnavailable() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        // Dangling weight link.
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "dangling", snapshots: ["h"], main: "h", config: config)
        try fm.removeItem(at: hub.appendingPathComponent("models--o--dangling/blobs/blob4"))
        // Index names a shard that is not there.
        try MLXFixture.writeHFRepo(root: hub, org: "o", repo: "sharded", snapshots: ["h"], main: "h", config: config,
                                   weights: ["model-00001-of-00002.safetensors": 1000])
        let index: [String: Any] = ["weight_map": ["a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors"]]
        try JSONSerialization.data(withJSONObject: index)
            .write(to: hub.appendingPathComponent("models--o--sharded/snapshots/h/model.safetensors.index.json"))
        let entries = catalog(ModelRoots(huggingFace: hub), in: temp).scan()
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        #expect(byID["hf:o/dangling"]?.unavailableReason == "Missing weight file model.safetensors")
        #expect(byID["hf:o/sharded"]?.unavailableReason == "Missing weight file model-00002-of-00002.safetensors")
    }
}
