import Foundation
import Testing
@testable import BismuthCore

@Suite struct MCPImportTests {
    private let sample = """
    {"mcpServers": {
      "fs": {"command": "npx", "args": ["-y", "server-fs", "/tmp"], "env": {"GITHUB_TOKEN": "fixture-token", "DEBUG": "1"}, "cwd": "/tmp"},
      "remote": {"type": "http", "url": "https://example.com/mcp", "headers": {"Authorization": "Bearer fixture-bearer", "X-Mode": "fast"}},
      "old": {"type": "sse", "url": "https://example.com/sse"},
      "empty": {}
    }}
    """

    private func tempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, _ source: MCPImportSource, home: URL) throws {
        let path = source.path(home: home)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path)
    }

    @Test func parsesClaudeCodeShape() throws {
        let servers = try MCPImport.parse(Data(sample.utf8), taken: [])
        let byName = Dictionary(uniqueKeysWithValues: servers.map { ($0.config.name, $0) })
        guard case .stdio(let stdio) = byName["fs"]?.config.transport else { Issue.record("fs not stdio"); return }
        #expect(stdio.command == "npx")
        #expect(stdio.arguments == ["-y", "server-fs", "/tmp"])
        #expect(stdio.workingDirectory == "/tmp")
        #expect(byName["fs"]?.problem == nil)
        guard case .http(let http) = byName["remote"]?.config.transport else { Issue.record("not http"); return }
        #expect(http.url == "https://example.com/mcp")
        #expect(http.headers["X-Mode"] == .plain("fast"))
        #expect(byName["old"]?.config.enabled == false)
        #expect(byName["old"]?.problem == "Uses the older SSE transport, which Bismuth doesn't support.")
        #expect(byName["empty"]?.problem == "Has no command or address.")
        #expect(byName["empty"]?.config.enabled == false)
    }

    @Test func secretsExtracted() throws {
        let servers = try MCPImport.parse(Data(sample.utf8), taken: [])
        let fs = try #require(servers.first { $0.config.name == "fs" })
        guard case .stdio(let stdio) = fs.config.transport else { return }
        let acct = MCPSecrets.account(server: fs.config.id, kind: "env", key: "GITHUB_TOKEN")
        #expect(stdio.environment["GITHUB_TOKEN"] == .secret(account: acct))
        #expect(fs.secrets[acct] == "fixture-token")
        #expect(stdio.environment["DEBUG"] == .plain("1"))
        #expect(fs.secrets.count == 1)
        let remote = try #require(servers.first { $0.config.name == "remote" })
        let hacct = MCPSecrets.account(server: remote.config.id, kind: "header", key: "Authorization")
        #expect(remote.secrets[hacct] == "Bearer fixture-bearer")
    }

    @Test func bareMapPaste() throws {
        let json = #"{"a": {"command": "x"}, "b": {"url": "https://h/mcp"}}"#
        let servers = try MCPImport.parse(Data(json.utf8), taken: [])
        #expect(servers.map(\.config.name) == ["a", "b"])
        if case .http = servers[1].config.transport {} else { Issue.record("b should be http") }
        #expect(throws: (any Error).self) { try MCPImport.parse(Data("[1]".utf8), taken: []) }
    }

    @Test func availableOnlyExisting() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(#"{"mcpServers": {"a": {"command": "x"}}, "projects": {"/p": {}}}"#, .claudeCode, home: home)
        try write(sample, .cursor, home: home)
        try write("{not json", .lmStudio, home: home)
        try write(#"{"mcpServers": {}}"#, .claudeDesktop, home: home)
        #expect(MCPImport.available(home: home) == [.claudeCode, .cursor])
    }

    @Test func importNeverWrites() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(sample, .cursor, home: home)
        let path = MCPImportSource.cursor.path(home: home)
        let before = try Data(contentsOf: path)
        let date = try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date
        _ = MCPImport.available(home: home)
        _ = try MCPImport.load(.cursor, home: home, taken: [])
        #expect(try Data(contentsOf: path) == before)
        #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date == date)
    }

    @Test func nameClashes() throws {
        let servers = try MCPImport.parse(Data(#"{"fs": {"command": "x"}}"#.utf8), taken: ["fs"])
        #expect(servers.first?.config.name == "fs-2")
    }
}
