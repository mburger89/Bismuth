@testable import BismuthCore
import Foundation
import Testing

/// `prefillOnly` on the wire: absent means off, and a read takes no reply of the script.
@Suite struct PrefillOnlyWireTests {
    @Test func absentOnTheWireMeansOff() throws {
        let plain = EngineClientTests.params("r1")
        let data = try JSONEncoder().encode(plain)
        #expect(!String(decoding: data, as: UTF8.self).contains("prefillOnly"))
        #expect(try JSONDecoder().decode(GenerateParams.self, from: data).prefillOnly == nil)
    }

    @Test func trueRoundTrips() throws {
        var read = EngineClientTests.params("r1")
        read.prefillOnly = true
        let back = try JSONDecoder().decode(GenerateParams.self, from: JSONEncoder().encode(read))
        #expect(back.prefillOnly == true)
    }

    @Test func aReadStreamsNothingAndTakesNoScriptedReply() async throws {
        let script = #"{"replies":[["a"],["b"]]}"#
        try await EngineClientTests.withClient(script) { client in
            _ = try await client.start()
            _ = try await client.load(EngineClientTests.loadParams)
            var read = EngineClientTests.params("read")
            read.prefillOnly = true
            var result: GenerateResult?
            var text = ""
            for try await event in await client.generate(read) {
                switch event {
                case .text(let piece): text += piece
                case .finished(let r): result = r
                }
            }
            #expect(text.isEmpty)
            #expect(result?.generatedTokens == 0)
            #expect(try await FakeEngineScriptTests.text(client, "r1") == "a")   // the read did not use up reply 0
        }
    }
}
