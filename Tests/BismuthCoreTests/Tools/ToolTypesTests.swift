@testable import BismuthCore
import Foundation
import Testing

@Suite struct ToolTypesTests {
    @Test func budgetClamps() {
        #expect(toolResultBudgetTokens(contextLength: 4096) == 1000)
        #expect(toolResultBudgetTokens(contextLength: 32768) == 5461)
        #expect(toolResultBudgetTokens(contextLength: 131_072) == 6000)
    }

    @Test func wireMessageOmitsNilToolFields() throws {
        let data = try JSONEncoder().encode(WireMessage(role: "user", content: "hi"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["role", "content"])
    }

    @Test func wireToolCallRoundTrips() throws {
        let call = WireToolCall(id: "c1", name: "read_file", arguments: ["path": .string("/tmp/a")])
        let assistant = WireMessage(role: "assistant", content: "", toolCalls: [call])
        let tool = WireMessage(role: "tool", content: "data", toolCallID: "c1", name: "read_file")
        for message in [assistant, tool] {
            let decoded = try JSONDecoder().decode(WireMessage.self, from: JSONEncoder().encode(message))
            #expect(decoded == message)
        }
    }

    @Test func loadResultWithoutToolFormatDecodesGeneric() throws {
        let json = #"{"loadMilliseconds":1,"contextLength":8,"chatTemplateFallback":false}"#
        let result = try JSONDecoder().decode(LoadResult.self, from: Data(json.utf8))
        #expect(result.toolFormat == .generic)
    }


    @Test func scopesDecodeDefaultsSandboxOn() throws {
        let old = #"{"readable":["/a"],"writable":[],"network":true,"shell":true}"#
        #expect(try JSONDecoder().decode(Scopes.self, from: Data(old.utf8)).sandbox == true)
        let off = #"{"sandbox":false}"#
        #expect(try JSONDecoder().decode(Scopes.self, from: Data(off.utf8)).sandbox == false)
        var scopes = Scopes(readable: [], writable: [], network: true, shell: true)
        scopes.sandbox = false
        #expect(try JSONDecoder().decode(Scopes.self, from: JSONEncoder().encode(scopes)).sandbox == false)
    }
    @Test func searchEngineRoundTripsAndDefaults() throws {
        #expect(SearchEngine.default == .duckDuckGo)
        for engine in SearchEngine.allCases {
            #expect(SearchEngine(rawValue: engine.rawValue) == engine)
            let decoded = try JSONDecoder().decode(SearchEngine.self, from: JSONEncoder().encode(engine))
            #expect(decoded == engine)
        }
        #expect(SearchEngine.allCases.map(\.rawValue) == ["duckDuckGo", "brave", "bing", "google"])
    }
}
