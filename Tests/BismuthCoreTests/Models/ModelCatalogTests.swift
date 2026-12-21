import Foundation
import Testing
@testable import BismuthCore

@Suite struct ModelCatalogTests {
    private let fm = FileManager.default

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("catalog-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeGGUF(_ url: URL, name: String? = nil) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var kv = GGUFFixture.qwenKV()
        if let name { kv[1] = ("general.name", .string(name)) }
        try GGUFFixture.write(to: url, kv: kv)
    }

    private func catalog(_ roots: ModelRoots, in temp: URL) -> ModelCatalog {
        ModelCatalog(roots: roots, cacheFile: temp.appendingPathComponent("cache/catalog.json"))
    }

    private func roots(lmStudio: URL? = nil, hermes: URL? = nil, ollama: URL? = nil) -> ModelRoots {
        ModelRoots(lmStudio: lmStudio, hermes: hermes, ollama: ollama, extraFolders: [])
    }

    private func writeManifest(_ root: URL, path: String, layers: String) throws {
        let url = root.appendingPathComponent("manifests/registry.ollama.ai/\(path)")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"schemaVersion\":2,\"layers\":[\(layers)]}".utf8).write(to: url)
    }

    @Test func findsLMStudioModelsRecursively() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("pub/repo/a.gguf"))
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.map(\.id) == ["lmStudio:pub/repo/a.gguf"])
        #expect(entries[0].source == .lmStudio)
        #expect(entries[0].displayName == "Qwen3 Test")
        #expect(entries[0].info?.blockCount == 48)
        #expect(entries[0].isOffline == false)
    }

    @Test func oddGeneralNameFallsBackToTheFileStem() {
        let name = ModelCatalog.displayName(generalName: "Lmstudio Community_Nn", fileName: "NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf")
        #expect(name == "NVIDIA-Nemotron-3-Nano-4B")
        #expect(ModelCatalog.displayName(generalName: "Qwen3.6-35B-A3B", fileName: "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf") == "Qwen3.6-35B-A3B")
        #expect(ModelCatalog.displayName(generalName: nil, fileName: "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf") == "Qwen3.6-35B-A3B")
        // A file word inside a metadata word still agrees (`qwen` in `Qwen3.6`).
        #expect(ModelCatalog.displayName(generalName: "Qwen3.6-35B-A3B", fileName: "qwen.gguf") == "Qwen3.6-35B-A3B")
        // No word to compare with: the metadata name stays.
        #expect(ModelCatalog.displayName(generalName: "Qwen3 Test", fileName: "a.gguf") == "Qwen3 Test")
    }

    @Test func junkMetadataNamesFallBackToTheFileStem() {
        let cases: [(name: String, file: String, shown: String)] = [
            ("Merged Bf16", "Foo-Bar-Merged-BF16.gguf", "Foo-Bar-Merged"),
            ("Hf Iq4", "Foo-Bar-IQ4_XS.gguf", "Foo-Bar"),
            ("Out 00001", "Foo-Bar-00001-of-00002.gguf", "Foo-Bar"),
            ("Model 30B", "Foo-Bar-30B-Q4_K_M.gguf", "Foo-Bar-30B"),
            ("Instruct", "Foo-Bar-Instruct-Q4_K_M.gguf", "Foo-Bar-Instruct"),
            // Nothing informative left in the file name: the metadata name stays.
            ("MiniCPM-V 2.6", "ggml-model-Q4_K_M.gguf", "MiniCPM-V 2.6"),
            ("Some Model", "unsloth.Q4_K_M.gguf", "Some Model"),
            ("Phi3", "Phi-3-mini-4k-instruct-q4.gguf", "Phi3"),
            ("Lmstudio Community_Nn", "NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf", "NVIDIA-Nemotron-3-Nano-4B")]
        for item in cases { #expect(ModelCatalog.displayName(generalName: item.name, fileName: item.file) == item.shown, "\(item.file)") }
    }

    @Test func moreQuantSuffixesAreStripped() {
        let cases = ["gpt-oss-20b-MXFP4.gguf": "gpt-oss-20b", "x-fp16.gguf": "x", "x-FP16.gguf": "x", "y-TQ1_0.gguf": "y",
                     "y-TQ2_0.gguf": "y", "Model.i1-Q4_K_M.gguf": "Model", "z.i1.gguf": "z"]
        for (file, expected) in cases { #expect(ModelCatalog.strippedStem(file) == expected, "\(file)") }
    }

    @Test func quantSuffixesAreStripped() {
        let cases = ["m-Q8_0.gguf": "m", "Llama-3.1-8B-Instruct.Q5_K_M.gguf": "Llama-3.1-8B-Instruct", "x-IQ4_XS.gguf": "x",
                     "x-BF16.gguf": "x", "x-f16.gguf": "x", "Big-Q4_K_M-00001-of-00003.gguf": "Big", "plain.gguf": "plain"]
        for (file, expected) in cases { #expect(ModelCatalog.strippedStem(file) == expected, "\(file)") }
    }

    @Test func scanShowsTheFileStemForAnOddGeneralName() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("lmstudio-community/NVIDIA-Nemotron-3-Nano-4B-GGUF/NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf"),
                      name: "Lmstudio Community_Nn")
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.map(\.displayName) == ["NVIDIA-Nemotron-3-Nano-4B"])
        #expect(entries[0].info?.name == "Lmstudio Community_Nn")
    }

    @Test func skipsMMProjFiles() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("pub/repo/a.gguf"))
        try writeGGUF(lm.appendingPathComponent("pub/repo/mmproj-x.gguf"))
        #expect(catalog(roots(lmStudio: lm), in: temp).scan().map(\.id) == ["lmStudio:pub/repo/a.gguf"])
    }

    @Test func neverListsMTPSidecars() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let dir = lm.appendingPathComponent("pub/qwen4")
        for index in 1...3 { try writeGGUF(dir.appendingPathComponent("Qwen4-Q4_K_M-0000\(index)-of-00003.gguf")) }
        try writeGGUF(dir.appendingPathComponent("mmproj-Qwen4-F16.gguf"))
        try writeGGUF(dir.appendingPathComponent("mtp-Qwen4-Q8_0.gguf"))
        try writeGGUF(dir.appendingPathComponent("MTP-Upper.gguf"))
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.map(\.id) == ["lmStudio:pub/qwen4/Qwen4-Q4_K_M-00001-of-00003.gguf"])
        #expect(entries.first?.projectorURL?.lastPathComponent == "mmproj-Qwen4-F16.gguf")
    }

    @Test func listsOnlyFirstShardOfSplitModels() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        for index in 1...3 { try writeGGUF(lm.appendingPathComponent("r/m-0000\(index)-of-00003.gguf")) }
        #expect(catalog(roots(lmStudio: lm), in: temp).scan().map(\.id) == ["lmStudio:r/m-00001-of-00003.gguf"])
    }

    @Test func resolvesOllamaManifestToBlob() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let ollama = temp.appendingPathComponent("ollama")
        try writeGGUF(ollama.appendingPathComponent("blobs/sha256-abc"))
        try writeManifest(ollama, path: "library/qwen2.5-coder/7b", layers: """
            {"mediaType":"application/vnd.ollama.image.model","digest":"sha256:abc","size":1},
            {"mediaType":"application/vnd.ollama.image.params","digest":"sha256:def","size":1}
            """)
        let entries = catalog(roots(ollama: ollama), in: temp).scan()
        #expect(entries.map(\.id) == ["ollama:qwen2.5-coder:7b"])
        #expect(entries[0].displayName == "qwen2.5-coder:7b")
        #expect(entries[0].source == .ollama)
        #expect(entries[0].fileURL.lastPathComponent == "sha256-abc")
        #expect(entries[0].info != nil)
    }

    @Test func ollamaNonLibraryNamespaceIsPrefixed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let ollama = temp.appendingPathComponent("ollama")
        try writeGGUF(ollama.appendingPathComponent("blobs/sha256-abc"))
        try writeManifest(ollama, path: "someone/thing/latest", layers:
            "{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:abc\"}")
        #expect(catalog(roots(ollama: ollama), in: temp).scan().map(\.id) == ["ollama:someone/thing:latest"])
    }

    @Test func skipsOllamaManifestWithoutModelLayer() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let ollama = temp.appendingPathComponent("ollama")
        let url = ollama.appendingPathComponent("manifests/registry.ollama.ai/library/mlx-thing/latest")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
            {"schemaVersion":2,"runner":"mlx","layers":[{"mediaType":"application/vnd.ollama.image.tensor","digest":"sha256:t1"}]}
            """.utf8).write(to: url)
        #expect(catalog(roots(ollama: ollama), in: temp).scan().isEmpty)
    }

    @Test func findsHermesFlatFiles() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hermes = temp.appendingPathComponent("hermes")
        try writeGGUF(hermes.appendingPathComponent("Big-Model.gguf"), name: "Big")
        let entries = catalog(roots(hermes: hermes), in: temp).scan()
        #expect(entries.map(\.id) == ["hermes:Big-Model.gguf"])
        #expect(entries[0].displayName == "Big")
    }

    @Test func extraFolderUsesAbsolutePathId() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let folder = temp.appendingPathComponent("extra")
        try writeGGUF(folder.appendingPathComponent("x.gguf"))
        let entries = catalog(ModelRoots(extraFolders: [folder]), in: temp).scan()
        #expect(entries.count == 1)
        #expect(entries[0].id.hasPrefix("folder:/"))
        #expect(entries[0].id.hasSuffix("/extra/x.gguf"))
    }

    @Test func unreachableRootReturnsCachedEntriesAsOffline() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("pub/repo/a.gguf"))
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        let first = catalog.scan()
        try fm.removeItem(at: lm)
        let second = catalog.scan()
        #expect(second.map(\.id) == first.map(\.id))
        #expect(second.allSatisfy { $0.isOffline })
        #expect(second[0].info == first[0].info)
    }

    @Test func deletedFileOnReachableRootIsDropped() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("a.gguf"))
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        #expect(catalog.scan().count == 1)
        try fm.removeItem(at: lm.appendingPathComponent("a.gguf"))
        #expect(catalog.scan().isEmpty)
    }

    @Test func midScanFailureKeepsCachedEntries() throws {
        let temp = try makeTemp()
        defer {
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temp.appendingPathComponent("lm/sub").path)
            try? fm.removeItem(at: temp)
        }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("top.gguf"))
        try writeGGUF(lm.appendingPathComponent("sub/deep.gguf"))
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        let first = catalog.scan()
        #expect(first.count == 2)
        // An unreadable subdirectory makes the enumeration fail partway, like a drive yanked mid-scan.
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lm.appendingPathComponent("sub").path)
        let second = catalog.scan()
        #expect(second.map(\.id) == first.map(\.id))
        let deep = try #require(second.first { $0.id == "lmStudio:sub/deep.gguf" })
        #expect(deep.isOffline)
        #expect(deep.info == first.first { $0.id == deep.id }?.info)
        #expect(second.first { $0.id == "lmStudio:top.gguf" }?.isOffline == false)
    }

    @Test func changedMtimeRereadsHeader() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let file = lm.appendingPathComponent("a.gguf")
        try writeGGUF(file, name: "Before")
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        #expect(catalog.scan()[0].displayName == "Before")
        // Same size ("Before" and "Afters" are both 6 bytes), different modification date.
        let size = try fm.attributesOfItem(atPath: file.path)[.size] as? Int
        try writeGGUF(file, name: "Afters")
        #expect(try fm.attributesOfItem(atPath: file.path)[.size] as? Int == size)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: file.path)
        #expect(catalog.scan()[0].displayName == "Afters")
    }

    @Test func cacheWithoutMtimeIsRereadOnce() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("a.gguf"), name: "Fresh1")
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        var entries = catalog.scan()
        entries[0].info?.name = "Stale"
        entries[0].modifiedAt = nil
        try JSONEncoder().encode(entries).write(to: temp.appendingPathComponent("cache/catalog.json"))
        #expect(catalog.scan()[0].displayName == "Fresh1")
    }

    @Test func catalogRereadsOlderEntries() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let file = lm.appendingPathComponent("a.gguf")
        try fm.createDirectory(at: lm, withIntermediateDirectories: true)
        try GGUFFixture.write(to: file, kv: GGUFFixture.qwenKV() + [("general.sampling.temp", .f32(0.6))])
        let catalog = catalog(roots(lmStudio: lm), in: temp)
        // An entry cached by the previous scan: version 2, no sampling.
        var entries = catalog.scan()
        entries[0].info?.sampling = nil
        entries[0].info?.lazyScanVersion = 2
        try JSONEncoder().encode(entries).write(to: temp.appendingPathComponent("cache/catalog.json"))
        #expect(catalog.scan()[0].info?.sampling?.temperature == 0.6)
        #expect(catalog.scan()[0].info?.lazyScanVersion == 3)
    }

    @Test func followsSymlinkedRoots() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let real = temp.appendingPathComponent("real")
        try writeGGUF(real.appendingPathComponent("pub/repo/a.gguf"))
        let link = temp.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(catalog(roots(lmStudio: link), in: temp).scan().map(\.id) == ["lmStudio:pub/repo/a.gguf"])
    }

    @Test func unreadableGGUFIsListedWithoutInfo() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try fm.createDirectory(at: lm, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: lm.appendingPathComponent("broken.gguf"))
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.count == 1)
        #expect(entries[0].info == nil)
        #expect(entries[0].displayName == "broken")
    }

    @Test func standardRootsUseHome() {
        let home = URL(fileURLWithPath: "/h", isDirectory: true)
        let standard = ModelRoots.standard(home: home)
        #expect(standard.lmStudio?.path == "/h/.lmstudio/models")
        #expect(standard.hermes?.path == "/h/.hermes/models")
        #expect(standard.ollama?.path == "/h/.ollama/models")
        #expect(standard.extraFolders.isEmpty)
    }

    @Test func scansRealStores() throws {
        guard ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1" else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let entries = catalog(ModelRoots.standard(home: home), in: temp).scan()
        for entry in entries { print("LIVE", entry.id, entry.info?.architecture ?? "nil", entry.info?.blockCount ?? -1) }
        #expect(entries.contains { $0.info != nil })
    }

    private func writeShard(_ url: URL, size: Int64) throws {
        try writeGGUF(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
    }

    @Test func splitModelSumsEveryShardForFit() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let dir = lm.appendingPathComponent("pub/repo")
        try writeShard(dir.appendingPathComponent("big-00001-of-00003.gguf"), size: 1_000_000)
        try writeShard(dir.appendingPathComponent("big-00002-of-00003.gguf"), size: 2_000_000)
        try writeShard(dir.appendingPathComponent("big-00003-of-00003.gguf"), size: 3_000_000)
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.count == 1)
        #expect(entries[0].info?.fileSize == 6_000_000)
        #expect(entries[0].unavailableReason == nil)
        // A second scan (cache hit) keeps the summed size.
        #expect(catalog(roots(lmStudio: lm), in: temp).scan()[0].info?.fileSize == 6_000_000)
    }

    @Test func missingShardMarksTheModelUnavailable() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let dir = lm.appendingPathComponent("pub/repo")
        try writeShard(dir.appendingPathComponent("big-00001-of-00003.gguf"), size: 1_000_000)
        try writeShard(dir.appendingPathComponent("big-00003-of-00003.gguf"), size: 3_000_000)
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.count == 1)
        #expect(entries[0].unavailableReason == "Missing part 2 of 3")
    }

    @Test func splitModelWithANameThatChangesLengthWhenLowercasedDoesNotTrap() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let dir = lm.appendingPathComponent("pub/repo")
        try writeShard(dir.appendingPathComponent("\u{130}stanbul-00001-of-00002.gguf"), size: 1_000_000)
        try writeShard(dir.appendingPathComponent("\u{130}stanbul-00002-of-00002.gguf"), size: 2_000_000)
        let entries = catalog(roots(lmStudio: lm), in: temp).scan()
        #expect(entries.count == 1)
        #expect(entries[0].info?.fileSize == 3_000_000)
        #expect(entries[0].unavailableReason == nil)
    }
}
