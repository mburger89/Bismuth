@testable import BismuthAgents
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A store that has a key and won't hand it out, as a Keychain that refuses the read.
private final class UnreadableStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var writes: Int { lock.withLock { count } }
    func value(for account: String) -> String? { nil }
    func set(_ value: String, for account: String) throws { lock.withLock { count += 1 } }
    func remove(_ account: String) throws {}
    func contains(_ account: String) -> Bool { true }
}

/// Limits, the new key, the copy ticks, the switch rows and the typed fields of the Settings pages.
extension ProcessSuites {
    @Suite(.serialized) @MainActor struct SettingsReviewTests {
        @MainActor private final class WindowBox { var window: TestWindow? }

        /// The Settings window with `tab` open. Its Esc shortcut closes it, as in the app.
        private func open(_ tab: String, _ f: AppFixture) async throws -> TestWindow {
            let box = WindowBox()
            let w = try TestWindow(size: Size(width: Pixels(840), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: { box.window?.close() }, gone: {}))
            }
            box.window = w
            w.tick()
            w.tick()
            try await w.runUntil { has(w, "settings.tab.\(tab)") }
            try w.click(w.element(identifier: "settings.tab.\(tab)"))
            w.tick()
            w.tick()
            return w
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func says(_ w: TestWindow, _ id: String) -> String? {
            let element = try? w.element(identifier: id)
            return element?.value ?? element?.label
        }

        private func label(_ w: TestWindow, _ id: String) -> String? { (try? w.element(identifier: id))?.label }

        private func settle(_ w: TestWindow, seconds: Double = 0.5) async throws {
            for _ in 0..<Int(seconds * 20) { w.tick(); try await Task.sleep(for: .milliseconds(50)) }
        }

        private func returnTo(_ w: TestWindow) {
            w.setControlActiveState(.inactive)
            w.tick()
            w.setControlActiveState(.key)
            w.tick()
        }

        // MARK: - Limits

        /// The requests for limits a stand-in `codex` was sent.
        private func asked(_ f: AppFixture) -> Int {
            let log = f.root.appendingPathComponent("codex-read")
            return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.contains("account/rateLimits/read") }.count
        }

        @Test func switchingOnAsksCodex() async throws {
            try await withFixture(withModels: false) { f in
                _ = try installCodex(f)
                let w = try await open("agents", f)
                // The page's own first look is over before the switch.
                try await settle(w)
                try w.click(w.element(identifier: "settings.agents.enabled"))
                try await w.runUntil { asked(f) == 1 && f.app.agentLimitsChecked[.codex] != nil }
            }
        }

