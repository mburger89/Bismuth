import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

extension ProcessSuites {
    /// Found MCP servers in the app model: temp home with hand-written fixtures, a fake login shell, a memory secret store.
    @Suite(.serialized) @MainActor struct FoundServersTests {
        @MainActor final class Env {
            let root: URL, home: URL, data: URL
            let secrets = MemorySecretStore()
            let app: AppModel

            var seededID: UUID?

            init(preload: MCPSettings? = nil, seed: Bool = false) throws {
                var base = NSTemporaryDirectory()
                if let real = realpath(base, nil) { base = String(cString: real); free(real) }
                root = URL(fileURLWithPath: base).appendingPathComponent("found-servers-\(UUID().uuidString)")
                home = root.appendingPathComponent("home")
                data = root.appendingPathComponent("data")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
                // A fake login shell: runs the script with TESTVAR set. The user's real shell is never started.
                let shell = root.appendingPathComponent("fakeshell")
                try "#!/bin/sh\nexport TESTVAR=fake-value TEST_API_TOKEN=tok-value TEST_API_KEY=key-value GH_PAT=pat-value\nexec /bin/sh -c \"$4\"\n".write(to: shell, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
                if let preload {
                    try JSONEncoder().encode(preload).write(to: data.appendingPathComponent("mcp.json"))
                }
                if seed {
                    let key = MCPFoundKey(app: .cursor, scope: .user, sourceName: "alpha")
                    let entry = MCPFoundEntry(key: key, name: "alpha")
                    seededID = entry.id
                    var settings = MCPSettings()
                    settings.found = [entry]
                    try JSONEncoder().encode(settings).write(to: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": data.path]))
                }
                app = AppModel(
                    engine: EngineClient(executable: root.appendingPathComponent("no-engine")),
                    catalog: ModelCatalog(roots: ModelRoots(extraFolders: []), cacheFile: root.appendingPathComponent("catalog.json")),
                    chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
                    settings: SettingsStore(file: root.appendingPathComponent("settings.json")), budget: AppFixture.budget,
                    permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: home),
                    tools: ToolRegistry(tools: []), dataDirectory: data, toolHome: home, projectorsDirectory: root.appendingPathComponent("projectors"),
                    secrets: secrets, serveSecrets: MemorySecretStore(), phoneSecrets: MemorySecretStore(),
                    shell: ShellEnvironment(shell: shell.path, timeout: .seconds(5)))
                app.controlServerEnabled = false
            }

            func cursor(_ servers: [String: [String: Any]]) throws {
                let folder = home.appendingPathComponent(".cursor")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: ["mcpServers": servers])
                try data.write(to: folder.appendingPathComponent("mcp.json"), options: .atomic)
            }

            func begin() async {
                await app.prepareMCP()
                await app.refreshFoundServers()
            }

            func writeHome(_ path: String, _ text: String) throws {
                let url = home.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url)
            }

            /// The entry as written to mcp.json.
            func savedEntry(_ id: UUID) throws -> MCPFoundEntry? {
                let file = BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": data.path])
                return try JSONDecoder().decode(MCPSettings.self, from: Data(contentsOf: file)).found.first { $0.id == id }
            }

            func finish() async {
                await app.shutdown()
                try? FileManager.default.removeItem(at: root)
            }

            var managerServers: [MCPServerConfig] { app.mcp.currentSettings.servers }
        }

        private func withEnv(preload: MCPSettings? = nil, seed: Bool = false, _ body: (Env) async throws -> Void) async throws {
            let env = try Env(preload: preload, seed: seed)
            do { try await body(env) } catch { await env.finish(); throw error }
            await env.finish()
        }

        private static let alpha: [String: [String: Any]] = ["alpha": ["command": "/usr/bin/true", "args": ["one"]]]

        private func stdio(_ config: MCPServerConfig?) -> MCPStdio? {
            if case .stdio(let value) = config?.transport { value } else { nil }
        }

