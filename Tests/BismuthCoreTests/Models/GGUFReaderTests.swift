import Foundation
import Testing
@testable import BismuthCore

@Suite struct GGUFReaderTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gguf-\(UUID().uuidString).gguf")
    }

    @Test func readsQwenStyleHeader() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV())
        let info = try GGUFReader.read(url: url)
        #expect(info.architecture == "qwen3moe")
        #expect(info.name == "Qwen3 Test")
        #expect(info.fileType == 15)
        #expect(info.blockCount == 48)
        #expect(info.contextLength == 262_144)
        #expect(info.embeddingLength == 2048)
        #expect(info.headCount == 32)
        #expect(info.headCountKV == [4])
        #expect(info.keyLength == 128)
        #expect(info.valueLength == nil)
        #expect(info.expertCount == 128)
        #expect(info.expertUsedCount == 8)
        #expect(info.chatTemplate?.contains("<|im_start|>") == true)
    }

    @Test func ggufSamplingKeysRead() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV() + [
            ("general.sampling.temp", .f32(0.6)), ("general.sampling.top_p", .f32(0.95)),
            ("general.sampling.top_k", .i32(20)), ("general.sampling.min_p", .f32(0)),
        ])
        let sampling = try #require(try GGUFReader.read(url: url).sampling)
        #expect(sampling.temperature == 0.6)
        #expect(sampling.topP == 0.95)
        #expect(sampling.topK == 20)
        #expect(sampling.minP == 0)
        #expect(sampling.presencePenalty == nil)
    }

    @Test func ggufWithoutSamplingKeysIsNil() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV())
        #expect(try GGUFReader.read(url: url).sampling == nil)
    }

    @Test func nonsenseKeysDroppedOneByOne() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV() + [
            ("general.sampling.temp", .f32(.nan)), ("general.sampling.top_p", .f32(0.9)),
            ("general.sampling.top_k", .i32(-1)), ("general.sampling.min_p", .f32(0.05)),
        ])
        let sampling = try #require(try GGUFReader.read(url: url).sampling)
        #expect(sampling.temperature == nil)
        #expect(sampling.topK == 0)
        #expect(sampling.topP == 0.9)
        #expect(sampling.minP == 0.05)
    }

    @Test func topKAboveTheStepperIsDropped() {
        #expect(FileSampling.sanitised(temperature: nil, topP: nil, topK: 201, minP: nil, presence: nil) == nil)
        #expect(FileSampling.sanitised(temperature: nil, topP: nil, topK: 200, minP: nil, presence: nil)?.topK == 200)
    }

    @Test func perLayerHeadCountKV() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let perLayer: [UInt32] = [0, 0, 8, 0, 0, 8, 0, 0]
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV(headCountKV: .u32Array(perLayer)))
        #expect(try GGUFReader.read(url: url).headCountKV == perLayer.map(Int.init))
    }

    @Test func rejectsNonGGUF() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not a gguf file at all".utf8).write(to: url)
        #expect(throws: GGUFError.notGGUF) { try GGUFReader.read(url: url) }
    }

    @Test func rejectsUnsupportedVersion() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV(), version: 1)
        #expect(throws: GGUFError.unsupportedVersion(1)) { try GGUFReader.read(url: url) }
    }

    @Test func rejectsTruncatedFile() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV())
        let full = try Data(contentsOf: url)
        try full.prefix(full.count / 2).write(to: url)
        #expect(throws: GGUFError.truncated) { try GGUFReader.read(url: url) }
    }

    @Test func reportsMissingKey() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: [("general.architecture", .string("llama"))])
        #expect(throws: GGUFError.missingKey("llama.attention.head_count")) { try GGUFReader.read(url: url) }
    }

    @Test func fileSizeIsReported() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: GGUFFixture.qwenKV(), padding: 4096)
        let size = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
        #expect(try GGUFReader.read(url: url).fileSize == size)
    }

    /// The qwen header with one key's value replaced.
    private func kvReplacing(_ suffix: String, _ value: GGUFFixture.Value) -> [(String, GGUFFixture.Value)] {
        let key = "qwen3moe.\(suffix)"
        return GGUFFixture.qwenKV().filter { $0.0 != key } + [(key, value)]
    }

    @Test(arguments: ["block_count", "context_length", "embedding_length", "attention.head_count",
                      "attention.head_count_kv", "attention.key_length", "attention.value_length"])
    func outOfRangeCountsAreAnError(suffix: String) throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let huge = GGUFFixture.Value.raw(10, GGUFFixture.le(UInt64.max))
        let negative = GGUFFixture.Value.i32(-1)
        for value in [huge, negative] {
            try GGUFFixture.write(to: url, kv: kvReplacing(suffix, value))
            #expect(throws: GGUFError.outOfRange("qwen3moe.\(suffix)")) { try GGUFReader.read(url: url) }
        }
    }

    @Test func theEdgesOfTheRangesAreRead() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        // No attention at all (recurrent models).
        try GGUFFixture.write(to: url, kv: kvReplacing("attention.head_count", .u32(0)))
        #expect(try GGUFReader.read(url: url).headCount == 0)
        try GGUFFixture.write(to: url, kv: kvReplacing("context_length", .u32(0)))
        #expect(try GGUFReader.read(url: url).contextLength == 0)
        try GGUFFixture.write(to: url, kv: kvReplacing("block_count", .u32(100_000)))
        #expect(try GGUFReader.read(url: url).blockCount == 100_000)
        try GGUFFixture.write(to: url, kv: kvReplacing("block_count", .u32(0)))
        #expect(throws: GGUFError.outOfRange("qwen3moe.block_count")) { try GGUFReader.read(url: url) }
    }

    private func kvWith(_ extra: (String, GGUFFixture.Value)) -> [(String, GGUFFixture.Value)] {
        var kv = GGUFFixture.qwenKV()
        kv.insert(extra, at: 1)
        return kv
    }

    @Test func nestedArraysAreSkipped() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: kvWith(("some.nested", .nestedU32Arrays([[1, 2], [], [3, 4, 5]]))))
        let info = try GGUFReader.read(url: url)
        #expect(info.blockCount == 48 && info.chatTemplate != nil)
    }

    @Test func hostileStringLengthIsAnError() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: kvWith(("x.s", .raw(8, GGUFFixture.le(UInt64(1) << 60)))))
        #expect(throws: GGUFError.self) { try GGUFReader.read(url: url) }
    }

    @Test func hostileArrayCountIsAnError() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        for elementType: UInt32 in [4, 8, 9] {
            var payload = GGUFFixture.le(elementType)
            payload.append(GGUFFixture.le(UInt64(1) << 60))
            try GGUFFixture.write(to: url, kv: kvWith(("x.a", .raw(9, payload))))
            #expect(throws: GGUFError.self) { try GGUFReader.read(url: url) }
        }
    }

    @Test func hostileKeyLengthIsAnError() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data("GGUF".utf8)
        data.append(GGUFFixture.le(UInt32(3)))
        data.append(GGUFFixture.le(UInt64(0)))
        data.append(GGUFFixture.le(UInt64(1)))
        data.append(GGUFFixture.le(UInt64(2 << 20)))
        data.append(Data(count: 2 << 20))
        try data.write(to: url)
        #expect(throws: GGUFError.self) { try GGUFReader.read(url: url) }
    }
}
