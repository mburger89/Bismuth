@testable import BismuthCore
import Foundation
import Testing

extension ProcessSuites {
    /// Drives `MCPClient` over `MCPHTTPChannel` against `BismuthFakeMCP --http 0`. Build it first.
    @Suite struct MCPHTTPTests {
        /// A running fake HTTP server. `stop()` closes its stdin (it exits on that) and terminates it.
        final class FakeHTTP: @unchecked Sendable {
            let process = Process()
            let stdin = Pipe()
            let url: URL

            init(_ args: [String]) throws {
                process.executableURL = try FakeMCPSmokeTests.fakeMCPURL()
                process.arguments = ["--http", "0"] + args
                let stdout = Pipe()
                process.standardInput = stdin
                process.standardOutput = stdout
                try process.run()
                var line = Data()
                while !line.contains(0x0A) {
                    let chunk = stdout.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    line.append(chunk)
                }
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.hasPrefix("listening on "), let port = Int(text.dropFirst("listening on ".count)) else {
                    process.terminate()
                    throw FakeMCPSmokeTests.FakeMCPMissing()
                }
                url = URL(string: "http://127.0.0.1:\(port)/mcp") ?? URL(fileURLWithPath: "/")
            }

            /// Polls rather than calling `waitUntilExit`, which waits on a run loop and hung when the async test had moved
            /// to another thread since the launch.
            func stop() async {
                try? stdin.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
                for _ in 0..<300 where process.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        static func withClient(_ args: [String] = [], headers: [String: String] = [:], connect: Bool = true,
                               _ body: (MCPClient, FakeHTTP) async throws -> Void) async throws {
            let fake = try FakeHTTP(args)
            let client = MCPClient(channel: MCPHTTPChannel(url: fake.url, headers: headers), framing: .wholeMessages)
            do {
                if connect { _ = try await client.connect() }
                try await body(client, fake)
            } catch {
                await client.close()
                await fake.stop()
                throw error
            }
            await client.close()
            await fake.stop()
        }

        @Test func httpConnectListCall() async throws {
            try await Self.withClient(["--tools", "3"]) { client, _ in
                let tools = try await client.listTools()
                #expect(tools.prefix(3).map(\.name) == ["echo", "add", "picture"])
                let result = try await client.callTool("echo", arguments: ["text": .string("hi")], timeout: .seconds(10))
                #expect(result.content == [.text("hi")])
                let sum = try await client.callTool("add", arguments: ["a": .number(2), "b": .number(3)], timeout: .seconds(10))
                #expect(sum.content == [.text("5")])
            }
        }

        @Test func httpSSECall() async throws {
            try await Self.withClient(["--sse-calls"]) { client, _ in
                let result = try await client.callTool("echo", arguments: ["text": .string("streamed")], timeout: .seconds(10))
                #expect(result.content == [.text("streamed")])
                let tools = try await client.listTools()
                #expect(tools.count == 3)
            }
        }

        @Test func sessionIdEchoed() async throws {
            let record = MCPClientTests.recordURL()
            defer { try? FileManager.default.removeItem(at: record) }
            try await Self.withClient(["--record", record.path]) { client, _ in
                _ = try await client.listTools()
            }
            let entries = MCPClientTests.records(record)
            let initialize = entries.first { $0["method"]?.stringValue == "initialize" }
            let list = entries.first { $0["method"]?.stringValue == "tools/list" }
            #expect(initialize?["headers"]?["mcp-session-id"] == nil)
            let session = list?["headers"]?["mcp-session-id"]?.stringValue
            #expect(session?.isEmpty == false)
            #expect(list?["headers"]?["mcp-protocol-version"]?.stringValue == "2025-11-25")
            #expect(list?["headers"]?["accept"]?.stringValue == "application/json, text/event-stream")
            let initialized = entries.first { $0["method"]?.stringValue == "notifications/initialized" }
            #expect(initialized?["headers"]?["mcp-session-id"]?.stringValue == session)
        }

        @Test func missingTokenIs401() async throws {
            try await Self.withClient(["--require-token"], connect: false) { client, _ in
                await #expect(throws: MCPError.http(status: 401, body: "unauthorized")) { _ = try await client.connect() }
            }
            try await Self.withClient(["--require-token"], headers: ["Authorization": "Bearer test-token"]) { client, _ in
                let tools = try await client.listTools()
                #expect(tools.count == 3)
            }
        }

        @Test func oldVersionRejectedOverHTTP() async throws {
            try await Self.withClient(["--protocol", "2024-11-05"], connect: false) { client, _ in
                await #expect(throws: MCPError.unsupportedVersion("2024-11-05")) { _ = try await client.connect() }
            }
        }

        /// The server pings with the id of a call in flight, and rejects Bismuth's response to it: the call is not touched.
        @Test func serverPingWithACallsIdLeavesTheCallAlone() async throws {
            try await Self.withClient(["--ping-during", "echo", "--reject-responses"]) { client, _ in
                let result = try await client.callTool("echo", arguments: ["text": .string("still mine")], timeout: .seconds(10))
                #expect(result.content == [.text("still mine")])
                let sum = try await client.callTool("add", arguments: ["a": .number(1), "b": .number(1)], timeout: .seconds(10))
                #expect(sum.content == [.text("2")])
            }
        }

        /// A forgotten session ends the channel; the call reports the 404 so the owner can reconnect.
        @Test func expiredSessionEndsTheChannel() async throws {
            try await Self.withClient(["--expire-after", "2"]) { client, _ in
                _ = try await client.callTool("echo", arguments: ["text": .string("a")], timeout: .seconds(10))
                await #expect(throws: MCPError.http(status: 404, body: "session expired")) {
                    _ = try await client.callTool("echo", arguments: ["text": .string("b")], timeout: .seconds(10))
                }
            }
        }

        @Test func listChangedOverGetStream() async throws {
            try await Self.withClient(["--list-changed-after", "echo"]) { client, _ in
                let (changes, continuation) = AsyncStream<Void>.makeStream()
                await client.onToolsChanged { continuation.yield() }
                _ = try await client.callTool("echo", arguments: ["text": .string("x")], timeout: .seconds(10))
                let fired = await withTaskGroup(of: Bool.self) { group in
                    group.addTask { for await _ in changes { return true }; return false }
                    group.addTask { try? await Task.sleep(for: .seconds(5)); return false }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
                #expect(fired)
                let tools = try await client.listTools()
                #expect(tools.contains { $0.name == "added_tool" })
            }
        }
    }
}
