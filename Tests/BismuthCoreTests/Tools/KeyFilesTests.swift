import Foundation
import Testing
@testable import BismuthCore

/// The key files on the never-reachable list, for the file tools and under the real `sandbox-exec`.
@Suite struct KeyFilesTests {
    static let added = [
        ".claude.json", ".claude/.credentials.json", ".codex/auth.json", ".gemini/oauth_creds.json",
        ".cargo/credentials", ".cargo/credentials.toml", ".gem/credentials", ".m2/settings.xml",
        ".gradle/gradle.properties", ".azure", ".config/op", ".vault-token", ".terraform.d/credentials.tfrc.json",
        ".config/hub", ".cache/huggingface/token", ".config/git/credentials", ".pgpass", ".my.cnf",
        ".python_history", ".node_repl_history", ".psql_history", ".mysql_history", ".zsh_sessions",
        "Library/Application Support/Chromium", "Library/Application Support/Vivaldi",
        "Library/Application Support/com.operasoftware.Opera", "Library/Application Support/Google/Chrome Beta",
        "Library/Application Support/Google/Chrome Canary", "Library/Application Support/zen",
        "Library/Application Support/Claude/claude_desktop_config.json", ".cursor/mcp.json",
    ]

    let root: URL
    let home: URL
    let data: URL
    let work: URL

    init() throws {
        let tmp = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)!))
        root = tmp.appendingPathComponent("keyfiles-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    private func cleanup() { try? FileManager.default.removeItem(at: root) }

    private func context() -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: [home.path], writable: [home.path], network: false, shell: true),
                    home: home, workDirectory: work, dataDirectory: data)
    }

    @discardableResult
    private func write(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "secret".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func read(_ path: String) async throws -> ToolOutput {
        try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(path)]), context: context())
    }

    private func shell(_ command: String) async throws -> ToolOutput {
        try await ShellTool().run(ToolCall(id: "1", name: "run_shell", arguments: ["command": .string(command)]), context: context())
    }

    @Test func eachKeyFileIsRefused() async throws {
        defer { cleanup() }
        for entry in Self.added {
            // A folder entry is tried with a file in it.
            let isFolder = [".azure", ".config/op", ".zsh_sessions"].contains(entry)
                || entry.hasPrefix("Library/Application Support/") && !entry.hasSuffix(".json")
            let file = try write(isFolder ? entry + "/key" : entry)
            let link = home.appendingPathComponent("link-\(UUID().uuidString)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            for path in [file.path, "~/" + file.path.dropFirst(home.path.count + 1).uppercased(), link.path] {
                let out = try await read(path)
                #expect(out.isError && out.text.contains("protected"), "\(path)")
            }
        }
    }

    @Test func aNeighbourStaysReadable() async throws {
        defer { cleanup() }
        for name in [".codex/config.toml", ".claude/settings.json", ".cargo/config.toml", ".cache/huggingface/hub/x"] {
            let out = try await read(write(name).path)
            #expect(!out.isError && out.text == "secret", "\(name)")
        }
    }

    @Test(arguments: [".claude.json", ".cargo/credentials", ".azure/key", ".psql_history",
                      "Library/Application Support/Chromium/key", ".cursor/mcp.json"])
    func theSandboxRefusesIt(name: String) async throws {
        defer { cleanup() }
        let out = try await shell("cat '\(write(name).path)'")
        #expect(!out.text.contains("secret"))
        #expect(!out.text.hasSuffix("Exit code: 0"))
    }

    /// As dotfile managers lay them out.
    @Test func theSandboxRefusesALinkedKeyFileByBothNames() async throws {
        defer { cleanup() }
        let target = try write("dotfiles/claude.json")
        let link = home.appendingPathComponent(".claude.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        for path in [link.path, target.path] {
            let out = try await shell("cat '\(path)'")
            #expect(!out.text.contains("secret"), "\(path)")
            #expect(try await read(path).isError, "\(path)")
        }
    }

    @Test func theSandboxRefusesAKeyFileThatDoesNotExistYet() async throws {
        defer { cleanup() }
        let out = try await shell("echo x > '\(home.path)/.vault-token'")
        #expect(!out.text.hasSuffix("Exit code: 0"))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".vault-token").path))
    }
}