        @Test func foundServersListedOff() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(env.app.foundServers.map(\.name) == ["alpha"])
                #expect(env.app.mcpSettings.found.first?.enabled == false)
                #expect(env.managerServers.isEmpty)   // nothing off or unresolved reaches the manager
            }
        }

        @Test func enablingHandsManagerTheServer() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["${TESTVAR}"]]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                let server = try #require(env.managerServers.first { $0.id == id })
                #expect(server.enabled)
                #expect(stdio(server)?.arguments == ["fake-value"])   // filled from the login shell
            }
        }

        @Test func unsetReferenceBecomesTheServersProblem() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["${NOT_SET_ANYWHERE}"]]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.first?.problem?.contains("NOT_SET_ANYWHERE") == true)
                #expect(env.managerServers.isEmpty)
            }
        }

        @Test func editInSourceSwitchesOffAndSwitchingOnRunsTheNewOne() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                #expect(stdio(env.managerServers.first)?.arguments == ["one"])
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["two"]]])
                env.app.updateFoundEntry(id) { $0.safeTools = ["read"] }
                await env.app.refreshFoundServers()
                #expect(env.managerServers.isEmpty)
                #expect(!env.app.mcp.isRunning(id))
                let entry = try #require(env.app.mcpSettings.found.first)
                #expect(env.app.mcpSettings.found.count == 1)   // same entry
                #expect(!entry.enabled && entry.setupChanged && entry.safeTools.isEmpty)
                #expect(MCPSettingsView.foundNote(env.app.foundServers.first?.problem, entry: entry)
                    == "Changed since you switched it on. Check it and switch it on again.")
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                #expect(stdio(env.managerServers.first { $0.id == id })?.arguments == ["two"])
                #expect(env.app.mcpSettings.found.first?.setupChanged == false)
            }
        }

        @Test func newReferenceSwitchesOffBeforeItIsFilled() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                env.app.setFoundEnabled(try #require(env.app.foundServers.first?.id), true)
                await env.app.refreshFoundServers()
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["${NOT_SET_ANYWHERE}"]]])
                await env.app.refreshFoundServers()
                #expect(env.app.mcpSettings.found.first?.enabled == false)
                #expect(env.app.foundServers.first?.problem == nil)   // nothing was asked of the shell
                #expect(env.managerServers.isEmpty)
            }
        }

        @Test func sameFileReadAgainStaysOn() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                env.app.setFoundEnabled(try #require(env.app.foundServers.first?.id), true)
                await env.app.refreshFoundServers()
                let before = env.managerServers
                try env.cursor(Self.alpha)
                await env.app.refreshFoundServers()
                #expect(env.app.mcpSettings.found.first?.enabled == true)
                #expect(env.managerServers == before)
            }
        }

        @Test func changedWhileTheAppWasClosedStartsNothing() async throws {
            var entry = MCPFoundEntry(key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "alpha"), name: "alpha")
            entry.sandbox = MCPSandbox(unsandboxed: true)
            entry.setEnabled(true, shown: .stdio(MCPStdio(command: "/usr/bin/true")))
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("found-marker-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: marker) }
            try await withEnv(preload: MCPSettings(found: [entry])) { env in
                let script = env.root.appendingPathComponent("touch.sh")
                try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try env.cursor(["alpha": ["command": script.path]])
                await env.begin()
                await env.app.flushMCP()
                try await Task.sleep(for: .milliseconds(400))
                #expect(env.managerServers.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: marker.path))
                let saved = try #require(try env.savedEntry(entry.id))
                #expect(!saved.enabled && saved.setupChanged)
            }
        }

        @Test func entryWithoutADigestStaysOnAndGetsOne() async throws {
            var entry = MCPFoundEntry(key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "alpha"), name: "alpha")
            entry.enabled = true
            try await withEnv(preload: MCPSettings(found: [entry])) { env in
                try env.cursor(Self.alpha)
                await env.begin()
                await env.app.flushMCP()
                let saved = try #require(try env.savedEntry(entry.id))
                #expect(saved.enabled && saved.approvedDigest != nil && !saved.setupChanged)
                #expect(env.managerServers.map(\.id) == [entry.id])
            }
        }

        @Test func removedFromSourceLeavesManager() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                env.app.setFoundEnabled(try #require(env.app.foundServers.first?.id), true)
                await env.app.refreshFoundServers()
                #expect(env.managerServers.count == 1)
                try env.cursor([:])
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.isEmpty)
                #expect(env.managerServers.isEmpty)
                #expect(env.app.mcpSettings.found.count == 1)   // the entry is kept
            }
        }

        @Test func halfWrittenSourceDoesNotStopAnEnabledServer() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                try Data("{ \"mcpServers\": { \"alpha\": {".utf8).write(to: env.home.appendingPathComponent(".cursor/mcp.json"))
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.id) == [id])
                #expect(env.managerServers.first { $0.id == id }?.enabled == true)
            }
        }

        @Test func findInOtherAppsOffClearsList() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                env.app.setFoundEnabled(try #require(env.app.foundServers.first?.id), true)
                await env.app.refreshFoundServers()
                #expect(env.managerServers.count == 1)
                env.app.updateMCP { $0.findInOtherApps = false }
                #expect(env.app.foundServers.isEmpty)
                #expect(env.managerServers.isEmpty)
                #expect(env.app.found.watcher.watchedFolders.isEmpty)
                env.app.updateMCP { $0.findInOtherApps = true }
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["alpha"])
                #expect(env.managerServers.count == 1)   // still switched on
            }
        }

        @Test func savedFileHasNoFoundConnection() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["one"], "env": ["SOME_TOKEN": "fake-token-value"]]])
                await env.begin()
                env.app.setFoundEnabled(try #require(env.app.foundServers.first?.id), true)
                await env.app.refreshFoundServers()
                await env.app.flushMCP()
                let text = try String(contentsOf: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": env.data.path]), encoding: .utf8)
                #expect(text.contains("alpha"))
                for forbidden in ["/usr/bin/true", "command", "args", "fake-token-value", "SOME_TOKEN"] {
                    #expect(!text.contains(forbidden), "mcp.json must not hold \(forbidden)")
                }
            }
        }

        @Test func announceCalledOnceForNewServers() async throws {
            try await withEnv { env in
                var calls: [[String]] = []
                env.app.announceFound = { calls.append($0.map(\.name)) }
                try env.cursor(Self.alpha)
                await env.begin()
                await env.app.refreshFoundServers()
                #expect(calls == [["alpha"]])
                #expect(env.app.mcpSettings.found.allSatisfy { $0.announced })
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["one"]], "beta": ["command": "/usr/bin/false"]])
                await env.app.refreshFoundServers()
                #expect(calls == [["alpha"], ["beta"]])
            }
        }

        @Test func noAnnounceWhileMCPOff() async throws {
            try await withEnv { env in
                var calls = 0
                env.app.announceFound = { _ in calls += 1 }
                await env.app.prepareMCP()
                env.app.updateMCP { $0.enabled = false }
                try env.cursor(Self.alpha)
                await env.app.refreshFoundServers()
                #expect(calls == 0)
                #expect(env.app.mcpSettings.found.allSatisfy { !$0.announced })
                env.app.updateMCP { $0.enabled = true }
                await env.app.refreshFoundServers()   // switching on asks for one reading
                #expect(calls == 1)
                env.app.updateMCP { $0.findInOtherApps = false }
                env.app.updateMCP { $0.enabled = false }
                await env.app.refreshFoundServers()
                #expect(calls == 1)
            }
        }

        @Test func nilCallbackMarksNothing() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(env.app.mcpSettings.found.allSatisfy { !$0.announced })
            }
        }

        @Test func watchingPicksUpAChange() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(!env.app.found.watcher.watchedFolders.isEmpty)
                try env.cursor(["gamma": ["command": "/usr/bin/true"]])
                for _ in 0 ..< 100 where env.app.foundServers.map(\.name) != ["gamma"] {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(env.app.foundServers.map(\.name) == ["gamma"])
            }
        }

        @Test func makeOwnCopyCreatesOwnServerWithSecretsInStore() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "env": [
                    "API_KEY": "${TESTVAR}", "OTHER_TOKEN": "${NOT_SET_ANYWHERE}", "PLAIN": "x"]]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                let copyID = try await env.app.makeOwnCopy(ofFound: id)
                let copy = try #require(env.app.mcpSettings.servers.first { $0.id == copyID })
                #expect(copy.name == "alpha")
                let environment = try #require(stdio(copy)?.environment)
                guard case .secret(let account) = environment["API_KEY"] else { Issue.record("API_KEY not a secret"); return }
                #expect(env.secrets.value(for: account) == "fake-value")
                guard case .secret(let other) = environment["OTHER_TOKEN"] else { Issue.record("OTHER_TOKEN not a secret"); return }
                #expect(env.secrets.value(for: other) == "${NOT_SET_ANYWHERE}")   // unfillable: literal text
                #expect(environment["PLAIN"] == .plain("x"))
                #expect(env.app.foundServers.isEmpty)   // hidden: the same server is now an own one
                await env.app.flushMCP()
                let text = try String(contentsOf: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": env.data.path]), encoding: .utf8)
                #expect(!text.contains("fake-value"))
            }
        }

        // MARK: Fix round 1

        @Test func enabledFoundServerAtLaunchIsAdoptedNotStarted() async throws {
            var entry = MCPFoundEntry(key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "alpha"), name: "alpha")
            entry.enabled = true
            entry.sandbox = MCPSandbox(unsandboxed: true)
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("found-marker-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: marker) }
            try await withEnv(preload: MCPSettings(found: [entry])) { env in
                let script = env.root.appendingPathComponent("touch.sh")
                try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try env.cursor(["alpha": ["command": script.path]])
                // A cache file from an earlier run lists a tool.
                let cacheDir = BismuthPaths.mcpDirectory(environment: ["BISMUTH_DATA_DIR": env.data.path])
                    .appendingPathComponent("alpha", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                let cache = MCPToolCache(instructions: nil, tools: [MCPToolDescriptor(name: "ping", description: "x", inputSchema: .object([:]))])
                try JSONEncoder().encode(cache).write(to: cacheDir.appendingPathComponent("tools.json"))
                await env.begin()
                try await Task.sleep(for: .milliseconds(400))
                #expect(env.managerServers.map(\.id) == [entry.id])
                #expect(env.app.mcp.status[entry.id] == .notStarted)
                #expect(!FileManager.default.fileExists(atPath: marker.path))
                #expect(env.app.mcp.listedTools(entry.id).map(\.name) == ["ping"])
            }
        }

        @Test func foundServerSwitchedOnLaterConnectsNow() async throws {
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("found-marker-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: marker) }
            try await withEnv { env in
                let script = env.root.appendingPathComponent("touch.sh")
                try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try env.cursor(["alpha": ["command": script.path]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                env.app.updateFoundEntry(id) { $0.sandbox = MCPSandbox(unsandboxed: true) }   // so the script may write the marker
                env.app.setFoundEnabled(id, true)
                await env.app.refreshFoundServers()
                for _ in 0 ..< 100 where !FileManager.default.fileExists(atPath: marker.path) {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(FileManager.default.fileExists(atPath: marker.path))
            }
        }

        @Test func inPlaceEditIsSeen() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(env.app.foundServers.map(\.name) == ["alpha"])
                let handle = try FileHandle(forWritingTo: env.home.appendingPathComponent(".cursor/mcp.json"))
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data(#"{"mcpServers":{"delta":{"command":"/usr/bin/true"}}}"#.utf8))
                try handle.close()
                for _ in 0 ..< 100 where env.app.foundServers.map(\.name) != ["delta"] {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(env.app.foundServers.map(\.name) == ["delta"])
            }
        }

        @Test func manyWatchedFoldersUseOneStreamAndFewDescriptors() async throws {
            try await withEnv { env in
                var folders = Set<String>()
                for index in 0 ..< 300 {
                    let url = env.root.appendingPathComponent("proj-\(index)", isDirectory: true)
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    folders.insert(url.path)
                }
                func openFDs() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
                let before = openFDs()
                let watcher = FoundFolderWatcher()
                watcher.update(folders)
                #expect(watcher.streamCount == 1)
                #expect(watcher.watchedFolders.count == 300)
                #expect(openFDs() - before < 10)
                watcher.stop()
                #expect(watcher.streamCount == 0)
            }
        }

        @Test func deletingOwnCopyBringsTheEnabledFoundServerBack() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                let copy = try await env.app.makeOwnCopy(ofFound: id)
                #expect(env.app.mcpSettings.found.first { $0.id == id }?.enabled == false)   // the copy took over
                #expect(env.app.foundServers.isEmpty)
                env.app.setFoundEnabled(id, true)
                await env.app.found.task?.value   // settled: nothing else is pending
                await env.app.removeMCPServer(copy)
                await env.app.found.task?.value   // only the pass the edit itself asked for: no new reading
                #expect(env.app.foundServers.map(\.id) == [id])
                #expect(env.managerServers.first { $0.id == id }?.enabled == true)
            }
        }

        @Test func ownCopyFillsEnvReferencesOneByOne() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true",
                                          "args": ["${TESTVAR}", "${workspaceFolder}/x", "${NOT_SET_ANYWHERE}"]]])
                await env.begin()
                let copyID = try await env.app.makeOwnCopy(ofFound: try #require(env.app.foundServers.first?.id))
                let copy = try #require(env.app.mcpSettings.servers.first { $0.id == copyID })
                #expect(stdio(copy)?.arguments == ["fake-value", "${workspaceFolder}/x", "${NOT_SET_ANYWHERE}"])
            }
        }

        @Test func halfWrittenClaudeJsonKeepsUserAndProjectServers() async throws {
            try await withEnv { env in
                let project = env.home.appendingPathComponent("proj").path
                try env.writeHome(".claude.json", """
                {"mcpServers":{"user-one":{"command":"/usr/bin/true","args":["u"]}},
                 "projects":{"\(project)":{"enabledMcpjsonServers":["proj-one"]}}}
                """)
                try env.writeHome("proj/.mcp.json", #"{"mcpServers":{"proj-one":{"command":"/usr/bin/true","args":["p"]}}}"#)
                await env.begin()
                #expect(Set(env.app.foundServers.map(\.name)) == ["user-one", "proj-one"])
                for server in env.app.foundServers { env.app.setFoundEnabled(server.id, true) }
                await env.app.refreshFoundServers()
                #expect(env.managerServers.count == 2)
                try env.writeHome(".claude.json", "{\"mcpServers\": {\"user-one\": {")
                await env.app.refreshFoundServers()
                #expect(Set(env.app.foundServers.map(\.name)) == ["user-one", "proj-one"])
                #expect(env.managerServers.count == 2 && env.managerServers.allSatisfy(\.enabled))
            }
        }


        // MARK: Final fix pass

        @Test func copyKeepsDefaultsAndUnsetReferencesVerbatim() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": [
                    "--port", "${BISMUTH_TEST_PORT:-8080}", "${NOT_SET_ANYWHERE}", "${workspaceFolder}/x", "${TESTVAR}"]]])
                await env.begin()
                let copyID = try await env.app.makeOwnCopy(ofFound: try #require(env.app.foundServers.first?.id))
                let copy = try #require(env.app.mcpSettings.servers.first { $0.id == copyID })
                #expect(stdio(copy)?.arguments == ["--port", "8080", "${NOT_SET_ANYWHERE}", "${workspaceFolder}/x", "fake-value"])
            }
        }

        @Test func copyWithFilledArgumentLeavesOneRowAndDeletingItBringsFoundBack() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["${TESTVAR}"]]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                let copy = try await env.app.makeOwnCopy(ofFound: id)
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.isEmpty)                       // one row: the copy
                #expect(env.app.mcpSettings.found.first { $0.id == id }?.copiedTo == copy)
                // Rules and the tool cache of that name belong to the one server; deleting the copy keeps them for the found one.
                env.app.updatePermissions { $0.rules["mcp:alpha/ping"] = .always }
                let folder = BismuthPaths.mcpDirectory(environment: ["BISMUTH_DATA_DIR": env.data.path])
                    .appendingPathComponent("alpha", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: folder.appendingPathComponent("tools.json"))
                await env.app.removeMCPServer(copy)
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.id) == [id])
                #expect(env.app.mcpSettings.found.first { $0.id == id }?.enabled == false)
                #expect(env.app.mcpSettings.found.first { $0.id == id }?.copiedTo == nil)
                #expect(env.app.permissionSettings.rules["mcp:alpha/ping"] == .always)
                #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("tools.json").path))
            }
        }

        @Test func ownServerAddedWithAFoundNameRenamesTheVisibleFoundServerOnce() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                // As if mcp.json had been edited by hand: an own server with the same name and another connection.
                let own = MCPServerConfig(name: "alpha", transport: .stdio(MCPStdio(command: "/usr/bin/false")))
                env.app.updateMCP { $0.servers.append(own) }
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["alpha-2"] && env.app.foundServers.first?.id == id)
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["alpha-2"])
                #expect(env.app.mcpSettings.found.first { $0.id == id }?.name == "alpha-2")
            }
        }

        @Test func copyStoresShellFilledValuesAsSecretsAndKeepsKeyLookingReferences() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true",
                                          "args": ["--header", "Authorization: Bearer ${TEST_API_TOKEN}", "${TESTVAR}"],
                                          "env": ["GH_PAT": "${TESTVAR}", "DATABASE_URL": "${TEST_API_KEY}", "PLAIN": "x"]],
                                "web": ["url": "https://example.com/mcp?api_key=${TEST_API_KEY}&p=${TESTVAR}"]])
                await env.begin()
                let alpha = try #require(env.app.foundServers.first { $0.name == "alpha" }?.id)
                let result = try await env.app.makeOwnCopyReport(ofFound: alpha)
                #expect(result.note == "Some values in this server\u{2019}s arguments come from your shell and look like keys. "
                    + "The copy keeps them as references; edit the copy to fill them.")
                let copy = try #require(env.app.mcpSettings.servers.first { $0.id == result.id })
                #expect(stdio(copy)?.arguments == ["--header", "Authorization: Bearer ${TEST_API_TOKEN}", "fake-value"])
                let environment = try #require(stdio(copy)?.environment)
                for (key, expected) in [("GH_PAT", "fake-value"), ("DATABASE_URL", "key-value")] {
                    guard case .secret(let account) = environment[key] else { Issue.record("\(key) not a secret"); continue }
                    #expect(env.secrets.value(for: account) == expected)
                }
                #expect(environment["PLAIN"] == .plain("x"))
                let web = try #require(env.app.foundServers.first { $0.name == "web" }?.id)
                let webCopy = try await env.app.makeOwnCopyReport(ofFound: web)
                if case .http(let http) = env.app.mcpSettings.servers.first(where: { $0.id == webCopy.id })?.transport {
                    #expect(http.url == "https://example.com/mcp?api_key=${TEST_API_KEY}&p=fake-value")
                } else { Issue.record("not http") }
                #expect(webCopy.note != nil)
                await env.app.flushMCP()
                let text = try String(contentsOf: BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": env.data.path]), encoding: .utf8)
                #expect(!text.contains("key-value") && !text.contains("tok-value"))
                #expect(text.contains("${TEST_API_TOKEN}") && text.contains("api_key=${TEST_API_KEY}"))
                // GH_PAT's value came from the shell: a secret, so not in the file even though it is not key-like in name.
                #expect(!text.contains("GH_PAT\":\"fake-value") && !text.contains("GH_PAT\" : \"fake-value"))
            }
        }

        @Test func copyKeepsPatReferenceInArgs() async throws {
            try await withEnv { env in
                try env.cursor(["alpha": ["command": "/usr/bin/true", "args": ["--token", "${GH_PAT}"]]])
                await env.begin()
                let alpha = try #require(env.app.foundServers.first { $0.name == "alpha" }?.id)
                let result = try await env.app.makeOwnCopyReport(ofFound: alpha)
                #expect(result.note == AppModel.copyKeptReferencesNote)
                let copy = try #require(env.app.mcpSettings.servers.first { $0.id == result.id })
                #expect(stdio(copy)?.arguments == ["--token", "${GH_PAT}"])
            }
        }

        @Test func enableQueuedBeforeLoadConnectsNow() async throws {
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("found-marker-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: marker) }
            var entry = MCPFoundEntry(key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "alpha"), name: "alpha")
            entry.sandbox = MCPSandbox(unsandboxed: true)
            try await withEnv(preload: MCPSettings(found: [entry])) { env in
                let script = env.root.appendingPathComponent("touch.sh")
                try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try env.cursor(["alpha": ["command": script.path]])
                env.app.setFoundEnabled(entry.id, true)   // before mcp.json has loaded
                await env.begin()
                for _ in 0 ..< 100 where !FileManager.default.fileExists(atPath: marker.path) {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(FileManager.default.fileExists(atPath: marker.path))   // connected, not just adopted
            }
        }

        @Test func switchingMCPOffPausesDiscoveryAndOnResumes() async throws {
            try await withEnv { env in
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(!env.app.found.watcher.watchedFolders.isEmpty)
                env.app.updateMCP { $0.enabled = false }
                #expect(env.app.found.watcher.watchedFolders.isEmpty && env.app.found.watcher.streamCount == 0)
                try env.cursor(["gamma": ["command": "/usr/bin/true"]])
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["alpha"])   // no reading while off
                #expect(env.app.found.watcher.streamCount == 0)
                env.app.updateMCP { $0.enabled = true }
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["gamma"])   // one reading on switching on
                #expect(env.app.found.watcher.streamCount == 1)
            }
        }

        @Test func removingTheMatchingOwnServerShowsTheFoundOneWithoutAnnouncing() async throws {
            let own = MCPServerConfig(name: "alpha", transport: .stdio(MCPStdio(command: "/usr/bin/true", arguments: ["one"])))
            try await withEnv(preload: MCPSettings(servers: [own])) { env in
                var calls: [[String]] = []
                env.app.announceFound = { calls.append($0.map(\.name)) }
                try env.cursor(Self.alpha)
                await env.begin()
                #expect(env.app.foundServers.isEmpty)                     // hidden: same name and connection
                #expect(env.app.mcpSettings.found.count == 1 && env.app.mcpSettings.found[0].announced)
                await env.app.removeMCPServer(own.id)
                await env.app.refreshFoundServers()
                #expect(env.app.foundServers.map(\.name) == ["alpha"])
                #expect(calls.isEmpty)
            }
        }

        @Test func discoveryDoesNotResolveSymlinkedProjectFilesIntoProtectedFolders() async throws {
            try await withEnv { env in
                let fm = FileManager.default
                try env.writeHome("Documents/secret/mcp.json", #"{"mcpServers":{"x":{"command":"npx"}}}"#)
                let project = env.home.appendingPathComponent("proj")
                try fm.createDirectory(at: project, withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: project.appendingPathComponent(".mcp.json").path,
                                          withDestinationPath: env.home.path + "/Documents/secret/mcp.json")
                try env.writeHome(".claude.json", #"{"projects":{"\#(project.path)":{"enableAllProjectMcpServers":true}}}"#)
                await env.begin()
                let documents = env.home.appendingPathComponent("Documents").path
                #expect(!env.app.found.watcher.watchedFolders.contains { $0.hasPrefix(documents) })
                #expect(env.app.foundServers.isEmpty)
            }
        }

        @MainActor private final class RecordingPoster: NotificationPosting {
            var posted: [FoundAnnouncement] = []
            func requestAuthorization() async -> Bool { true }
            func post(_ a: FoundAnnouncement) { posted.append(a) }
        }

        /// Turning on a found server from the notification's Enable, with no window open, enables and saves it and hands
        /// it to the manager, like an own server switched on; no window is opened.
        @Test func enableFromNotificationWithNoWindow() async throws {
            try await withEnv { env in
                // A harmless fake script in the temp dir: the manager's connect attempt spawns nothing real.
                let script = env.root.appendingPathComponent("fake-mcp.sh")
                try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try env.cursor(["alpha": ["command": script.path]])
                await env.begin()
                let id = try #require(env.app.foundServers.first?.id)
                let app = env.app
                var openedSettings = 0
                // Wired as main.swift wires it.
                app.openSettingsWindow = { openedSettings += 1 }
                let notifier = FoundNotificationWiring.makeNotifier(model: app, poster: RecordingPoster())
                notifier.handle(actionIdentifier: FoundServerNotifier.enableAction,
                                userInfo: [FoundServerNotifier.serverIDKey: id.uuidString])
                await app.refreshFoundServers()
                await app.flushMCP()
                #expect(app.mcpSettings.found.first { $0.id == id }?.enabled == true)
                #expect(env.managerServers.first { $0.id == id }?.enabled == true)   // the manager has it
                #expect(try env.savedEntry(id)?.enabled == true)                      // saved, enabled
                #expect(openedSettings == 0)                                         // no window opened
                #expect(app.requestedSettingsTab == nil)                             // Enable does not open Settings
            }
        }

        @Test func reviewAndBodyClickOpenSettingsOnMCPTab() async throws {
            try await withEnv { env in
                let app = env.app
                var opened = 0
                app.openSettingsWindow = { opened += 1 }
                let notifier = FoundNotificationWiring.makeNotifier(model: app, poster: RecordingPoster())
                for action in [FoundServerNotifier.reviewAction, FoundServerNotifier.defaultActionIdentifier] {
                    app.requestedSettingsTab = nil
                    notifier.handle(actionIdentifier: action, userInfo: [:])
                    #expect(app.requestedSettingsTab == .mcp)
                }
                #expect(opened == 2)
            }
        }

        /// An Enable that arrives before `mcp.json` has loaded is applied on top of the loaded settings and saved.
        @Test func enableBeforeSettingsLoadIsAppliedAfterLoad() async throws {
            try await withEnv(seed: true) { env in
                let app = env.app
                let id = try #require(env.seededID)
                // No suspension yet: the load task has not run.
                let notifier = FoundNotificationWiring.makeNotifier(model: app, poster: RecordingPoster())
                notifier.handle(actionIdentifier: FoundServerNotifier.enableAction,
                                userInfo: [FoundServerNotifier.serverIDKey: id.uuidString])
                await env.begin()
                await app.flushMCP()
                #expect(app.mcpSettings.found.first { $0.id == id }?.enabled == true)
                #expect(try env.savedEntry(id)?.enabled == true)
            }
        }
    }
}
