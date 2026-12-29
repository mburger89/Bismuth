@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

extension ProcessSuites {
    /// The MCP servers tab of the Settings window, headless. Secrets go to a memory store, files to a temp folder.
    @MainActor
    @Suite(.serialized) struct MCPSettingsViewTests {
        private func window(_ f: AppFixture) throws -> TestWindow {
            let window = try TestWindow(size: Size(width: Pixels(700), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            window.tick()
            window.tick()
            return window
        }

        private func has(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

        private func openMCPTab(_ f: AppFixture) async throws -> TestWindow {
            let w = try window(f)
            try await w.runUntil { has(w, id: "settings.tab.mcp") }
            try w.click(w.element(identifier: "settings.tab.mcp"))
            try await w.runUntil { has(w, id: "settings.mcp.enabled") }
            return w
        }

        private func status(_ w: TestWindow, _ name: String) -> String? {
            guard let element = try? w.element(identifier: "settings.mcp.row.\(name).status") else { return nil }
            return element.value ?? element.label
        }

        private func type(_ w: TestWindow, _ text: String, into id: String) throws {
            try w.typeText(text, into: w.element(identifier: id))
        }

        private func mcpFile(_ f: AppFixture) -> URL {
            BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": f.root.appendingPathComponent("data").path])
        }

        private func storedSettings(_ f: AppFixture) async throws -> MCPSettings {
            await f.app.flushSaves()
            return try JSONDecoder().decode(MCPSettings.self, from: Data(contentsOf: mcpFile(f)))
        }

        /// Scrolls the editor until `id` is whole.
        private func reveal(_ w: TestWindow, _ id: String) throws {
            for _ in 0..<40 {
                let e = try w.element(identifier: id)
                if e.visibleFrame.size.height == e.frame.size.height { return }
                try w.scroll(w.element(identifier: "settings.mcp.editor.scroll"), byDeltaX: 0, deltaY: -80)
                w.tick()
            }
        }

        /// A server that never starts: it is switched off.
        private func quiet(_ name: String) -> MCPServerConfig {
            MCPServerConfig(name: name, transport: .stdio(MCPStdio(command: "/nonexistent/mcp")), enabled: false)
        }

        @Test func tabsSwitch() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await w.runUntil { has(w, id: "permission-level") }
                #expect(!has(w, id: "settings.mcp.enabled"))
                try w.click(w.element(identifier: "settings.tab.mcp"))
                try await w.runUntil { has(w, id: "settings.mcp.enabled") }
                #expect(has(w, id: "settings.mcp.alwaysLookUp"))
                #expect(!has(w, id: "permission-level"))
                try w.click(w.element(identifier: "settings.tab.permissions"))
                try await w.runUntil { has(w, id: "permission-level") }
                #expect(!has(w, id: "settings.mcp.enabled"))
            }
        }

        @Test func emptyState() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                #expect(has(w, id: "settings.mcp.empty"))
                #expect(has(w, id: "settings.mcp.add"))
                #expect(has(w, id: "settings.mcp.paste"))
                #expect(has(w, id: "settings.mcp.findInOtherApps"))
                #expect(!has(w, id: "settings.mcp.found"), "no other app has servers")
            }
        }

