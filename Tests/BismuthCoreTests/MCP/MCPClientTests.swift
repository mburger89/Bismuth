@testable import BismuthCore
import Foundation
import Testing

extension ProcessSuites {
    /// Drives `MCPClient` against the `BismuthFakeMCP` binary. Build it first: `swift build --product BismuthFakeMCP`.
    @Suite struct MCPClientTests {
        static func makeClient(_ args: [String], initializeTimeout: Duration = .seconds(30)) throws -> MCPClient {
            let process = try ServerProcess(executable: try FakeMCPSmokeTests.fakeMCPURL().path, arguments: args,
                                            environment: ProcessInfo.processInfo.environment,
                                            currentDirectory: FileManager.default.temporaryDirectory)
            return MCPClient(channel: process, framing: .newlineDelimited, initializeTimeout: initializeTimeout)
        }

        /// Connects, runs `body`, and always closes the client, so the fake never outlives the test.
        static func withClient(_ args: [String] = [], connect: Bool = true, initializeTimeout: Duration = .seconds(30),
                               _ body: (MCPClient) async throws -> Void) async throws {
            let client = try makeClient(args, initializeTimeout: initializeTimeout)
            do {
                if connect { _ = try await client.connect() }
                try await body(client)
            } catch {
                await client.close()
                throw error
            }
            await client.close()
        }

        static func recordURL() -> URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("mcp-record-\(UUID().uuidString).jsonl")
        }

        static func records(_ url: URL) -> [JSONValue] {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { JSONValue.parse(Data($0.utf8)) }
        }

        @Test func connectListsAndCalls() async throws {
            try await Self.withClient(["--tools", "3"]) { client in
                let tools = try await client.listTools()
                #expect(tools.prefix(3).map(\.name) == ["echo", "add", "picture"])
                let result = try await client.callTool("echo", arguments: ["text": .string("hi")], timeout: .seconds(10))
                #expect(result.content == [.text("hi")])
                #expect(!result.isError)
            }
        }

        @Test func connectReportsServerInfo() async throws {
            try await Self.withClient(connect: false) { client in
                let info = try await client.connect()
                #expect(info.name == "fake")
                #expect(info.protocolVersion == "2025-11-25")
            }
        }

        @Test func pagination() async throws {
            try await Self.withClient(["--page-size", "2", "--tools", "7"]) { client in
                let tools = try await client.listTools()
                #expect(tools.count == 7)
            }
        }

        @Test func versionDowngrade() async throws {
            try await Self.withClient(["--protocol", "2025-03-26"], connect: false) { client in
                let info = try await client.connect()
                #expect(info.protocolVersion == "2025-03-26")
            }
        }

