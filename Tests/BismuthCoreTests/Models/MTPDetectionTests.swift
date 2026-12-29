import Foundation
import Testing
@testable import BismuthCore

@Suite struct MTPDetectionTests {
    private let fm = FileManager.default
    private let tensor = "blk.9.nextn.eh_proj.weight"

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("mtp-test-\(UUID().uuidString)")
        try fm.createDirectory(at: url.appendingPathComponent("lm/pub/repo"), withIntermediateDirectories: true)
        return ModelCatalog.realURL(url)
    }

    private func repo(_ temp: URL) -> URL { temp.appendingPathComponent("lm/pub/repo") }

    private func catalog(_ temp: URL) -> ModelCatalog {
        ModelCatalog(roots: ModelRoots(lmStudio: temp.appendingPathComponent("lm")),
                     cacheFile: temp.appendingPathComponent("cache/catalog.json"))
    }

    private func writeGGUF(_ url: URL, arch: String, predictLayers: UInt32? = nil, tensors: [String] = [],
                           padding: Int = 0) throws {
        var kv = GGUFFixture.qwenKV().map { key, value -> (String, GGUFFixture.Value) in
            if key == "general.architecture" { return (key, .string(arch)) }
            return (key.replacingOccurrences(of: "qwen3moe", with: arch), value)
        }
        if let predictLayers { kv.append(("\(arch).nextn_predict_layers", .u32(predictLayers))) }
        try GGUFFixture.write(to: url, kv: kv, padding: padding,
                              tensors: tensors.enumerated().map { ($0.element, UInt64($0.offset * 32)) })
    }

    private func size(_ url: URL) throws -> UInt64 {
        try #require(try fm.attributesOfItem(atPath: url.path)[.size] as? UInt64)
    }

    @Test(arguments: ["qwen35", "qwen35moe"]) func builtInNeedsTheTensorNotJustTheKey(arch: String) throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("with.gguf"), arch: arch, predictLayers: 1,
                      tensors: ["blk.0.attn_q.weight", tensor])
        try writeGGUF(repo(temp).appendingPathComponent("keyonly.gguf"), arch: arch, predictLayers: 1,
                      tensors: ["blk.0.attn_q.weight"])
        try writeGGUF(repo(temp).appendingPathComponent("zero.gguf"), arch: arch, predictLayers: 0, tensors: [tensor])
        let entries = Dictionary(uniqueKeysWithValues: catalog(temp).scan().map { ($0.fileURL.lastPathComponent, $0) })
        #expect(entries["with.gguf"]?.mtp == .builtIn)
        #expect(entries["with.gguf"]?.info?.hasMTP == true)
        #expect(entries["keyonly.gguf"]?.mtp == nil)
        #expect(entries["keyonly.gguf"]?.info?.hasMTP == false)
        #expect(entries["zero.gguf"]?.mtp == nil)
        // A second scan, from the saved cache, keeps it.
        #expect(catalog(temp).scan().compactMap(\.mtp) == [.builtIn])
    }

    @Test func otherArchitecturesAreIgnored() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("g.gguf"), arch: "gemma4", predictLayers: 1, tensors: [tensor])
        // qwen4exp takes its MTP layer from a file beside it, never from its own tensors.
        try writeGGUF(repo(temp).appendingPathComponent("q.gguf"), arch: "qwen4exp", predictLayers: 1, tensors: [tensor])
        let entries = catalog(temp).scan()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.mtp == nil && $0.info?.hasMTP == nil })
    }

    @Test func builtInIsFoundInALaterShard() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("m-00001-of-00002.gguf"), arch: "qwen35moe", predictLayers: 1,
                      tensors: ["blk.0.attn_q.weight"])
        try GGUFFixture.write(to: repo(temp).appendingPathComponent("m-00002-of-00002.gguf"),
                              kv: [("split.no", .u32(1))], tensors: [(tensor, 0)])
        #expect(catalog(temp).scan().map(\.mtp) == [.builtIn])
    }

    @Test func pairsTheSmallestMatchingFileBeside() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        for part in 1...3 {
            try writeGGUF(repo(temp).appendingPathComponent("Qwen4-35B-A3B-Q4_K_M-0000\(part)-of-00003.gguf"), arch: "qwen4exp")
        }
        let small = repo(temp).appendingPathComponent("mtp-Qwen4-35B-A3B-Q4_0.gguf")
        try writeGGUF(small, arch: "qwen4exp", tensors: [tensor], padding: 100)
        try writeGGUF(repo(temp).appendingPathComponent("mtp-Qwen4-35B-A3B-Q8_0.gguf"), arch: "qwen4exp",
                      tensors: [tensor], padding: 5000)
        let entries = catalog(temp).scan()
        #expect(entries.count == 1)  // the MTP files stay hidden
        #expect(entries.first?.mtp == .file(small, bytes: try size(small)))
        #expect(catalog(temp).scan().first?.mtp == .file(small, bytes: try size(small)))
    }

    @Test func aFileBesideNeedsTheArchitectureAndTheTensor() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("Qwen4-35B-Q4_K_M.gguf"), arch: "qwen4exp")
        try writeGGUF(repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q2_K.gguf"), arch: "qwen35", tensors: [tensor])
        try writeGGUF(repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q3_K.gguf"), arch: "qwen4exp",
                      tensors: ["blk.0.attn_q.weight"], padding: 100)
        #expect(catalog(temp).scan().first?.mtp == nil)
        let good = repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q8_0.gguf")
        try writeGGUF(good, arch: "qwen4exp", tensors: [tensor], padding: 5000)
        #expect(catalog(temp).scan().first?.mtp == .file(good, bytes: try size(good)))
    }

    @Test func ignoresAnMTPFileOfAnotherModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("Qwen4-35B-A3B-Q4_K_M.gguf"), arch: "qwen4exp")
        try writeGGUF(repo(temp).appendingPathComponent("mtp-Qwen4-80B-Q4_0.gguf"), arch: "qwen4exp", tensors: [tensor])
        let entries = catalog(temp).scan()
        #expect(entries.count == 1)
        #expect(entries.first?.mtp == nil)
    }

    private func chmod(_ url: URL, _ mode: Int) throws {
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// A model on a slow drive may fail to read once; that must not be remembered as "no MTP".
    @Test func aReadErrorIsTriedAgainAtTheNextScan() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("m-00001-of-00002.gguf"), arch: "qwen35moe", predictLayers: 1,
                      tensors: ["blk.0.attn_q.weight"])
        let second = repo(temp).appendingPathComponent("m-00002-of-00002.gguf")
        try GGUFFixture.write(to: second, kv: [("split.no", .u32(1))], tensors: [(tensor, 0)])
        try chmod(second, 0o000)
        defer { try? chmod(second, 0o644) }
        let first = try #require(catalog(temp).scan().first)
        #expect(first.mtp == nil)
        #expect(first.info?.hasMTP == nil)
        // Readable again, with size and date unchanged.
        try chmod(second, 0o644)
        #expect(catalog(temp).scan().map(\.mtp) == [.builtIn])
    }

    @Test func aSplitFileBesideCountsEveryShard() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("Qwen4-35B-Q4_K_M.gguf"), arch: "qwen4exp")
        let first = repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q8_0-00001-of-00002.gguf")
        let second = repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q8_0-00002-of-00002.gguf")
        try writeGGUF(first, arch: "qwen4exp", padding: 100)
        // A part is missing.
        #expect(catalog(temp).scan().first?.mtp == nil)
        // The tensor may be in any part.
        try GGUFFixture.write(to: second, kv: [("split.no", .u32(1))], padding: 5000, tensors: [(tensor, 0)])
        #expect(catalog(temp).scan().first?.mtp == .file(first, bytes: try size(first) + size(second)))
    }

    // MARK: - What the bench decides for one file

    private func decide(_ model: URL, gpu: UInt64 = 32 << 30) -> BenchMTP.Decision {
        BenchMTP.decide(modelPath: model.path, contextLength: 8192, kvCache: .f16,
                        budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: gpu))
    }

    @Test func theBenchAsksForMTPAsTheAppWould() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let builtIn = repo(temp).appendingPathComponent("b.gguf")
        try writeGGUF(builtIn, arch: "qwen35", predictLayers: 1, tensors: [tensor])
        #expect(decide(builtIn) == BenchMTP.Decision(params: MTPParams(), reason: nil))
        let model = repo(temp).appendingPathComponent("Qwen4-35B-Q4_K_M.gguf")
        try writeGGUF(model, arch: "qwen4exp")
        let beside = repo(temp).appendingPathComponent("mtp-Qwen4-35B-Q4_0.gguf")
        try writeGGUF(beside, arch: "qwen4exp", tensors: [tensor])
        #expect(decide(model) == BenchMTP.Decision(params: MTPParams(path: beside.path), reason: nil))
    }

    @Test func theBenchSizesALinkedProjectorByItsTarget() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let model = repo(temp).appendingPathComponent("b.gguf")
        try writeGGUF(model, arch: "qwen35", predictLayers: 1, tensors: [tensor])
        let target = temp.appendingPathComponent("projector.bin")
        fm.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        try handle.truncate(atOffset: 4 << 30)  // sparse
        try handle.close()
        try fm.createSymbolicLink(at: repo(temp).appendingPathComponent("mmproj-b.gguf"), withDestinationURL: target)
        // Room for the model and MTP with the link's own few bytes, not with the 4 GiB behind it.
        #expect(decide(model, gpu: 3 << 30).params == nil)
        #expect(decide(model).params == MTPParams())
    }

    @Test func theBenchSaysWhyItDoesNotAskForMTP() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let plain = repo(temp).appendingPathComponent("p.gguf")
        try writeGGUF(plain, arch: "qwen35")
        #expect(decide(plain) == BenchMTP.Decision(params: nil, reason: "no layer built in and no matching mtp-*.gguf beside the model"))
        let builtIn = repo(temp).appendingPathComponent("b.gguf")
        try writeGGUF(builtIn, arch: "qwen35", predictLayers: 1, tensors: [tensor])
        #expect(decide(builtIn, gpu: 1 << 20) == BenchMTP.Decision(
            params: nil, reason: "it does not fit in memory beside the model at context 8192, so the app leaves it off"))
        #expect(decide(temp.appendingPathComponent("none.gguf")) == BenchMTP.Decision(params: nil, reason: "the model file cannot be read"))
    }

    @Test func readsAnEntryCachedBeforeMTP() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        try writeGGUF(repo(temp).appendingPathComponent("a.gguf"), arch: "qwen35", predictLayers: 1, tensors: [tensor])
        let cacheFile = temp.appendingPathComponent("cache/catalog.json")
        _ = catalog(temp).scan()
        // What the previous version wrote: no `mtp`, no `hasMTP`, scan version 3.
        var objects = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: cacheFile)) as? [[String: Any]])
        objects[0]["mtp"] = nil
        var info = try #require(objects[0]["info"] as? [String: Any])
        info["hasMTP"] = nil
        info["lazyScanVersion"] = 3
        objects[0]["info"] = info
        let old = try JSONSerialization.data(withJSONObject: objects)
        let decoded = try JSONDecoder().decode([ModelEntry].self, from: old)
        #expect(decoded.first?.mtp == nil)
        #expect(decoded.first?.info?.hasMTP == nil)
        try old.write(to: cacheFile)
        #expect(catalog(temp).scan().first?.mtp == .builtIn)
    }

    @Test func hasTensorMatchesTheEndOfATensorName() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("a.gguf")
        try writeGGUF(file, arch: "qwen35", tensors: ["blk.0.attn_q.weight", tensor])
        #expect(try GGUFReader.hasTensor(suffix: "nextn.eh_proj.weight", url: file))
        #expect(try !GGUFReader.hasTensor(suffix: "nextn.other.weight", url: file))
    }

    @Test func baseNames() {
        #expect(ModelCatalog.mtpBaseName("mtp-Qwen4-35B-A3B-Q4_0.gguf") == "qwen4-35b-a3b")
        #expect(ModelCatalog.mtpBaseName("Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf") == "qwen4-35b-a3b")
        for quant in ["UD-Q4_K_M", "IQ4_XS", "Q8_0", "BF16"] {
            #expect(ModelCatalog.mtpBaseName("MTP-Qwen4-35B-A3B-\(quant).GGUF") == "qwen4-35b-a3b")
        }
    }
}
