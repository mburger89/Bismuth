import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

/// Checks against real things, never part of a normal run.
///
/// `realServerCheck` (BISMUTH_REAL_MCP=1) imports the servers in the user's Claude Code config (`~/.claude.json`, read only)
/// into a temp data dir and a memory secret store, then connects to each one and lists its tools. It makes no tool call.
/// The user's real Bismuth settings are never touched: `permissions.json` is only read, for its scopes. The result goes to
/// the file named by BISMUTH_REAL_MCP_OUT, with no secret in it. Build first: `swift build --product BismuthFakeMCP`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_REAL_MCP"] == "1")) @MainActor struct RealMCPServerTests {
    /// The first stderr or error line, shortened, with anything that looks like a token blanked out.
    nonisolated static func clean(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map(String.init).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let blanked = line.replacingOccurrences(of: "[A-Za-z0-9_\\-]{24,}", with: "<redacted>", options: .regularExpression)
        return String(blanked.prefix(200))
    }

    struct Outcome { var status: String; var tools: Int; var sandboxed: Bool; var detail: String }

    func connect(_ imported: MCPImportedServer, unsandboxed: Bool, scopes: Scopes, home: URL) async -> Outcome {
        let data = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("real-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let secrets = MemorySecretStore()
        for (account, value) in imported.secrets { try? secrets.set(value, for: account) }
        var config = imported.config
        // A web address can carry a token in its query, so a failure of an HTTP server records only its status.
        var isHTTP = false
        if case .http = config.transport { isHTTP = true }
        config.sandbox.unsandboxed = unsandboxed
        let manager = MCPServerManager(settings: MCPSettings(servers: [config]), secrets: secrets, dataDirectory: data, home: home,
                                       idleTimeout: .seconds(600), scopes: scopes, loginPath: { await LoginPath.current() })
        // A server that never answers must not hang the check.
        let watchdog = Task { try? await Task.sleep(for: .seconds(60)); await manager.stopAll() }
        await manager.refresh(config.id)
        watchdog.cancel()
        let sandboxed = manager.lastLaunchPlan(config.id)?.sandboxed ?? false
        let tail = manager.stderrTail(config.id)
        var outcome: Outcome
        switch manager.status[config.id] {
        case .connected(let count)?: outcome = Outcome(status: "connected", tools: count, sandboxed: sandboxed, detail: "")
        case .failed(let reason)?, .disconnected(let reason)?:
            outcome = Outcome(status: "failed", tools: 0, sandboxed: sandboxed, detail: isHTTP ? "" : Self.clean(reason) + (tail.isEmpty ? "" : " | stderr: " + Self.clean(tail)))
        default: outcome = Outcome(status: "no result", tools: 0, sandboxed: sandboxed, detail: "")
        }
        await manager.stopAll()
        return outcome
    }

    @Test func realServerCheck() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let imported = try MCPImport.load(.claudeCode, home: home, taken: [])
        // Scopes as the user has them: a read of permissions.json, else the defaults.
        let permissions = home.appendingPathComponent("Library/Application Support/Bismuth/permissions.json")
        var scopes = Scopes.defaults(home: home)
        var scopeSource = "defaults"
        if let data = try? Data(contentsOf: permissions), let settings = try? JSONDecoder().decode(PermissionSettings.self, from: data) {
            scopes = settings.scopes
            scopeSource = "permissions.json"
        }
        var lines = ["scopes from \(scopeSource): readable \(scopes.readable.count) folders, writable \(scopes.writable.count), network \(scopes.network)"]
        for server in imported {
            let kind: String
            switch server.config.transport {
            case .stdio: kind = "stdio"
            case .http: kind = "http"
            }
            lines.append("== \(server.config.name) (\(kind)), secrets imported: \(server.secrets.count), problem: \(server.problem.map(Self.clean) ?? "none")")
            if server.problem != nil { continue }
            let boxed = await connect(server, unsandboxed: false, scopes: scopes, home: home)
            lines.append("  default: \(boxed.status), \(boxed.tools) tools, sandboxed \(boxed.sandboxed)\(boxed.detail.isEmpty ? "" : ", " + boxed.detail)")
            if boxed.status != "connected" {
                let open = await connect(server, unsandboxed: true, scopes: scopes, home: home)
                lines.append("  unsandboxed: \(open.status), \(open.tools) tools\(open.detail.isEmpty ? "" : ", " + open.detail)")
            }
        }
        if let out = ProcessInfo.processInfo.environment["BISMUTH_REAL_MCP_OUT"] {
            try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
        print(lines.joined(separator: "\n"))
    }
}