        @Test func switchingOnAsksClaude() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try FakeClaude(f)
                let w = try await open("agents", f)
                try await settle(w)
                try w.click(w.element(identifier: "settings.agents.enabled"))
                try await w.runUntil { claude.checks.count == 1 && f.app.agentLimitsChecked[.claude] != nil }
            }
        }

        @Test func returningToTheWindowAsksWhenTheFiguresAreOld() async throws {
            try await withFixture(withModels: false) { f in
                _ = try installCodex(f)
                f.app.setAgentsOn(true)
                let w = try await open("agents", f)
                try await w.runUntil { asked(f) == 1 && !f.app.isCheckingCodexLimits }
                returnTo(w)
                try await settle(w)
                #expect(asked(f) == 1)
                f.app.noteLimits(AgentLimitsReport([], full: true), of: .codex, at: Date().addingTimeInterval(-400))
                returnTo(w)
                try await w.runUntil { asked(f) == 2 }
            }
        }

        @Test func aFailedCodexCheckWaitsBeforeAskingAgain() async throws {
            try await withFixture(withModels: false) { f in
                _ = try installCodex(f)
                let runs = f.root.appendingPathComponent("codex-runs")
                let script = "#!/bin/sh\n[ \"$*\" = 'login status' ] && exit 0\necho x >> '\(runs.path)'\nexit 1\n"
                try script.write(to: f.root.appendingPathComponent("agent-bin/codex"), atomically: true, encoding: .utf8)
                @MainActor func tries() -> Int { ((try? String(contentsOf: runs, encoding: .utf8)) ?? "").count }
                f.app.setAgentsOn(true)
                let w = try await open("agents", f)
                try await w.runUntil {
                    says(w, "settings.agents.codex.limits.note")?.hasPrefix("Couldn\u{2019}t check") == true
                }
                let first = tries()
                #expect(first > 0 && !f.app.limitsAreStale(.codex))
                #expect(f.app.limitsAreStale(.codex, now: Date().addingTimeInterval(301)))
                returnTo(w)
                try await settle(w)
                try w.click(w.element(identifier: "settings.tab.models"))
                w.tick()
                try w.click(w.element(identifier: "settings.tab.agents"))
                try await settle(w)
                #expect(tries() == first)
                #expect(says(w, "settings.agents.codex.limits.note")?.hasPrefix("Couldn\u{2019}t check") == true)
            }
        }

        @Test func beforeAnythingWasAskedNothingSaysNoneWereReported() {
            let note = AgentsSettingsView.limitsNote(.codex, hasRows: false, checked: nil, reported: nil,
                                                     hasReported: false, checking: false, failed: false)
            #expect(note == nil)
            // Claude can be asked, and has not been yet.
            let claude = AgentsSettingsView.limitsNote(.claude, hasRows: false, checked: nil, reported: nil,
                                                       hasReported: false, checking: false, failed: false, willAsk: true)
            #expect(claude == nil)
        }

        // MARK: - The new key

        private func serveKeyRow(_ f: AppFixture) async throws -> TestWindow {
            f.app.updateServe { $0.enabled = true; $0.requireKey = true }
            await f.app.flushServe()
            let w = try await open("serve", f)
            try await w.runUntil { has(w, "serve.key.copy") }
            return w
        }

        private func stopServing(_ f: AppFixture) async {
            f.app.updateServe { $0.enabled = false }
            await f.app.flushServe()
        }

        @Test func aNewKeyIsAskedForFirst() async throws {
            try await withFixture { f in
                let w = try await serveKeyRow(f)
                let old = try #require(f.app.serveKey())
                try w.click(w.element(identifier: "serve.key.regenerate"))
                try await w.runUntil { w.presentedAlert != nil }
                let alert = try #require(w.presentedAlert)
                #expect(alert.message == "Apps using the old key stop working.")
                #expect(alert.buttons.map(\.title) == ["Make a new key", "Cancel"])
                #expect(f.app.serveKey() == old)
                try w.respondToAlert(button: "Cancel")
                w.tick()
                #expect(f.app.serveKey() == old)
                try w.click(w.element(identifier: "serve.key.regenerate"))
                try await w.runUntil { w.presentedAlert != nil }
                try w.respondToAlert(button: "Make a new key")
                try await w.runUntil { f.app.serveKey() != old }
                await stopServing(f)
            }
        }

        @Test func aMissingKeyIsMadeWithoutAQuestion() async throws {
            try await withFixture { f in
                let w = try await serveKeyRow(f)
                try f.serveSecrets.remove(AppModel.serveKeyAccount)
                #expect(f.app.serveKey() == nil)
                try w.click(w.element(identifier: "serve.key.regenerate"))
                try await w.runUntil { f.app.serveKey() != nil }
                #expect(w.presentedAlert == nil)
                await stopServing(f)
            }
        }

        @Test func aSettingsSaveThatFailsSaysWhatItWas() async throws {
            try await withFixture { f in
                let file = BismuthPaths.serveFile(environment: ["BISMUTH_DATA_DIR": f.app.dataDirectory.path])
                await f.app.flushServe()
                // A folder in the file's place can't be written over.
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.createDirectory(at: file.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
                f.app.updateServe { $0.port = 12_346 }
                await f.app.flushServe()
                #expect(f.app.serveSaveError?.hasPrefix("Couldn\u{2019}t save these settings: ") == true, "\(f.app.serveSaveError ?? "nil")")
            }
        }

        // MARK: - The copy ticks

        @Test func theKeysTickGoesWithANewKeyAndTheAddresssWithANewPort() async throws {
            try await withFixture { f in
                let w = try await serveKeyRow(f)
                try w.click(w.element(identifier: "serve.key.copy"))
                try await w.runUntil { label(w, "serve.key.copy") == "Copied" }
                try w.click(w.element(identifier: "serve.key.regenerate"))
                try await w.runUntil { w.presentedAlert != nil }
                try w.respondToAlert(button: "Make a new key")
                w.tick()
                w.tick()
                #expect(label(w, "serve.key.copy") == "Copy the key")
                try w.click(w.element(identifier: "serve.url.copy"))
                try await w.runUntil { label(w, "serve.url.copy") == "Copied" }
                f.app.updateServe { $0.port = 12345 }
                await f.app.flushServe()
                w.tick()
                w.tick()
                #expect(label(w, "serve.url.copy") == "Copy the address")
                await stopServing(f)
            }
        }

        @Test func aServeTickLastsTwoSeconds() async throws {
            try await withFixture { f in
                let w = try await serveKeyRow(f)
                for id in ["serve.snippet.codex", "serve.snippet.opencode", "serve.url.copy"] {
                    try w.click(w.element(identifier: id))
                    try await w.runUntil { label(w, id) == "Copied" }
                }
                try await w.runUntil { label(w, "serve.url.copy") == "Copy the address" }
                await stopServing(f)
            }
        }

        private func pairingCard(_ f: AppFixture) async throws -> TestWindow {
            let dir = f.root.appendingPathComponent("phone-review", isDirectory: true)
            let secrets = MemorySecretStore()
            f.app.phoneHost = PhoneHost(
                app: f.app, settingsFile: dir.appendingPathComponent("phone-settings.json"),
                phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets), secrets: secrets,
                addresses: { ["100.100.1.2"] }, pollEvery: .seconds(60),
                makeListener: { _ in TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true) },
                attach: { try $0.start { $0.close() } }, magicDNS: { "" }, macName: { "Test Mac" })
            let w = try await open("phone", f)
            try w.click(w.element(identifier: "phone.enabled"))
            try await w.runUntil { has(w, "phone.pair") }
            try w.click(w.element(identifier: "phone.pair"))
            try await w.runUntil { has(w, "phone.copyLink") }
            return w
        }

        @Test func thePhoneLinksTickGoesAndPairingEndsWithDone() async throws {
            try await withFixture { f in
                let w = try await pairingCard(f)
                #expect(label(w, "phone.pairDone") == "Done")
                let copy = try #require(label(w, "phone.copyLink"))
                try w.click(w.element(identifier: "phone.copyLink"))
                try await w.runUntil { label(w, "phone.copyLink") == "Copied" }
                try w.click(w.element(identifier: "phone.newCode"))
                w.tick()
                #expect(label(w, "phone.copyLink") == copy)
                try w.click(w.element(identifier: "phone.copyLink"))
                try await w.runUntil { label(w, "phone.copyLink") == "Copied" }
                try await w.runUntil { label(w, "phone.copyLink") == copy }
                f.app.phoneHost.setEnabled(false)
            }
        }

        // MARK: - Switch rows

        private func clickTitle(_ w: TestWindow, _ title: String) throws {
            let texts = try w.elements { $0.role == .staticText && ($0.value == title || $0.label == title) }
            try w.click(try #require(texts.first, "\(title)"))
            w.tick()
            w.tick()
        }

        @Test func aClickOnAServersOrToolsNameFlipsIt() async throws {
            try await withFixture(withModels: false) { f in
                let server = MCPServerConfig(name: "files", transport: .stdio(MCPStdio(command: "/nonexistent/mcp")), enabled: false)
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                let cacheFolder = f.root.appendingPathComponent("data/MCP/files", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
                let cache = MCPToolCache(instructions: nil, tools: [
                    MCPToolDescriptor(name: "echo", description: "d", inputSchema: .object(["type": .string("object")])),
                ])
                try JSONEncoder().encode(cache).write(to: cacheFolder.appendingPathComponent("tools.json"))
                await f.app.mcp.preloadCaches()
                let w = try await open("mcp", f)
                try await w.runUntil { has(w, "settings.mcp.row.files.enabled") }
                try clickTitle(w, "files")
                try await w.runUntil { f.app.mcpSettings.servers.first?.enabled == true }
                try w.click(w.element(identifier: "settings.mcp.row.files.edit"))
                try await w.runUntil { has(w, "settings.mcp.tool.echo.enabled") }
                for _ in 0..<40 {
                    let toggle = try w.element(identifier: "settings.mcp.tool.echo.enabled")
                    if toggle.visibleFrame.size.height == toggle.frame.size.height { break }
                    try w.scroll(w.element(identifier: "settings.mcp.editor.scroll"), byDeltaX: 0, deltaY: -80)
                    w.tick()
                }
                #expect(try w.element(identifier: "settings.mcp.tool.echo.enabled").value == "1")
                try clickTitle(w, "echo")
                #expect(try w.element(identifier: "settings.mcp.tool.echo.enabled").value == "0")
            }
        }

        /// The colours of the letters on the line of the switch `id`, left of it.
        private func titleInks(_ w: TestWindow, _ id: String) throws -> Set<String> {
            w.setScaleFactor(1)
            w.tick()
            let toggle = try w.element(identifier: id).frame
            return Set(w.allGlyphs.filter {
                let y = $0.bounds.origin.y, x = $0.bounds.origin.x
                return y >= toggle.origin.y.value - 4 && y < toggle.origin.y.value + toggle.size.height.value + 4
                    && x > 40 && x < 260
            }.map { String(format: "%.2f %.2f %.2f", $0.color.l, $0.color.s, $0.color.a) })
        }

        @Test func aDisabledSwitchDimsItsTitle() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await open("agents", f)
                let disabled = try titleInks(w, "settings.agents.webSearch")
                try w.click(w.element(identifier: "settings.agents.enabled"))
                try await w.runUntil { has(w, "settings.agents.claude.status") }
                let enabled = try titleInks(w, "settings.agents.webSearch")
                #expect(!disabled.isEmpty && disabled != enabled, "\(disabled) \(enabled)")
            }
        }

        // MARK: - Last points

        @Test func aQuitWithANewPortDoesNotStartTheServerAgain() async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                f.app.updateServe { $0.port = 12345 }
                await f.app.shutdown()
                await f.app.flushServe()
                #expect(f.app.serveHost == nil)
                let file = BismuthPaths.serveFile(environment: ["BISMUTH_DATA_DIR": f.root.appendingPathComponent("data").path])
                #expect(await ServeStore(file: file).load().port == 12345, "still saved")
            }
        }

        @Test func aKeyThatCannotBeReadIsStillAskedFor() async throws {
            try await withFixture { f in
                let data = f.root.appendingPathComponent("data")
                var settings = ServeSettings(enabled: true)
                settings.requireKey = true
                try await ServeStore(file: BismuthPaths.serveFile(environment: ["BISMUTH_DATA_DIR": data.path])).save(settings)
                let store = UnreadableStore()
                let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings,
                                   budget: AppFixture.budget, permissions: f.permissions, tools: nil, dataDirectory: data,
                                   toolHome: f.root, projectorsDirectory: f.root.appendingPathComponent("projectors"),
                                   secrets: f.secrets, serveSecrets: store)
                app.controlServerEnabled = false
                app.servePortOverride = 0
                await app.start()
                let w = try TestWindow(size: Size(width: Pixels(840), height: Pixels(1800))) {
                    settingsWindowElement(SettingsWindowRoot(app: app, close: {}, gone: {}))
                }
                w.tick()
                w.tick()
                try await w.runUntil { has(w, "settings.tab.serve") }
                try w.click(w.element(identifier: "settings.tab.serve"))
                try await w.runUntil { has(w, "serve.key.regenerate") }
                await app.flushServe()
                #expect(store.writes == 0, "starting to serve must not replace it either")
                #expect(app.serveHost == nil)
                let reason = "The key couldn\u{2019}t be read from the Keychain. Turn serving off and on to try again."
                w.tick()
                w.tick()
                #expect(says(w, "serve.saveError") == reason, "the reason stands alone")
                app.serveSaveError = nil
                #expect(w.setClipboard("kept"))
                try w.click(w.element(identifier: "serve.key.copy"))
                w.tick()
                w.tick()
                #expect(w.clipboardRepresentations.first.map { String(decoding: $0.bytes, as: UTF8.self) } == "kept")
                #expect(label(w, "serve.key.copy") == "Copy the key")
                #expect(says(w, "serve.saveError") == reason)
                try w.click(w.element(identifier: "serve.key.regenerate"))
                try await settle(w)
                #expect(w.presentedAlert != nil)
                #expect(store.writes == 0)
                await app.shutdown()
            }
        }

        @Test func aCheckThatFailedAfterGoodFiguresStillSaysSoOnALaterVisit() async throws {
            try await withFixture(withModels: false) { f in
                _ = try installCodex(f)
                f.app.setAgentsOn(true)
                let w = try await open("agents", f)
                try await w.runUntil { f.app.agentLimitsChecked[.codex] != nil && !f.app.isCheckingCodexLimits }
                let limit = AgentLimit(name: "5-hour limit", percent: 5, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
                f.app.noteLimits(AgentLimitsReport([limit], full: true), of: .codex, at: Date().addingTimeInterval(-400))
                try "#!/bin/sh\n[ \"$*\" = 'login status' ]\n"
                    .write(to: f.root.appendingPathComponent("agent-bin/codex"), atomically: true, encoding: .utf8)
                returnTo(w)
                let failed = "Couldn\u{2019}t check just now"
                try await w.runUntil { says(w, "settings.agents.codex.limits.state") == failed }
                try w.click(w.element(identifier: "settings.tab.models"))
                w.tick()
                try w.click(w.element(identifier: "settings.tab.agents"))
                try await settle(w)
                #expect(says(w, "settings.agents.codex.limits.state") == failed)
            }
        }

        // MARK: - Typed fields

        enum Closing: CaseIterable { case escape, closeButton }

        private func close(_ w: TestWindow, _ how: Closing) {
            switch how {
            case .escape: w.typeKey(.escape)
            case .closeButton: w.close()
            }
        }

        @Test(arguments: Closing.allCases) func aTypedPortIsSavedOnClosing(_ how: Closing) async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                let w = try await open("serve", f)
                try await w.runUntil { has(w, "serve.port") }
                try w.click(w.element(identifier: "serve.port"))
                w.tick()
                w.typeKey("a", modifierFlags: .command)
                w.typeText("12345")
                w.tick()
                close(w, how)
                await f.app.flushServe()
                #expect(f.app.serveSettings.port == 12345)
                await stopServing(f)
            }
        }

        @Test(arguments: Closing.allCases) func aTypedInvalidPortIsStillRefused(_ how: Closing) async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                let w = try await open("serve", f)
                try await w.runUntil { has(w, "serve.port") }
                try w.click(w.element(identifier: "serve.port"))
                w.tick()
                w.typeKey("a", modifierFlags: .command)
                w.typeText("80")
                w.tick()
                close(w, how)
                await f.app.flushServe()
                #expect(f.app.serveSettings.port == 11535)
                await stopServing(f)
            }
        }

        @Test(arguments: Closing.allCases) func typedPushIDsAreSavedOnClosing(_ how: Closing) async throws {
            try await withFixture { f in
                for (id, typed) in [("phone.apns.keyID", "KEY1234567"), ("phone.apns.teamID", "TEAM123456")] {
                    let w = try await pairingCard(f)
                    try w.click(w.element(identifier: id))
                    w.tick()
                    w.typeText(typed)
                    w.tick()
                    close(w, how)
                    let settings = f.app.phoneHost.settings
                    #expect((id.hasSuffix("keyID") ? settings.apnsKeyID : settings.apnsTeamID) == typed)
                    f.app.phoneHost.setEnabled(false)
                }
            }
        }
    }
}
