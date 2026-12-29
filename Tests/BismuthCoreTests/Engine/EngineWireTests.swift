import Foundation
import Testing
@testable import BismuthCore

@Suite struct EngineWireTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func messagesWithoutTheMTPFieldsDecode() throws {
        let params = try decode(LoadParams.self, #"{"path":"/m.gguf","contextLength":8192,"kvCache":"f16","gpuLayers":-1}"#)
        #expect(params.mtp == nil)
        let loaded = try decode(LoadResult.self, #"{"loadMilliseconds":1,"contextLength":8192,"chatTemplateFallback":false}"#)
        #expect(loaded.mtpActive == nil)
        let generated = try decode(GenerateResult.self, #"""
            {"stopReason":"endOfText","promptTokens":1,"generatedTokens":2,"timeToFirstTokenMs":3,"tokensPerSecond":4,
             "promptTokensPerSecond":5}
            """#)
        #expect(generated.draftedTokens == nil && generated.acceptedTokens == nil)
    }

    @Test(arguments: [nil, "/models/mtp-q.gguf"]) func loadParamsCarryMTP(path: String?) throws {
        let params = LoadParams(path: "/m.gguf", contextLength: 8192, kvCache: .f16, gpuLayers: -1,
                                mtp: MTPParams(path: path))
        #expect(try roundTrip(params).mtp == MTPParams(path: path))
    }

    @Test func resultsCarryMTP() throws {
        let loaded = LoadResult(loadMilliseconds: 1, contextLength: 8192, chatTemplateFallback: false, mtpActive: true)
        #expect(try roundTrip(loaded).mtpActive == true)
        let generated = GenerateResult(stopReason: .endOfText, promptTokens: 1, generatedTokens: 2, timeToFirstTokenMs: 3,
                                       tokensPerSecond: 4, promptTokensPerSecond: 5, draftedTokens: 12, acceptedTokens: 9)
        let back = try roundTrip(generated)
        #expect(back.draftedTokens == 12 && back.acceptedTokens == 9)
    }
}