/// The real `bismuth-engine` and Nemotron 4B through the app's own turn loop, with the fake MCP server (`--tools 100`).
/// Gated by `BISMUTH_LIVE=1`; takes the GPU, so run it under the shared lock, one test at a time:
/// `swift build --product BismuthFakeMCP && swift build -c release --product bismuth-engine &&
///  BISMUTH_LIVE=1 swift test --filter LiveMCPTests`. `BISMUTH_ENGINE_PATH` overrides the engine.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveMCPTests {
    static let question = "Use the fake server to add 17 and 25, then tell me the sum."

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    private struct Step { var name: String; var arguments: String; var status: String; var result: String }

    /// Five runs, each in a new chat. A success: `find_tools` or `add` was called, `add` ran with 17 and 25, and the reply
    /// holds 42. Prints `LIVE_MCP successes=n/5`.
    @Test func findsAndUsesATool() async throws {
        let fake = try ProcessSuites.MCPServerManagerTests.fakePath()
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-mcp-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The fake, sandbox off (the fake is a test binary in .build), `add` marked safe, its output not outside content.
        var server = MCPServerConfig(name: "fake", transport: .stdio(MCPStdio(command: fake, arguments: ["--tools", "100", "--tag", "live-mcp"])),
                                     outsideContent: false, sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 60)
        server.safeTools = ["add"]
        try await MCPStore(file: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": data.path])).save(MCPSettings(servers: [server]))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let catalog = ModelCatalog(roots: .standard(home: home), cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: EngineClient(executable: Self.engineURL()), catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), ShellTool()]),
            dataDirectory: data, toolHome: root, secrets: MemorySecretStore())
        await app.start()
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.id.lowercased().contains("nemotron-3-nano-4b") || $0.displayName.lowercased().contains("nemotron-3-nano-4b") }),
              !model.isOffline else {
            await app.shutdown()
            print("LIVE_MCP skipped: Nemotron 4B not found or offline")
            return
        }
        var successes = 0
        do {
            await app.select(model: model)
            #expect(app.loadedModelID == model.id, "the model should be loaded")
            await app.mcp.refresh(server.id)
            for attempt in 1...5 {
                app.newChat()
                let session = try #require(app.current)
                session.permissionLevel = .trusted
                session.send(Self.question)
                _ = await waitUntil(timeout: .seconds(600)) { !session.isGenerating }
                if session.isGenerating { await session.stopAndWait() }
                var steps: [Step] = []
                var answer = ""
                for block in session.log.blocks {
                    switch block {
                    case .tool(_, let record):
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                        let args = (try? encoder.encode(record.call.arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                        steps.append(Step(name: record.call.name, arguments: args, status: "\(record.status)", result: record.result ?? ""))
                    case .assistantText(_, let text, _): answer = text
                    default: break
                    }
                }
                let usedTools = steps.contains { $0.name == "find_tools" || $0.name == "add" }
                let adds = steps.filter { $0.name == "add" && $0.arguments.contains("17") && $0.arguments.contains("25") }
                let ok = usedTools && adds.contains { $0.status.contains("done") } && answer.contains("42")
                if ok { successes += 1 }
                print("LIVE_MCP attempt \(attempt) \(ok ? "ok" : "FAILED")")
                for step in steps { print("LIVE_MCP   call \(step.name) \(step.arguments) -> \(step.status) \(step.result.prefix(120).replacingOccurrences(of: "\n", with: " | "))") }
                print("LIVE_MCP   answer: \(answer.prefix(300).replacingOccurrences(of: "\n", with: " | "))")
            }
        } catch {
            await app.shutdown()
            throw error
        }
        await app.shutdown()
        print("LIVE_MCP successes=\(successes)/5")
        #expect(successes >= 1, "the model never found and used `add`")
    }
}