        @Test func addLocalServerSaves() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.add"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.name") }
                #expect(try w.element(identifier: "settings.mcp.editor.save").isEnabled == false, "no command yet")
                try type(w, "My Files", into: "settings.mcp.editor.name")
                try type(w, "/nonexistent/mcp", into: "settings.mcp.editor.command")
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.save") && has(w, id: "settings.mcp.row.my-files") }
                let stored = try await storedSettings(f)
                #expect(stored.servers.map(\.name) == ["my-files"])
                guard case .stdio(let stdio) = stored.servers[0].transport else { Issue.record("not stdio"); return }
                #expect(stdio.command == "/nonexistent/mcp")
            }
        }

        @Test func secretGoesToKeychain() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.add"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.name") }
                try type(w, "api", into: "settings.mcp.editor.name")
                try type(w, "/nonexistent/mcp", into: "settings.mcp.editor.command")
                try w.click(w.element(identifier: "settings.mcp.editor.env.add"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.env.0.key") }
                try type(w, "API_TOKEN", into: "settings.mcp.editor.env.0.key")
                try w.click(w.element(identifier: "settings.mcp.editor.env.0.secret"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.env.0.needs") }
                try type(w, "hunter2", into: "settings.mcp.editor.env.0.value")
                try await w.runUntil { !has(w, id: "settings.mcp.editor.env.0.needs") }
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { has(w, id: "settings.mcp.row.api") }
                let stored = try await storedSettings(f)
                let server = try #require(stored.servers.first)
                let account = MCPSecrets.account(server: server.id, kind: "env", key: "API_TOKEN")
                #expect(f.secrets.value(for: account) == "hunter2")
                let file = try String(contentsOf: mcpFile(f), encoding: .utf8)
                #expect(!file.contains("hunter2"))
                guard case .stdio(let stdio) = server.transport else { Issue.record("not stdio"); return }
                #expect(stdio.environment == ["API_TOKEN": .secret(account: account)])
                #expect(server.missingSecrets(f.secrets).isEmpty)
            }
        }

        @Test func existingSecretStaysWhenUntouched() async throws {
            try await withFixture(withModels: false) { f in
                var server = quiet("api")
                let account = MCPSecrets.account(server: server.id, kind: "env", key: "TOKEN")
                server.transport = .stdio(MCPStdio(command: "/nonexistent/mcp", environment: ["TOKEN": .secret(account: account)]))
                try f.secrets.set("keep-me", for: account)
                f.app.updateMCP { $0.servers = [server] }
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.row.api.edit"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.env.0.value") }
                #expect(!has(w, id: "settings.mcp.editor.env.0.needs"))
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.save") }
                #expect(f.secrets.value(for: account) == "keep-me")
                #expect(f.app.mcpSettings.servers.first?.transport == server.transport)
            }
        }

        @Test func unsandboxedNeedsConfirmation() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.add"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.unsandboxed") }
                try reveal(w, "settings.mcp.editor.unsandboxed")
                try w.click(w.element(identifier: "settings.mcp.editor.unsandboxed"))
                try await w.runUntil { w.presentedAlert != nil }
                let alert = try #require(w.presentedAlert)
                #expect(alert.title == "This server will run with your full access. Run it without the sandbox?")
                #expect(alert.buttons.map(\.title).contains("Run without the sandbox"))
                #expect(!has(w, id: "settings.mcp.editor.unsandboxedBadge"), "not until the user confirms")
                try w.respondToAlert(button: "Cancel")
                #expect(w.presentedAlert == nil)
                #expect(!has(w, id: "settings.mcp.editor.unsandboxedBadge"), "Cancel leaves the server sandboxed")
                try w.click(w.element(identifier: "settings.mcp.editor.unsandboxed"))
                try await w.runUntil { w.presentedAlert != nil }
                try w.respondToAlert(button: "Run without the sandbox")
                try await w.runUntil { has(w, id: "settings.mcp.editor.unsandboxedBadge") }
            }
        }

        /// The sandbox is for local programs only, and switching the kind there and back keeps its values.
        @Test func aWebAddressHasNoSandbox() async throws {
            try await withFixture(withModels: false) { f in
                var server = quiet("docs")
                server.sandbox = MCPSandbox(network: false, readable: ["/tmp/r"])
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.row.docs.edit"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.network") }
                try w.click(w.element(label: "Web address"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.url") }
                for id in ["network", "readable.add", "writable.add", "unsandboxed", "readable.remove.0"] {
                    #expect(!has(w, id: "settings.mcp.editor.\(id)"), "\(id)")
                }
                try w.click(w.element(label: "Local program"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.readable.remove.0") }
                try type(w, "https://example.com/mcp", into: "settings.mcp.editor.command")
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.save") }
                let saved = try #require(f.app.mcpSettings.servers.first)
                #expect(saved.sandbox.network == false && saved.sandbox.readable == ["/tmp/r"])
            }
        }

        @Test func aWebServerIsNeverShownAsUnsandboxed() async throws {
            try await withFixture(withModels: false) { f in
                let web = MCPServerConfig(name: "docs", transport: .http(MCPHTTP(url: "https://example.com/mcp")), enabled: false,
                                          sandbox: MCPSandbox(unsandboxed: true))
                var local = quiet("files")
                local.sandbox = MCPSandbox(unsandboxed: true)
                f.app.updateMCP { $0.servers = [web, local] }
                await f.app.flushMCP()
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.row.files.unsandboxed") }
                #expect(!has(w, id: "settings.mcp.row.docs.unsandboxed"))
            }
        }

        @Test func theFoundSheetOpensWithoutAFocusedTimeout() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                for _ in 0..<10 { w.tick(); try await Task.sleep(for: .milliseconds(10)) }
                #expect(try !w.element(identifier: "settings.mcp.editor.timeout").isFocused)
                try w.click(w.element(identifier: "settings.mcp.editor.timeout"))
                w.tick()
                #expect(try w.element(identifier: "settings.mcp.editor.timeout").isFocused)
            }
        }

        @Test func httpWarningOnlyForOtherHosts() {
            let warn = MCPServerEditor.warnsAboutHTTP
            #expect(warn("http://example.com/mcp"))
            #expect(warn("http://192.168.1.4:8080"))
            #expect(!warn("https://example.com/mcp"))
            #expect(!warn("http://localhost:3000/mcp"))
            #expect(!warn("http://127.0.0.1:3000"))
            #expect(!warn("http://[::1]:3000/mcp"))
            #expect(!warn("http://printer.local/mcp"))
            #expect(!warn(""))
        }

        @Test func pasteInvalidJSONShowsError() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.paste"))
                try await w.runUntil { has(w, id: "settings.mcp.paste.text") }
                try type(w, "not json", into: "settings.mcp.paste.text")
                try w.click(w.element(identifier: "settings.mcp.paste.add"))
                try await w.runUntil { has(w, id: "settings.mcp.paste.error") }
                #expect(f.app.mcpSettings.servers.isEmpty)
            }
        }

        @Test func pasteValidJSONAddsServer() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.paste"))
                try await w.runUntil { has(w, id: "settings.mcp.paste.text") }
                try type(w, "{\"mcpServers\": {\"Docs Server\": {\"url\": \"https://example.com/mcp\", \"headers\": {\"Authorization\": \"Bearer abc\"}}}}",
                         into: "settings.mcp.paste.text")
                try w.click(w.element(identifier: "settings.mcp.paste.add"))
                try await w.runUntil { has(w, id: "settings.mcp.row.docs-server") }
                let server = try #require(f.app.mcpSettings.servers.first)
                let account = MCPSecrets.account(server: server.id, kind: "header", key: "Authorization")
                #expect(f.secrets.value(for: account) == "Bearer abc")
                await f.app.flushSaves()
                #expect(try !String(contentsOf: mcpFile(f), encoding: .utf8).contains("Bearer abc"))
            }
        }

        @Test func markSafeWritesConfig() async throws {
            try await withFixture(withModels: false) { f in
                let server = quiet("files")
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                let cacheFolder = f.root.appendingPathComponent("data/MCP/files", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
                let cache = MCPToolCache(instructions: nil, tools: ["echo", "add"].map {
                    MCPToolDescriptor(name: $0, description: "d", inputSchema: .object(["type": .string("object")]))
                })
                try JSONEncoder().encode(cache).write(to: cacheFolder.appendingPathComponent("tools.json"))
                await f.app.mcp.preloadCaches()
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.row.files.edit"))
                try await w.runUntil { has(w, id: "settings.mcp.tool.echo.safe") }
                #expect(has(w, id: "settings.mcp.tool.add.safe"))
                try reveal(w, "settings.mcp.tool.echo.safe")
                try w.click(w.element(identifier: "settings.mcp.tool.echo.safe"))
                try reveal(w, "settings.mcp.tool.add.enabled")
                try w.click(w.element(identifier: "settings.mcp.tool.add.enabled"))
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.save") }
                let stored = try await storedSettings(f)
                #expect(stored.servers.first?.safeTools == ["echo"])
                #expect(stored.servers.first?.disabledTools == ["add"])
            }
        }

        @Test func renameMovesRulesAndFolder() async throws {
            try await withFixture(withModels: false) { f in
                let server = quiet("old")
                f.app.updateMCP { $0.servers = [server] }
                f.app.updatePermissions {
                    $0.rules["mcp:old"] = .ask
                    $0.rules["mcp:old/echo"] = .always
                    $0.rules["mcp:other/echo"] = .never
                }
                let data = f.root.appendingPathComponent("data")
                let folder = data.appendingPathComponent("MCP/old", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try "x".write(to: folder.appendingPathComponent("tools.json"), atomically: true, encoding: .utf8)
                var draft = MCPServerDraft(server, rules: f.app.permissionSettings.rules, secrets: f.secrets)
                draft.name = "New Name"
                #expect(await MCPServerEditor.save(draft, into: f.app) == nil)
                #expect(f.app.mcpSettings.servers.map(\.name) == ["new-name"])
                #expect(f.app.permissionSettings.rules["mcp:new-name"] == .ask)
                #expect(f.app.permissionSettings.rules["mcp:new-name/echo"] == .always)
                #expect(f.app.permissionSettings.rules["mcp:old"] == nil)
                #expect(f.app.permissionSettings.rules["mcp:old/echo"] == nil)
                #expect(f.app.permissionSettings.rules["mcp:other/echo"] == .never)
                #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("MCP/new-name/tools.json").path))
                #expect(!FileManager.default.fileExists(atPath: folder.path))
            }
        }

        @Test func removeClearsSecretsRulesAndFolder() async throws {
            try await withFixture(withModels: false) { f in
                var server = quiet("gone")
                let account = MCPSecrets.account(server: server.id, kind: "header", key: "Authorization")
                server.transport = .http(MCPHTTP(url: "https://example.com/mcp", headers: ["Authorization": .secret(account: account)]))
                try f.secrets.set("token", for: account)
                f.app.updateMCP { $0.servers = [server] }
                f.app.updatePermissions { $0.rules["mcp:gone"] = .never; $0.rules["mcp:gone/x"] = .always; $0.rules["run_shell"] = .always }
                let folder = f.root.appendingPathComponent("data/MCP/gone", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.row.gone.remove") }
                try w.click(w.element(identifier: "settings.mcp.row.gone.remove"))
                try await w.runUntil { w.presentedAlert != nil }
                let alert = try #require(w.presentedAlert)
                #expect(alert.title == "Remove gone?")
                #expect(alert.message == "Its settings, stored tokens and cached files are deleted.")
                #expect(alert.buttons.map(\.title) == ["Remove", "Cancel"])
                #expect(alert.buttons.first?.isDestructive == true)
                try w.respondToAlert(button: "Cancel")
                #expect(w.presentedAlert == nil)
                #expect(f.app.mcpSettings.servers.map(\.name) == ["gone"], "Cancel keeps the server")
                #expect(f.secrets.value(for: account) == "token")
                try w.click(w.element(identifier: "settings.mcp.row.gone.remove"))
                try await w.runUntil { w.presentedAlert != nil }
                try w.respondToAlert(button: "Remove")
                try await w.runUntil { has(w, id: "settings.mcp.empty") }
                #expect(f.secrets.value(for: account) == nil)
                #expect(!FileManager.default.fileExists(atPath: folder.path))
                #expect(f.app.permissionSettings.rules == ["run_shell": .always])
                #expect(try await storedSettings(f).servers.isEmpty)
                // The folder went to a trash folder that is deleted in the background.
                let mcp = f.root.appendingPathComponent("data/MCP", isDirectory: true)
                #expect(await waitUntil {
                    ((try? FileManager.default.contentsOfDirectory(atPath: mcp.path)) ?? []).allSatisfy { !$0.hasPrefix(".trash-") }
                })
            }
        }

        /// A new value for a secret reaches a running server: the save restarts it.
        @Test func secretEditReachesTheRunningServer() async throws {
            try await withFixture(withModels: false) { f in
                var server = MCPServerConfig(name: "keyed", transport: .stdio(MCPStdio(
                    command: try MCPServerManagerTests.fakePath(), arguments: ["--env-echo", "TOKEN", "--tag", "settings-suite"])),
                    sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 30)
                let account = MCPSecrets.account(server: server.id, kind: "env", key: "TOKEN")
                guard case .stdio(var stdio) = server.transport else { return }
                stdio.environment = ["TOKEN": .secret(account: account)]
                server.transport = .stdio(stdio)
                try f.secrets.set("old", for: account)
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                #expect(await waitUntil { f.app.mcp.status[server.id] == .connected(tools: 3) })
                let handle = MCPServerManagerTests.handle(server)
                let before = try await f.app.mcp.call(handle, arguments: ["text": .string("x")])
                #expect(before.content.contains(.text("TOKEN=old")))
                var draft = MCPServerDraft(server, rules: [:], secrets: f.secrets)
                #expect(draft.environment.first?.account == account)
                draft.environment[0].value = "new"
                #expect(await MCPServerEditor.save(draft, into: f.app) == nil)
                let after = try await f.app.mcp.call(handle, arguments: ["text": .string("x")])
                #expect(after.content.contains(.text("TOKEN=new")))
            }
        }

        /// Server entries this version can't read are counted in the tab (they stay in `mcp.json`).
        @Test func unreadableEntriesAreCounted() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await openMCPTab(f)
                #expect(!has(w, id: "settings.mcp.unreadable"))
                f.app.updateMCP { $0.unreadable = [.object(["name": .string("x")]), .object(["name": .string("y")])] }
                try await w.runUntil { has(w, id: "settings.mcp.unreadable") }
                let element = try w.element(identifier: "settings.mcp.unreadable")
                #expect((element.value ?? element.label) == "2 entries this version can't read")
                #expect(MCPSettingsView.unreadableText(1) == "1 entry this version can't read")
            }
        }

        @Test func masterSwitchStopsServers() async throws {
            try await withFixture(withModels: false) { f in
                var server = MCPServerConfig(name: "fake", transport: .stdio(MCPStdio(
                    command: try MCPServerManagerTests.fakePath(), arguments: ["--tag", "settings-suite"])),
                    sandbox: MCPSandbox(unsandboxed: true))
                server.timeoutSeconds = 30
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                // Adding a server lists its tools without anything else asking.
                #expect(await waitUntil { f.app.mcp.status[server.id] == .connected(tools: 3) })
                let w = try await openMCPTab(f)
                try await w.runUntil { status(w, "fake") == "Connected" }
                #expect(!f.app.mcp.tools().isEmpty)
                try w.click(w.element(identifier: "settings.mcp.enabled"))
                await f.app.flushMCP()
                #expect(f.app.mcpSettings.enabled == false)
                #expect(f.app.mcp.tools().isEmpty)
                #expect(await waitUntil { f.app.mcp.status[server.id] == .notStarted })
                try await w.runUntil { status(w, "fake") == "Off" }
                #expect(try await storedSettings(f).enabled == false)
            }
        }

        // MARK: - Fix round 1

        @Test func renderingReadsNoSecrets() async throws {
            try await withFixture(withModels: false) { f in
                var server = quiet("api")
                let account = MCPSecrets.account(server: server.id, kind: "env", key: "TOKEN")
                server.transport = .stdio(MCPStdio(command: "/nonexistent/mcp", environment: ["TOKEN": .secret(account: account)]))
                try f.secrets.set("keep-me", for: account)
                f.app.updateMCP { $0.servers = [server] }
                let w = try await openMCPTab(f)
                try w.click(w.element(identifier: "settings.mcp.row.api.edit"))
                try await w.runUntil { has(w, id: "settings.mcp.editor.env.0.value") }
                f.secrets.resetCounts()
                try type(w, "abc", into: "settings.mcp.editor.name")
                try type(w, "def", into: "settings.mcp.editor.command")
                w.tick()
                w.tick()
                #expect(f.secrets.valueReads == 0, "no secret is read back while the editor draws")
                #expect(f.secrets.presenceChecks == 0, "the draft remembers what the store held")
                #expect(!has(w, id: "settings.mcp.editor.env.0.needs"))
            }
        }

        @Test func importRetryAddsNothingTwice() async throws {
            try await withFixture(withModels: false) { f in
                func imported(_ name: String, secret: String) -> MCPImportedServer {
                    let id = UUID()
                    let account = MCPSecrets.account(server: id, kind: "env", key: "API_KEY")
                    let config = MCPServerConfig(id: id, name: name, transport: .stdio(MCPStdio(
                        command: "/nonexistent/mcp", environment: ["API_KEY": .secret(account: account)])), enabled: false)
                    return MCPImportedServer(config: config, secrets: [account: secret])
                }
                let good = imported("good", secret: "one"), bad = imported("bad", secret: "two")
                f.secrets.refuse([bad.config.id.uuidString])
                let first = f.app.addImportedMCPServers([good, bad])
                #expect(first.added == [good.config.id])
                #expect(first.failure != nil)
                #expect(f.app.mcpSettings.servers.map(\.name) == ["good"])
                f.secrets.refuse([])
                let retry = f.app.addImportedMCPServers([good, bad])   // the sheet's unchecked rows would leave `good` out; the model also skips it
                #expect(retry.added == [bad.config.id])
                #expect(retry.failure == nil)
                #expect(f.app.mcpSettings.servers.map(\.name) == ["good", "bad"])
                #expect(Set(f.app.mcpSettings.servers.map(\.id)).count == 2)
            }
        }

        @Test func failedSecretRollsBackWhatThisSaveWrote() async throws {
            try await withFixture(withModels: false) { f in
                var draft = MCPServerDraft()
                draft.name = "api"
                draft.command = "/nonexistent/mcp"
                draft.environment = [MCPDraftRow(key: "AAA", value: "1", secret: true),
                                     MCPDraftRow(key: "BBB", value: "2", secret: true)]
                f.secrets.refuse(["/env/BBB"])
                let message = await MCPServerEditor.save(draft, into: f.app)
                #expect(message != nil)
                #expect(f.secrets.value(for: MCPSecrets.account(server: draft.id, kind: "env", key: "AAA")) == nil)
                #expect(f.app.mcpSettings.servers.isEmpty)
            }
        }

        @Test func renamingARunningServerLeavesNoOldFolder() async throws {
            try await withFixture(withModels: false) { f in
                let server = MCPServerConfig(name: "before", transport: .stdio(MCPStdio(
                    command: try MCPServerManagerTests.fakePath(), arguments: ["--tag", "settings-suite"])),
                    sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 30)
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                #expect(await waitUntil { f.app.mcp.status[server.id] == .connected(tools: 3) })
                let data = f.root.appendingPathComponent("data/MCP", isDirectory: true)
                #expect(await waitUntil { FileManager.default.fileExists(atPath: data.appendingPathComponent("before/tools.json").path) })
                var draft = MCPServerDraft(server, rules: [:], secrets: f.secrets)
                draft.name = "after"
                #expect(await MCPServerEditor.save(draft, into: f.app) == nil)
                try await Task.sleep(for: .milliseconds(400))
                #expect(!FileManager.default.fileExists(atPath: data.appendingPathComponent("before").path))
                #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("after/tools.json").path))
                #expect(f.app.mcpSettings.servers.map(\.name) == ["after"])
            }
        }

        @Test func editBeforeLoadKeepsStoredServers() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updateMCP { $0.servers = [self.quiet("kept")] }
                await f.app.flushMCP()
                let again = f.relaunch()   // `mcp.json` is read behind; this edit comes first
                again.updateMCP { $0.alwaysLookUp = true }
                await again.flushMCP()
                let stored = try await storedSettings(f)
                #expect(stored.servers.map(\.name) == ["kept"], "the saved servers survive an early edit")
                #expect(stored.alwaysLookUp == true)
                #expect(again.mcpSettings == stored)
            }
        }

        // MARK: - Found on this Mac

        /// Fake values only: Claude Code's file in the temp home holds `sketch`, Cursor's holds `sketch` and `github`.
        private func foundFixtures(_ f: AppFixture, sketchArgs: [String] = ["--fake"]) async throws {
            let claude: [String: Any] = ["mcpServers": ["sketch": ["command": "/nonexistent/sketch", "args": sketchArgs,
                                                                   "env": ["FAKE_KEY": "fake-value-1"]]]]
            try JSONSerialization.data(withJSONObject: claude).write(to: f.root.appendingPathComponent(".claude.json"))
            await f.app.prepareMCP()
            await f.app.refreshFoundServers()
        }

        private func text(_ w: TestWindow, _ id: String) -> String? {
            guard let element = try? w.element(identifier: id) else { return nil }
            return element.value ?? element.label
        }

        private func openDetails(_ w: TestWindow, _ name: String) async throws {
            try w.click(w.element(identifier: "settings.mcp.found.\(name).details"))
            try await w.runUntil { has(w, id: "settings.mcp.found.copy") }
        }

        @Test func foundSectionListsByNameOnly() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch") }
                #expect(has(w, id: "settings.mcp.found"))
                #expect(try w.element(identifier: "settings.mcp.found.sketch").label == "sketch")
                #expect(try w.elements(where: { ($0.value ?? $0.label ?? "").contains("Claude Code") }).isEmpty)
                #expect(try w.elements(where: { ($0.value ?? $0.label ?? "").contains("fake") }).isEmpty, "no connection detail in the list")
                #expect(f.app.mcpSettings.found.first?.enabled == false)
            }
        }

        @Test func toggleEnablesFound() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch") }
                try w.click(w.element(identifier: "settings.mcp.found.sketch"))
                try await w.runUntil { f.app.mcpSettings.found.first?.enabled == true }
                try w.click(w.element(identifier: "settings.mcp.found.sketch"))
                try await w.runUntil { f.app.mcpSettings.found.first?.enabled == false }
            }
        }

        @Test func detailsShowSourceLine() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                #expect(text(w, "settings.mcp.found.source") == "Set up in Claude Code. Change its command or keys there.")
            }
        }

        @Test func connectionReadOnlyInFoundMode() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                for id in ["command", "arguments", "url", "name", "workdir", "kind", "env.add", "header.add", "env.0.key"] {
                    #expect(!has(w, id: "settings.mcp.editor.\(id)"), "\(id) must not be editable")
                }
                #expect(try w.elements(where: { ($0.value ?? $0.label ?? "").contains("/nonexistent/sketch") }).isEmpty)
                #expect(try w.elements(where: { ($0.value ?? $0.label ?? "").contains("fake-value-1") }).isEmpty)
                #expect(has(w, id: "settings.mcp.editor.outside"))
                #expect(has(w, id: "settings.mcp.editor.timeout"))
            }
        }

        @Test func sandboxEditSavedToEntry() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                try w.click(w.element(identifier: "settings.mcp.editor.network"))
                try w.click(w.element(identifier: "settings.mcp.editor.outside"))
                try w.typeText("45", into: w.element(identifier: "settings.mcp.editor.timeout"))
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.save") }
                let entry = try #require(f.app.mcpSettings.found.first)
                #expect(entry.sandbox.network == false)
                #expect(entry.outsideContent == false)
                #expect(entry.timeoutSeconds != 120)
                #expect(entry.enabled == false)
                #expect(f.app.mcpSettings.servers.isEmpty)
                let stored = try await storedSettings(f)
                #expect(stored.found.first?.sandbox.network == false)
                #expect(try !String(contentsOf: mcpFile(f), encoding: .utf8).contains("fake-value-1"))
            }
        }

        @Test func makeCopyAddsOwnServer() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                try w.click(w.element(identifier: "settings.mcp.found.copy"))
                try await w.runUntil { has(w, id: "settings.mcp.row.sketch") }
                #expect(f.app.mcpSettings.servers.map(\.name) == ["sketch"])
                #expect(!has(w, id: "settings.mcp.editor.save"), "the sheet closes")
            }
        }

        @Test func keptReferencesNoteReplacesSaveAndCancelWithDone() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f, sketchArgs: ["--token", "${SKETCH_TOKEN}"])
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.details") }
                try await openDetails(w, "sketch")
                try w.click(w.element(identifier: "settings.mcp.found.copy"))
                try await w.runUntil { has(w, id: "settings.mcp.found.copyNote") }
                let entryBefore = try #require(f.app.mcpSettings.found.first)   // already hidden by the copy
                #expect(text(w, "settings.mcp.found.copyNote") == AppModel.copyKeptReferencesNote)
                #expect(!has(w, id: "settings.mcp.editor.save"))
                #expect(!has(w, id: "settings.mcp.editor.cancel"))
                try w.click(w.element(identifier: "settings.mcp.editor.done"))
                try await w.runUntil { !has(w, id: "settings.mcp.editor.done") }
                #expect(f.app.mcpSettings.servers.map(\.name) == ["sketch"])
                #expect(f.app.mcpSettings.found.first == entryBefore)
            }
        }

        @Test func importButtonGone() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch") }
                #expect(!has(w, id: "settings.mcp.import"))
                #expect(has(w, id: "settings.mcp.add"))
                #expect(has(w, id: "settings.mcp.paste"))
            }
        }

        @Test func findSwitchOffHidesSection() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found") }
                try w.click(w.element(identifier: "settings.mcp.findInOtherApps"))
                try await w.runUntil { !has(w, id: "settings.mcp.found") }
                #expect(!has(w, id: "settings.mcp.found.sketch"))
                #expect(has(w, id: "settings.mcp.findInOtherApps"), "the switch stays")
                #expect(f.app.mcpSettings.findInOtherApps == false)
                try w.click(w.element(identifier: "settings.mcp.findInOtherApps"))
                try await w.runUntil { has(w, id: "settings.mcp.found") }
            }
        }

        @Test func problemShownAndEnableStillAllowed() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f, sketchArgs: ["${NOT_SET_ANYWHERE}"])
                let id = try #require(f.app.foundServers.first?.id)
                f.app.setFoundEnabled(id, true)
                await f.app.refreshFoundServers()
                let w = try await openMCPTab(f)
                try await w.runUntil { has(w, id: "settings.mcp.found.sketch.problem") }
                #expect(text(w, "settings.mcp.found.sketch.problem")?.contains("NOT_SET_ANYWHERE") == true)
                try w.click(w.element(identifier: "settings.mcp.found.sketch"))
                try await w.runUntil { f.app.mcpSettings.found.first?.enabled == false }
            }
        }

        @Test func takenNamesBlockOwnServerNamedLikeFound() async throws {
            try await withFixture(withModels: false) { f in
                try await foundFixtures(f)
                var draft = MCPServerDraft()
                draft.name = "sketch"
                draft.command = "/nonexistent/mcp"
                _ = await MCPServerEditor.save(draft, into: f.app)
                let names = f.app.mcpSettings.servers.map(\.name)
                #expect(names.count == 1)
                #expect(names != ["sketch"], "a found server keeps its name")
                #expect(f.app.mcpSettings.found.first?.name == "sketch")
            }
        }
    }
}
