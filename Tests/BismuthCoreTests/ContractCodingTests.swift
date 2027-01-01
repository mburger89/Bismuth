import Foundation
import Testing
@testable import BismuthCore

@Suite struct ContractCodingTests {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func loadParamsRoundTripsWithQuantisedKVCache() throws {
        let params = LoadParams(path: "/models/a.gguf", contextLength: 8192, kvCache: .q8_0, gpuLayers: -1)
        #expect(try roundTrip(params) == params)
    }

    @Test func generateResultRoundTripsWithContextFull() throws {
        let result = GenerateResult(stopReason: .contextFull, promptTokens: 12, generatedTokens: 34,
                                    timeToFirstTokenMs: 56.5, tokensPerSecond: 78.25, promptTokensPerSecond: 910.5)
        #expect(try roundTrip(result) == result)
    }

    @Test func ggufInfoRoundTrips() throws {
        let info = GGUFInfo(architecture: "llama", name: "Test", fileType: 15, blockCount: 32, contextLength: 4096,
                            embeddingLength: 4096, headCount: 32, headCountKV: [8, 8], keyLength: 128,
                            chatTemplate: "{{ x }}", fileSize: 1_234_567)
        #expect(try roundTrip(info) == info)
    }

    @Test func wireMessageRoundTripsWithAndWithoutPlainTextFrom() throws {
        let marked = WireMessage(role: "system", content: "a b", plainTextFrom: 2)
        #expect(try roundTrip(marked) == marked)
        let plain = WireMessage(role: "system", content: "a b")
        #expect(try roundTrip(plain).plainTextFrom == nil)
        let old = try JSONDecoder().decode(WireMessage.self, from: Data(#"{"role":"user","content":"x"}"#.utf8))
        #expect(old == WireMessage(role: "user", content: "x"))
    }

    @Test func kvCacheBytesPerElement() {
        #expect(KVCacheType.f16.bytesPerElement == 2)
        #expect(KVCacheType.q8_0.bytesPerElement == 34.0 / 32.0)
        #expect(KVCacheType.q4_0.bytesPerElement == 18.0 / 32.0)
    }
}