        @Test func unsupportedVersion() async throws {
            let client = try Self.makeClient(["--protocol", "2024-10-07"])
            await #expect(throws: MCPError.unsupportedVersion("2024-10-07")) { _ = try await client.connect() }
            #expect(MCPError.unsupportedVersion("2024-11-05").localizedDescription
                    == "The server speaks MCP 2024-11-05, which Bismuth doesn't support.")
            await client.close()
        }

        /// Older SDKs still speak 2024-11-05; over stdio that is fine for a tools-only client.
        @Test func oldVersionAcceptedOverStdio() async throws {
            try await Self.withClient(["--protocol", "2024-11-05"], connect: false) { client in
                let info = try await client.connect()
                #expect(info.protocolVersion == "2024-11-05")
                let result = try await client.callTool("echo", arguments: ["text": .string("old")], timeout: .seconds(10))
                #expect(result.content == [.text("old")])
            }
        }

        /// A line past the client's limit ends the connection while the process lives on: that is a lost connection,
        /// reported at once, not a protocol error and not an exit.
        @Test func framingCloseIsConnectionLost() async throws {
            try await Self.withClient(["--oversized-line", "echo"]) { client in
                let started = ContinuousClock.now
                await #expect(throws: MCPError.connectionLost) {
                    _ = try await client.callTool("echo", arguments: [:], timeout: .seconds(20))
                }
                #expect(ContinuousClock.now - started < .seconds(2))
                #expect(MCPError.connectionLost.errorDescription == "The connection closed.")
            }
        }

        @Test func errorDescriptions() {
            #expect(MCPError.initializeTimedOut.errorDescription == "The server didn't answer within 30 seconds of starting.")
            #expect(MCPError.timedOut.errorDescription == "The tool didn't answer in time.")
            #expect(MCPError.serverExited(code: 3, stderrTail: "x").errorDescription == "The server stopped (exit code 3).")
            #expect(MCPError.http(status: 502, body: "b").errorDescription == "The server answered with HTTP 502.")
            #expect(MCPError.protocolError("odd").errorDescription == "odd")
        }

        @Test func hugeBadLineIsCapped() async throws {
            let (a, b) = PairChannel.pair()
            let client = MCPClient(channel: a, framing: .newlineDelimited)
            let connecting = Task { try await client.connect() }
            try await b.send(Data((String(repeating: "x", count: 1_000_000) + "\n").utf8))
            for _ in 0..<500 where await client.badLines.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            let lines = await client.badLines
            #expect(lines.count == 1)
            #expect((lines.first ?? "").utf8.count <= 4096)
            #expect(lines.first?.hasSuffix("…") == true)
            connecting.cancel()
            await client.close()
        }

        @Test func bannerIsSkipped() async throws {
            try await Self.withClient(["--banner"]) { client in
                #expect(await client.badLines.contains("fake-mcp starting…"))
                let tools = try await client.listTools()
                #expect(tools.count == 3)
            }
        }

        @Test func initializeHangTimesOut() async throws {
            let client = try Self.makeClient(["--hang", "initialize"], initializeTimeout: .seconds(1))
            let started = ContinuousClock.now
            await #expect(throws: MCPError.initializeTimedOut) { _ = try await client.connect() }
            #expect(ContinuousClock.now - started < .seconds(5))
            await client.close()
        }

        @Test func callTimeout() async throws {
            let record = Self.recordURL()
            defer { try? FileManager.default.removeItem(at: record) }
            try await Self.withClient(["--hang", "echo", "--record", record.path]) { client in
                await #expect(throws: MCPError.timedOut) {
                    _ = try await client.callTool("echo", arguments: [:], timeout: .seconds(1))
                }
                let sum = try await client.callTool("add", arguments: ["a": .number(1), "b": .number(2)], timeout: .seconds(10))
                #expect(sum.content.first.map { if case .text = $0 { true } else { false } } == true)
            }
            let cancelled = Self.records(record).filter { $0["method"]?.stringValue == "notifications/cancelled" }
            #expect(cancelled.count == 1)
            #expect(cancelled.first?["params"]?["requestId"]?.intValue == 2)
            #expect(cancelled.first?["params"]?["reason"]?.stringValue == "Timed out")
            #expect(!Self.records(record).contains { $0["method"]?.stringValue == "$/cancelRequest" })
        }

        @Test func cancelSendsNotification() async throws {
            let record = Self.recordURL()
            defer { try? FileManager.default.removeItem(at: record) }
            try await Self.withClient(["--hang", "echo", "--record", record.path]) { client in
                let call = Task { try await client.callTool("echo", arguments: [:], timeout: .seconds(30)) }
                try await Task.sleep(for: .milliseconds(200))
                let started = ContinuousClock.now
                call.cancel()
                await #expect(throws: CancellationError.self) { _ = try await call.value }
                #expect(ContinuousClock.now - started < .seconds(1))
            }
            let all = Self.records(record)
            let cancelled = all.filter { $0["method"]?.stringValue == "notifications/cancelled" }
            #expect(cancelled.count == 1)
            #expect(cancelled.first?["params"]?["requestId"]?.intValue == 2)
            #expect(cancelled.first?["params"]?["reason"]?.stringValue == "Stopped by the user")
            #expect(!all.contains { $0["method"]?.stringValue == "$/cancelRequest" })
        }

        @Test func crashMidCall() async throws {
            try await Self.withClient(["--crash", "echo"]) { client in
                do {
                    _ = try await client.callTool("echo", arguments: [:], timeout: .seconds(10))
                    Issue.record("the call should fail")
                } catch let MCPError.serverExited(code, _) {
                    #expect(code == 3)
                }
            }
        }

        @Test func isErrorAndStructured() async throws {
            try await Self.withClient(["--error", "echo", "--structured", "add"]) { client in
                let failed = try await client.callTool("echo", arguments: [:], timeout: .seconds(10))
                #expect(failed.isError)
                let structured = try await client.callTool("add", arguments: [:], timeout: .seconds(10))
                #expect(structured.structured == .object(["ok": .bool(true)]))
                #expect(structured.content.isEmpty)
            }
        }

        @Test func listChangedNotifies() async throws {
            let count = CallCounter()
            try await Self.withClient(["--list-changed-after", "echo"]) { client in
                await client.onToolsChanged { count.increment() }
                let before = try await client.listTools().count
                _ = try await client.callTool("echo", arguments: [:], timeout: .seconds(10))
                for _ in 0..<200 where count.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
                #expect(count.value == 1)
                let after = try await client.listTools().count
                #expect(after == before + 1)
            }
        }

        @Test func imageContent() async throws {
            try await Self.withClient { client in
                let result = try await client.callTool("picture", arguments: [:], timeout: .seconds(10))
                let image = result.content.compactMap { content -> Data? in
                    if case .image(let data, "image/png") = content { return data }
                    return nil
                }
                #expect(image.count == 1)
                #expect(image.first?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
            }
        }

        @Test func unknownToolIsAProtocolError() async throws {
            try await Self.withClient { client in
                await #expect(throws: MCPError.self) {
                    _ = try await client.callTool("nope", arguments: [:], timeout: .seconds(10))
                }
            }
        }

        @Test func bigResultArrives() async throws {
            try await Self.withClient(["--big-result", "echo"]) { client in
                let started = ContinuousClock.now
                let result = try await client.callTool("echo", arguments: [:], timeout: .seconds(20))
                guard case .text(let text) = result.content.first else { Issue.record("no text"); return }
                #expect(text.utf8.count >= 10_000_000)
                #expect(ContinuousClock.now - started < .seconds(10))
            }
        }
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
