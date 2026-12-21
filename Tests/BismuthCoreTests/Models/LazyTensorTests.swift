import Foundation
import Testing
@testable import BismuthCore

@Suite struct LazyTensorTests {
    private let fm = FileManager.default
    private let gib: UInt64 = 1 << 30

    private func kv(arch: String) -> [(String, GGUFFixture.Value)] {
        GGUFFixture.qwenKV().map { key, value in
            if key == "general.architecture" { return (key, .string(arch)) }
            return (key.replacingOccurrences(of: "qwen3moe", with: arch), value)
        }
    }

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("lazy-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A sparse file: a small tensor first, then `per_layer_token_embd.weight` (last in the file) of `bytes`.
    private func write(_ url: URL, arch: String, tableBytes: UInt64, tableName: String = "per_layer_token_embd.weight") throws {
        try GGUFFixture.write(to: url, kv: kv(arch: arch),
                              tensors: [("blk.0.attn_q.weight", 0), (tableName, 1024)], dataBytes: 1024 + tableBytes)
    }

    @Test func aBigMarkedTensorIsCountedAsLazy() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("q.gguf")
        try write(file, arch: "qwen4exp", tableBytes: 5 * gib)
        #expect(try GGUFReader.lazyTensorBytes(url: file) == Int64(5 * gib))
    }

    @Test func aMarkedTensorUnderFourGiBStaysResident() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("q.gguf")
        try write(file, arch: "qwen4exp", tableBytes: 3 * gib)
        #expect(try GGUFReader.lazyTensorBytes(url: file) == 0)
    }

    @Test func aNormalModelIsCountedAsBefore() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        // Same tensor name in an architecture llama.cpp does not mark (gemma3n keeps its table resident).
        let other = temp.appendingPathComponent("o.gguf")
        try write(other, arch: "gemma3n", tableBytes: 5 * gib)
        #expect(try GGUFReader.lazyTensorBytes(url: other) == 0)
        let plain = temp.appendingPathComponent("p.gguf")
        try GGUFFixture.write(to: plain, kv: GGUFFixture.qwenKV())
        #expect(try GGUFReader.lazyTensorBytes(url: plain) == 0)
    }

    @Test func theFitEstimateLeavesLazyBytesOut() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("lm/pub/repo")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try write(dir.appendingPathComponent("m.gguf"), arch: "qwen4exp", tableBytes: 5 * gib)
        let catalog = ModelCatalog(roots: ModelRoots(lmStudio: temp.appendingPathComponent("lm"), hermes: nil, ollama: nil, extraFolders: []),
                                   cacheFile: temp.appendingPathComponent("cache/catalog.json"))
        let info = try #require(catalog.scan().first?.info)
        #expect(info.lazyBytes == Int64(5 * gib))
        let estimate = FitEstimator.estimate(info, contextLength: 8192, kvCache: .f16)
        #expect(estimate.weightsBytes == UInt64(info.fileSize) - 5 * gib)
        // A rescan from the saved cache keeps it.
        #expect(catalog.scan().first?.info?.lazyBytes == Int64(5 * gib))
    }
}

@Suite struct LazyTensorSplitTests {
    private let fm = FileManager.default
    private let gib: UInt64 = 1 << 30

