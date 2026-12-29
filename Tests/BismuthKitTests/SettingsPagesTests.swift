@testable import BismuthAgents
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The Settings frame: icon tabs, cards, and explanations as help text.
extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct SettingsPagesTests {
        private func window(_ f: AppFixture, width: Float = 840) throws -> TestWindow {
            let w = try TestWindow(size: Size(width: Pixels(width), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick()
            w.tick()
            return w
        }

        /// A `claude` that says it is signed in, and is never more than that.
        private static func installSignedInClaude(_ f: AppFixture) throws {
            let bin = f.root.appendingPathComponent("agent-bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let file = bin.appendingPathComponent("claude")
            try "#!/bin/sh\necho '{\"loggedIn\":true}'\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            let data = f.app.dataDirectory, home = f.root, path = bin.path
            f.app.makeLauncher = { AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: []) }
            f.app.makeConversation = { _, _ in UnavailableConversation() }
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func open(_ tab: String, in w: TestWindow) async throws {
            try await w.runUntil { has(w, "settings.tab.\(tab)") }
            try w.click(w.element(identifier: "settings.tab.\(tab)"))
            w.tick()
            w.tick()
        }

        private func hint(_ w: TestWindow, _ id: String) -> String? { (try? w.element(identifier: id))?.hint }

        private func visible(_ w: TestWindow, _ text: String) -> Bool {
            !((try? w.elements { $0.role == .staticText && $0.value == text && $0.visibleFrame.size.width > Pixels(0) }) ?? []).isEmpty
        }

        private static let titles = [("models", "Models"), ("permissions", "Permissions"), ("mcp", "MCP servers"),
                                     ("agents", "Claude and Codex"), ("serve", "Serve"), ("phone", "Phone"),
                                     ("appearance", "Appearance"), ("updates", "Updates")]

        @Test func tabsAreIconsWithHelpAndTheOpenOneShowsItsName() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updates = UpdateModel()
                let w = try window(f)
                try await open("models", in: w)
                for (id, title) in Self.titles {
                    let tab = try w.element(identifier: "settings.tab.\(id)")
                    #expect(tab.label == title && tab.hint == title, "\(id)")
                    #expect(tab.isSelected == (id == "models"), "\(id)")
                    #expect((tab.frame.size.width > Pixels(40)) == (id == "models"), "only the open one is wide: \(id)")
                }
            }
        }

        @Test func arrowKeysMoveBetweenTheTabsAndGoRound() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updates = UpdateModel()
                let w = try window(f)
                try await open("models", in: w)
                @MainActor func selected() -> [String] {
                    Self.titles.map(\.0).filter { (try? w.element(identifier: "settings.tab.\($0)").isSelected) == true }
                }
                for (id, _) in Self.titles.dropFirst() {
                    w.typeKey(.rightArrow)
                    #expect(selected() == [id])
                }
                w.typeKey(.rightArrow)
                #expect(selected() == ["models"])
                w.typeKey(.leftArrow)
                #expect(selected() == ["updates"])
            }
        }

        /// Without a click first: Tab reaches the strip, and the arrows work from there.
        @Test func theKeyboardReachesTheTabStrip() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await w.runUntil { has(w, "settings.tab.models") }
                var moved = false
                for _ in 0..<40 {
                    w.typeKey(.tab)
                    w.typeKey(.rightArrow)
                    if (try? w.element(identifier: "settings.tab.permissions").isSelected) != true { moved = true; break }
                }
                #expect(moved)
            }
        }

        @Test func everyTabIsInReachInTheNarrowestWindow() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updates = UpdateModel()
                let width = SettingsWindowController.minimumSize.width
                let wide = try window(f)
                let w = try window(f, width: width.value)
                for (id, _) in Self.titles {
                    try await open(id, in: wide)
                    try await open(id, in: w)
                    // The open tab's name is never cut.
                    let narrowWidth = try w.element(identifier: "settings.tab.\(id)").frame.size.width.value
                    let fullWidth = try wide.element(identifier: "settings.tab.\(id)").frame.size.width.value
                    #expect(abs(narrowWidth - fullWidth) <= 1, "\(id): \(narrowWidth) of \(fullWidth)")
                    for (other, _) in Self.titles {
                        let tab = try w.element(identifier: "settings.tab.\(other)")
                        #expect(tab.visibleFrame.size.width == tab.frame.size.width && tab.frame.minX >= Pixels(0)
                                && tab.frame.maxX <= width, "\(other) with \(id) open")
                    }
                }
            }
        }

        @Test func aLongFolderNameKeepsItsControlInTheNarrowestWindow() async throws {
            try await withFixture(withModels: false) { f in
                let place = ModelLocation(path: "/Volumes/Archive/" + String(repeating: "a-very-long-folder-name/", count: 6) + "Models",
                                          kind: .folder)
                f.app.addedLocations = [place]
                f.app.locationStatus = [place.id: .missing]
                let width = SettingsWindowController.minimumSize.width
                let w = try window(f, width: width.value)
                try await open("models", in: w)
                for id in ["models-remove-0", "models-add", "saved-chats-toggle", "saved-chats-clear"] {
                    let control = try w.element(identifier: id)
                    #expect(control.visibleFrame.size.width == control.frame.size.width, "\(id)")
                    #expect(control.frame.maxX <= width - Pixels(24), "\(id)")
                }
                #expect(try w.element(identifier: "models-location-0").frame.maxX
                        <= w.element(identifier: "models-remove-0").frame.minX)
            }
        }

        /// Every explanation the pages showed before the new look, word for word, on the control of its row.
        @Test func oldExplanationsAreTheHelpOfTheirRows() async throws {
            try await withFixture(withModels: false) { f in
                let footer = "Models stay where they are. Remove only takes a place off this list; it never deletes files."
                let chats = "With GGUF models, going back to a chat can start faster. Uses up to 5 GB. Turning this off deletes what is kept."
                let intro = "Chats with Claude and Codex are sent to Anthropic or OpenAI, or to another service if you set "
                    + "one up in Claude Code or Codex. They go through the program you installed, on your own account. "
                    + "Your other chats stay on this Mac."
                let delete = "Deleting a chat here leaves the copy that Claude Code or Codex keeps in its own history."

                let w = try window(f)
                try await open("models", in: w)
                #expect(hint(w, "models-added-empty") == footer)
                #expect(hint(w, "saved-chats-toggle") == chats)
                let place = ModelLocation(path: "/Volumes/Drive/models", kind: .folder)
                f.app.addedLocations = [place]
                try await w.runUntil { has(w, "models-remove-0") }
                #expect(hint(w, "models-remove-0") == footer)
                #expect(hint(w, "models-location-0") == footer)

                try await open("agents", in: w)
                #expect(hint(w, "settings.agents.enabled") == intro + " " + delete)

                try await open("appearance", in: w)
                #expect(hint(w, "settings-appearance-glass") == (AppearanceStyle.glassEnabledAtLaunch
                    ? "Off is lighter on battery and GPU." : "Glass is off for this launch (BISMUTH_GLASS=0)."))

                try await open("serve", in: w)
                f.app.updateServe { $0.enabled = true; $0.requireKey = true }
                await f.app.flushServe()
                try await w.runUntil { has(w, "serve.key.copy") }
                #expect(hint(w, "serve.url.copy")?.hasPrefix("Apps on this Mac can use Bismuth's models at") == true)
                #expect(hint(w, "serve.key.copy") == "Agents send it as a bearer token; set BISMUTH_API_KEY to it.")
                #expect(hint(w, "serve.key.regenerate") == hint(w, "serve.key.copy"))
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
            }
        }

        @Test func phoneExplanationsAreHelp() async throws {
            try await withFixture { f in
                let dir = f.root.appendingPathComponent("phone-help", isDirectory: true)
                let secrets = MemorySecretStore()
                let host = PhoneHost(
                    app: f.app, settingsFile: dir.appendingPathComponent("phone-settings.json"),
                    phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets), secrets: secrets,
                    addresses: { ["100.100.1.2"] }, pollEvery: .seconds(60),
                    makeListener: { _ in TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true) },
                    attach: { try $0.start { $0.close() } }, magicDNS: { "" }, macName: { "Test Mac" })
                f.app.phoneHost = host
                let w = try window(f)
                try await open("phone", in: w)
                let explanation = "Use Bismuth from your iPhone over Tailscale. Nothing listens while this is off."
                #expect(hint(w, "phone.enabled") == explanation)
                try w.click(w.element(identifier: "phone.enabled"))
                try await w.runUntil { has(w, "phone.pair") }
                #expect(hint(w, "phone.enabled") == explanation)
                #expect(hint(w, "phone.apns.choose")
                        == "The key from your Apple developer account is kept in the Keychain; the file is not kept.")
                try w.click(w.element(identifier: "phone.pair"))
                try await w.runUntil { has(w, "phone.qr") }
                #expect(hint(w, "phone.qr") == "Scan this with the Bismuth app on your iPhone, or copy the link and paste it there.")
                try w.click(w.element(identifier: "phone.enabled"))
                try await w.runUntil { !has(w, "phone.pair") && !has(w, "phone.qr") }
            }
        }

        @Test func turningOffKeptChatsSaysItDeletes() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await open("models", in: w)
                #expect(visible(w, "Turning this off deletes what is kept."))
                try w.click(w.element(identifier: "saved-chats-toggle"))
                try await w.runUntil { !f.app.keepReadChats }
                w.tick()
                #expect(!visible(w, "Turning this off deletes what is kept."))
            }
        }

        @Test func glassForcedOffSaysWhy() async throws {
            try await withFixture(withModels: false) { f in
                for forced in [true, false] {
                    let w = try TestWindow(size: Size(width: Pixels(600), height: Pixels(400))) {
                        VStack { AppearanceSettingsView(app: f.app, forcedOff: forced) }
                    }
                    w.tick()
                    w.tick()
                    let glass = try w.element(identifier: "settings-appearance-glass")
                    #expect(glass.isEnabled != forced)
                    #expect(visible(w, AppearanceSettingsView.forcedOffNote) == forced)
                    #expect(glass.hint == (forced ? AppearanceSettingsView.forcedOffNote : AppearanceSettingsView.note))
                }
            }
        }

        @Test func detailsMarksOpenTheirTextFromTheKeyboardToo() async throws {
            try await withFixture(withModels: false) { f in
                // Only a program that is set up has a Details mark.
                try Self.installSignedInClaude(f)
                f.app.setAgentsOn(true)
                let w = try window(f)
                try await open("agents", in: w)
                try await w.runUntil { has(w, "settings.agents.claude.details") }
                let mark = try w.element(identifier: "settings.agents.claude.details")
                #expect(mark.label == "Details" && mark.hint == AgentsSettingsView.deleteNote)
                #expect(!has(w, "settings.agents.claude.details.text"))
                try w.focus(mark)
                w.typeKey(.space)
                try await w.runUntil { has(w, "settings.agents.claude.details.text") }
                #expect(try w.element(identifier: "settings.agents.claude.details.text").value == AgentsSettingsView.deleteNote)
            }
        }

        @Test func aDetailsPopoverOpensWithAClickAndEscClosesOnlyIt() async throws {
            try await withFixture(withModels: false) { f in
                try Self.installSignedInClaude(f)
                f.app.setAgentsOn(true)
                var closes = 0
                let w = try TestWindow(size: Size(width: Pixels(840), height: Pixels(1800))) {
                    settingsWindowElement(SettingsWindowRoot(app: f.app, close: { closes += 1 }, gone: {}))
                }
                w.tick()
                w.tick()
                try await open("agents", in: w)
                try await w.runUntil { has(w, "settings.agents.claude.details") }
                try w.click(w.element(identifier: "settings.agents.claude.details"))
                try await w.runUntil { has(w, "settings.agents.claude.details.text") }
                w.typeKey(.escape)
                try await w.runUntil { !has(w, "settings.agents.claude.details.text") }
                #expect(closes == 0, "Settings stays open")
                #expect(has(w, "settings.agents.claude.details"))
                // With no popover up, Esc is the window's again.
                w.typeKey(.escape)
                #expect(closes == 1)
            }
        }

        @Test func restingOnARowsTitleShowsItsHelp() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await open("models", in: w)
                w.recordsDrawnText = true
                w.tick()
                @MainActor func shown() throws -> Bool { try w.allDrawnText.contains { $0.contains("Uses up to 5 GB") } }
                #expect(try !shown())
                let row = try w.element(identifier: "saved-chats-toggle").frame
                // Over the title, at the other end of the row from the switch.
                w.hover(at: Point(x: Pixels(60), y: row.origin.y + Pixels(4)))
                for _ in 0..<8 { w.advance(by: 0.2) }
                #expect(try shown())
            }
        }

        @Test func aClickOnASwitchRowsTitleFlipsIt() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await open("appearance", in: w)
                let title = "Start new chats with pictures from tools hidden"
                #expect(try w.elements { $0.label == title || $0.value == title }.count == 1, "one VoiceOver element")
                let toggle = try w.element(identifier: "settings-appearance-hide-tool-pictures").frame
                let onTitle = Point(x: Pixels(60), y: toggle.origin.y + Pixels(toggle.size.height.value / 2))
                w.click(at: onTitle)
                try await w.runUntil { f.app.hideToolPicturesInNewChats }
                // A disabled row stays as it is.
                try await open("agents", in: w)
                #expect(!f.app.agentsOn && f.app.agentWebSearch)
                let search = try w.element(identifier: "settings.agents.webSearch").frame
                w.click(at: Point(x: Pixels(60), y: search.origin.y + Pixels(search.size.height.value / 2)))
                w.tick()
                #expect(f.app.agentWebSearch)
            }
        }

        @Test func tabsStandWhereTheyAreDrawn() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await open("models", in: w)
                @MainActor func box(_ id: String) throws -> (Float, Float) {
                    let frame = try w.element(identifier: "settings.tab.\(id)").frame
                    return (frame.origin.x.value, frame.size.width.value)
                }
                #expect(try box("models").0 == 18)
                #expect(try abs(box("models").1 - 88) <= 2)
                #expect(try box("permissions").0 - box("models").0 - box("models").1 == 12)
                #expect(try box("mcp").0 - box("permissions").0 == 44)
                try await open("agents", in: w)
                #expect(try box("models").0 == 22)
            }
        }

        @Test func factsThatChangeADecisionStayVisible() async throws {
            try await withFixture(withModels: false) { f in
                let place = ModelLocation(path: "/Volumes/Drive/models", kind: .folder)
                f.app.addedLocations = [place]
                f.app.locationStatus = [place.id: .missing]
                let w = try window(f, width: SettingsWindowController.minimumSize.width.value)
                try await open("models", in: w)
                #expect(visible(w, ModelsSettingsView.missingText))
                try await open("agents", in: w)
                #expect(visible(w, "Leaves this Mac"))
            }
        }
    }
}
