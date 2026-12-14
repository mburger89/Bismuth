@testable import BismuthCore
import Foundation
import Testing

extension ProcessSuites {
    /// Drives the `BismuthFakeMCP` binary by hand over stdio. Build it first: `swift build --product BismuthFakeMCP`.
    @Suite struct FakeMCPSmokeTests {
        static func fakeMCPURL(filePath: String = #filePath) throws -> URL {
            // Tests/BismuthCoreTests/MCP/FakeMCPSmokeTests.swift -> package root.
            let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let url = root.appendingPathComponent(".build/debug/BismuthFakeMCP")
            guard FileManager.default.isExecutableFile(atPath: url.path) else { throw FakeMCPMissing() }
            return url
        }

        struct FakeMCPMissing: Error, CustomStringConvertible {
            var description: String { "BismuthFakeMCP not built: run `swift build --product BismuthFakeMCP`" }
        }

        /// Runs the fake with `args`, writes `lines`, closes stdin, and returns every JSON line it printed.
        static func run(_ args: [String], lines: [String]) throws -> (out: [JSONValue], status: Int32) {
            let process = Process()
            process.executableURL = try fakeMCPURL()
            process.arguments = args
            let stdin = Pipe(), stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            try process.run()
            for line in lines { stdin.fileHandleForWriting.write(Data((line + "\n").utf8)) }
            try stdin.fileHandleForWriting.close()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let parsed = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { JSONValue.parse(Data($0.utf8)) }
            return (parsed, process.terminationStatus)
        }

        static let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#

        @Test func fakeAnswersInitializeAndList() throws {
            let (out, status) = try Self.run(["--tools", "5"], lines: [
                Self.initialize,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            ])
            #expect(status == 0)
            #expect(out.count == 2)
            #expect(out[0]["result"]?["protocolVersion"]?.stringValue == "2025-11-25")
            #expect(out[0]["result"]?["serverInfo"]?["name"]?.stringValue == "fake")
            let tools = out[1]["result"]?["tools"]?.arrayValue ?? []
            #expect(tools.count == 5)
            #expect(tools.prefix(3).compactMap { $0["name"]?.stringValue } == ["echo", "add", "picture"])
        }

        @Test func callsPagingAndFlags() throws {
            let (out, _) = try Self.run(["--tools", "9", "--page-size", "4", "--protocol", "2025-03-26", "--error", "add"], lines: [
                Self.initialize,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"cursor":"4"}}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#,
                #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"add","arguments":{"a":1,"b":2}}}"#,
                #"{"jsonrpc":"2.0","id":6,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","id":7,"method":"nope"}"#,
            ])
            #expect(out.count == 7)
            #expect(out[0]["result"]?["protocolVersion"]?.stringValue == "2025-03-26")
            #expect(out[1]["result"]?["tools"]?.arrayValue?.count == 4)
            #expect(out[1]["result"]?["nextCursor"]?.stringValue == "4")
            let names = (out[2]["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            #expect(names == ["search_issues", "list_pull_requests", "get_file_contents", "tool_7"])
            #expect(out[3]["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "hi")
            #expect(out[4]["result"]?["isError"]?.boolValue == true)
            #expect(out[5]["result"] == .object([:]))
            #expect(out[6]["error"]?["code"]?.intValue == -32601)
        }

        @Test func recordsEveryMessage() throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("fakemcp-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: file) }
            _ = try Self.run(["--record", file.path], lines: [
                Self.initialize,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#,
            ])
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").compactMap { JSONValue.parse(Data($0.utf8)) }
            #expect(lines.compactMap { $0["method"]?.stringValue } == ["initialize", "notifications/initialized", "notifications/cancelled"])
            #expect(lines[2]["params"]?["requestId"]?.intValue == 9)
        }
    }
}
