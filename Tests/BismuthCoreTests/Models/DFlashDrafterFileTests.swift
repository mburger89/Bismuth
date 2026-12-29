import Foundation
import Testing
@testable import BismuthCore

@Suite struct DFlashDrafterFileTests {
    private let fm = FileManager.default

    private static func info(architecture: String = "qwen35", name: String? = "Qwen3.8 27B", blocks: Int = 65,
                             width: Int = 5120) -> GGUFInfo {
        GGUFInfo(architecture: architecture, name: name, blockCount: blocks, contextLength: 262_144, embeddingLength: width,
                 headCount: 24, headCountKV: [4], keyLength: 256, valueLength: 256, fileSize: 1 << 30)
    }

    private func entry(_ info: GGUFInfo?, display: String = "Qwen3.8 27B", file: String = "model.gguf",
                       format: ModelFormat = .gguf) -> ModelEntry {
        ModelEntry(id: "m", displayName: display, source: .folder, fileURL: URL(fileURLWithPath: "/models/\(file)"),
                   info: info, format: format)
    }

    @Test func theKnownFile() {
        let known = KnownDrafter.qwen38_27B
        #expect(known.fileName == "Qwen3.8-27B-DFlash2-Q4_K_M.gguf")
        #expect(known.bytes == 1_143_006_816)
        #expect(known.sha256 == "d169ad335929adc0d77e10e2523f968f3e75f547637ad739b0a137ccde111b5f")
        #expect(known.url.absoluteString == "https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/resolve/"
                + "144eb06583b4fb0b6e54bc814b16a206a240f4d2/Qwen3.8-27B-DFlash2-Q4_K_M.gguf")
    }

    /// 64 layers besides the MTP layer, which a real header counts in `block_count`.
    @Test(arguments: [64, 65]) func matchesWithAndWithoutTheMTPLayer(blocks: Int) {
        #expect(KnownDrafter.matching(entry(Self.info(blocks: blocks))) == .qwen38_27B)
    }

    @Test(arguments: ["Qwen3.8-27B", "qwen3.8 27b", "Qwen_3.8_27B-Uncensored", "QWEN3.8-27b-abliterated"])
    func matchesByAnyOfItsThreeNames(name: String) {
        let plain = Self.info(name: nil)
        #expect(KnownDrafter.matching(entry(Self.info(name: name), display: "x")) != nil)
        #expect(KnownDrafter.matching(entry(plain, display: name)) != nil)
        #expect(KnownDrafter.matching(entry(plain, display: "x", file: "\(name)-Q4_K_M.gguf")) != nil)
    }

    @Test func doesNotMatchOtherModels() {
        #expect(KnownDrafter.matching(entry(Self.info(name: "Qwen3.5 27B"), display: "Qwen3.5 27B")) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(name: "Qwen3.8 35B"), display: "Qwen3.8 35B")) == nil)
        // The words must be in one name, not spread over two.
        #expect(KnownDrafter.matching(entry(Self.info(name: "Qwen3.8"), display: "27B", file: "a.gguf")) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(architecture: "qwen35moe"))) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(blocks: 40))) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(blocks: 66))) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(width: 4096))) == nil)
        #expect(KnownDrafter.matching(entry(Self.info(), format: .mlx)) == nil)
        #expect(KnownDrafter.matching(entry(nil)) == nil)
    }

    @Test func fitAddsTheFileFiveLayersOfF16CacheAndBuffers() {
        let bytes = FitEstimator.dflashBytes(Self.info(), fileBytes: 1_000, contextLength: 8192)
        let layer: UInt64 = 8192 * 4 * 512 * 2
        #expect(bytes == 1_000 + 5 * layer + 512 << 20)
    }

    @Test func draftersFolderSitsInTheDataFolderAndIsNotCreated() {
        let base = fm.temporaryDirectory.appendingPathComponent("drafters-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let folder = BismuthPaths.draftersDirectory(environment: ["BISMUTH_DATA_DIR": base.path])
        #expect(folder.path == base.appendingPathComponent("Drafters").path)
        #expect(!fm.fileExists(atPath: folder.path))
    }

    // MARK: - Never listed

    private func drafterKV(complete: Bool = true) -> [(String, GGUFFixture.Value)] {
        var kv: [(String, GGUFFixture.Value)] = [("general.architecture", .string("dflash")),
                                                 ("general.name", .string("Qwen3.8-27B-DFlash2"))]
        if complete {
            kv += [("dflash.block_count", .u32(5)), ("dflash.context_length", .u32(262_144)),
                   ("dflash.embedding_length", .u32(5120)), ("dflash.attention.head_count", .u32(32)),
                   ("tokenizer.chat_template", .string("{{ messages }}"))]
        }
        return kv
    }

    @Test(arguments: [true, false]) func aDrafterIsNeverListed(complete: Bool) throws {
        let temp = fm.temporaryDirectory.appendingPathComponent("dflash-list-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm/pub/repo"), added = temp.appendingPathComponent("added")
        let ollama = temp.appendingPathComponent("ollama")
        let hub = temp.appendingPathComponent("hub/models--a--b/snapshots/s")
        let blobs = ollama.appendingPathComponent("blobs")
        let manifest = ollama.appendingPathComponent("manifests/r/library/d")
        for folder in [lm, added, hub, blobs, manifest] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let loose = temp.appendingPathComponent("loose.gguf")
        for url in [lm.appendingPathComponent("d.gguf"), added.appendingPathComponent("d.gguf"), loose,
                    hub.appendingPathComponent("d.gguf"), blobs.appendingPathComponent("sha256-ab")] {
            try GGUFFixture.write(to: url, kv: drafterKV(complete: complete))
        }
        try Data(#"{"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:ab"}]}"#.utf8)
            .write(to: manifest.appendingPathComponent("latest"))
        try GGUFFixture.write(to: added.appendingPathComponent("chat.gguf"), kv: GGUFFixture.qwenKV())
        let catalog = ModelCatalog(roots: ModelRoots(lmStudio: temp.appendingPathComponent("lm"), ollama: ollama,
                                                     huggingFace: temp.appendingPathComponent("hub")),
                                   cacheFile: temp.appendingPathComponent("cache.json"))
        let folderPlace = ModelLocation(path: added.path, kind: .folder), filePlace = ModelLocation(path: loose.path, kind: .file)
        let scan = catalog.scan(added: [folderPlace, filePlace])
        #expect(scan.entries.map { $0.fileURL.lastPathComponent } == ["chat.gguf"])
        #expect(scan.locations[folderPlace.id] == .found(models: 1, leftOut: 0), "a drafter isn't counted as left out")
        #expect(scan.locations[filePlace.id] == .problem("This file helps another model guess. It isn\u{2019}t a chat model."))
    }

    /// An older build listed it and cached it; the entry must not come back, even while its drive is away.
    @Test func aCachedDrafterIsDropped() throws {
        let temp = fm.temporaryDirectory.appendingPathComponent("dflash-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        let gone = temp.appendingPathComponent("unplugged")
        let cache = temp.appendingPathComponent("cache.json")
        let old = ModelEntry(id: "lmStudio:d.gguf", displayName: "D", source: .lmStudio,
                             fileURL: gone.appendingPathComponent("d.gguf"), info: Self.info(architecture: "dflash"))
        try JSONEncoder().encode([old]).write(to: cache)
        #expect(ModelCatalog(roots: ModelRoots(lmStudio: gone), cacheFile: cache).scan().isEmpty)
    }
}