    /// Shard 1: metadata and no tensors. Shard 2: a small tensor and the marked table (5 GiB, sparse). Shard 3: one tensor.
    private func writeSplit(in dir: URL) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var kv = GGUFFixture.qwenKV().map { key, value -> (String, GGUFFixture.Value) in
            if key == "general.architecture" { return (key, .string("qwen4exp")) }
            return (key.replacingOccurrences(of: "qwen3moe", with: "qwen4exp"), value)
        }
        try GGUFFixture.write(to: dir.appendingPathComponent("m-00001-of-00003.gguf"), kv: kv)
        kv = [("split.no", .u32(1))]
        try GGUFFixture.write(to: dir.appendingPathComponent("m-00002-of-00003.gguf"), kv: kv,
                              tensors: [("blk.1.x.weight", 0), ("per_layer_token_embd.weight", 1024)], dataBytes: 1024 + 5 * gib)
        try GGUFFixture.write(to: dir.appendingPathComponent("m-00003-of-00003.gguf"), kv: kv,
                              tensors: [("blk.2.x.weight", 0)], dataBytes: 4096)
    }

    @Test func aSplitModelCountsTheMarkedTensorInALaterShard() throws {
        let temp = fm.temporaryDirectory.appendingPathComponent("lazysplit-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("lm/pub/repo")
        try writeSplit(in: dir)
        let catalog = ModelCatalog(roots: ModelRoots(lmStudio: temp.appendingPathComponent("lm"), hermes: nil, ollama: nil, extraFolders: []),
                                   cacheFile: temp.appendingPathComponent("cache/catalog.json"))
        let info = try #require(catalog.scan().first?.info)
        #expect(info.lazyBytes == Int64(5 * gib))
        #expect(FitEstimator.estimate(info, contextLength: 8192, kvCache: .f16).weightsBytes == UInt64(info.fileSize) - 5 * gib)
    }

    @Test func anOldCacheEntryWithZeroLazyBytesIsReRead() throws {
        let temp = fm.temporaryDirectory.appendingPathComponent("lazysplit-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("lm/pub/repo")
        try writeSplit(in: dir)
        let cacheFile = temp.appendingPathComponent("cache/catalog.json")
        let roots = ModelRoots(lmStudio: temp.appendingPathComponent("lm"), hermes: nil, ollama: nil, extraFolders: [])
        _ = ModelCatalog(roots: roots, cacheFile: cacheFile).scan()
        // Age the cache the way the first fix left it: lazyBytes 0, no scan version.
        var text = try String(contentsOf: cacheFile, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"lazyBytes\":5368709120", with: "\"lazyBytes\":0")
        text = text.replacingOccurrences(of: "\"lazyScanVersion\":3", with: "\"lazyScanVersion\":1")
        try text.write(to: cacheFile, atomically: true, encoding: .utf8)
        #expect(text.contains("\"lazyBytes\":0"))
        #expect(ModelCatalog(roots: roots, cacheFile: cacheFile).scan().first?.info?.lazyBytes == Int64(5 * gib))
    }
}

@Suite struct LazyTensorGuardTests {
    private let fm = FileManager.default

    @Test func anUnmarkedArchitectureNeverOpensTheFile() throws {
        // A file that would throw if parsed: a passed architecture that marks nothing returns 0 before any read.
        let missing = fm.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).gguf")
        #expect(try GGUFReader.lazyTensorBytes(url: missing, architecture: "qwen3moe") == 0)
        let junk = fm.temporaryDirectory.appendingPathComponent("junk-\(UUID().uuidString).gguf")
        try Data("not a gguf".utf8).write(to: junk)
        defer { try? fm.removeItem(at: junk) }
        #expect(try GGUFReader.lazyTensorBytes(url: junk, architecture: "qwen3moe") == 0)
        #expect(throws: (any Error).self) { try GGUFReader.lazyTensorBytes(url: junk, architecture: "qwen4exp") }
    }

    @Test func aHostileTensorCountReturnsZeroQuickly() throws {
        let file = fm.temporaryDirectory.appendingPathComponent("hostile-\(UUID().uuidString).gguf")
        defer { try? fm.removeItem(at: file) }
        let kv = GGUFFixture.qwenKV().map { key, value -> (String, GGUFFixture.Value) in
            key == "general.architecture" ? (key, .string("qwen4exp")) : (key.replacingOccurrences(of: "qwen3moe", with: "qwen4exp"), value)
        }
        try GGUFFixture.write(to: file, kv: kv)
        // Patch the tensor count (bytes 8..<16) to something no file this size can hold.
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 8)
        try handle.write(contentsOf: Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]))
        try handle.close()
        let start = ContinuousClock.now
        #expect(try GGUFReader.lazyTensorBytes(url: file) == 0)
        #expect(start.duration(to: .now) < .seconds(1))
    }
}
