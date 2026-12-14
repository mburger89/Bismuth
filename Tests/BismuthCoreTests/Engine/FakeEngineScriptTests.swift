@testable import BismuthCore
import Foundation
import Testing

/// The fake engine's multi-step replies and params recording. Build it first: `swift build --product BismuthFakeEngine`.
@Suite struct FakeEngineScriptTests {
    static func text(_ client: EngineClient, _ id: String) async throws -> String {
        var out = ""
        for try await event in await client.generate(EngineClientTests.params(id)) {
            if case .text(let piece) = event { out += piece }
        }
        return out
    }

    @Test func fakeEngineServesRepliesInOrder() async throws {
        let script = #"{"replies":[["a"],["b"]]}"#
        try await EngineClientTests.withClient(script) { client in
            _ = try await client.start()
            _ = try await client.load(EngineClientTests.loadParams)
            #expect(try await Self.text(client, "r1") == "a")
            #expect(try await Self.text(client, "r2") == "b")
            #expect(try await Self.text(client, "r3") == "b")
        }
    }

    @Test func fakeEngineRecordsParams() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fake-params-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = "{\"recordParamsTo\":\"\(file.path)\"}"
        try await EngineClientTests.withClient(script) { client in
            _ = try await client.start()
            _ = try await client.load(EngineClientTests.loadParams)
            let tool = ToolSpec(name: "read_file", description: "Read.", parameters: .object([:]), isReadOnly: true, group: .files)
            var params = EngineClientTests.params("r1")
            params.tools = [tool]
            params.toolGrammar = true
            for try await _ in await client.generate(params) {}
        }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1)
        let recorded = try JSONDecoder().decode(GenerateParams.self, from: Data(lines[0].utf8))
        #expect(recorded.tools?[0].name == "read_file")
        #expect(recorded.toolGrammar == true)
    }
}
