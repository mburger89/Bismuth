@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The spy a test hands to `clearBrowserData`.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@MainActor
@Suite struct SettingsWindowTests {
    /// As wide as Settings opens, so every tab of the strip is in reach.
    private func window<R: Element>(_ size: Size<Pixels> = Size(width: SettingsWindowController.windowSize.width, height: Pixels(1800)),
                                    _ root: @escaping @MainActor () -> R) throws -> TestWindow {
        let window = try TestWindow(size: size, content: root)
        window.tick()
        window.tick()
        return window
    }

    private func has(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func callText(_ name: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": [String: Any]()])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    @Test func opensFromGear() async throws {
        try await withFixture(withModels: false) { f in
            var opened = 0
            f.app.openSettingsWindow = { opened += 1 }
            let w = try window(Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            try await w.runUntil { has(w, id: "open-settings") }
            try w.click(w.element(identifier: "open-settings"))
            #expect(opened == 1)
        }
    }

    @Test func requestedTabIsConsumedWhenOpenedAndWhenFronted() async throws {
        try await withFixture(withModels: false) { f in
            f.app.requestedSettingsTab = .appearance
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { f.app.requestedSettingsTab == nil }
            #expect(has(w, id: "settings.tab.appearance"))
            // Already open: a later request switches the tab and is cleared again.
            f.app.requestedSettingsTab = .permissions
            try await w.runUntil { f.app.requestedSettingsTab == nil && has(w, id: "settings.permissions.sandbox") }
            #expect(f.app.requestedSettingsTab == nil)
        }
    }

    @Test func sandboxSwitchNeedsConfirmation() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "settings.permissions.sandbox") }
            #expect(f.app.permissionSettings.scopes.sandbox)
            #expect(!has(w, id: "settings.permissions.sandboxOffNote"))
            try w.click(w.element(identifier: "settings.permissions.sandbox"))
            try await w.runUntil { w.presentedAlert != nil }
            let alert = try #require(w.presentedAlert)
            #expect(alert.title == "Turn off the sandbox?")
            #expect(alert.buttons.map(\.title).contains("Turn off"))
            #expect(f.app.permissionSettings.scopes.sandbox, "not until the user confirms")
            try w.respondToAlert(button: "Cancel")
            #expect(w.presentedAlert == nil)
            #expect(f.app.permissionSettings.scopes.sandbox)
            try w.click(w.element(identifier: "settings.permissions.sandbox"))
            try await w.runUntil { w.presentedAlert != nil }
            try w.respondToAlert(button: "Turn off")
            try await w.runUntil { has(w, id: "settings.permissions.sandboxOffNote") }
            #expect(!f.app.permissionSettings.scopes.sandbox)
            // Turning it back on needs no alert.
            try w.click(w.element(identifier: "settings.permissions.sandbox"))
            try await w.runUntil { f.app.permissionSettings.scopes.sandbox }
            #expect(w.presentedAlert == nil)
            try await w.runUntil { !has(w, id: "settings.permissions.sandboxOffNote") }
        }
    }

    @Test func removingRuleUpdatesStore() async throws {
        try await withFixture(withModels: false) { f in
            try await f.permissions.addAlwaysRule(for: "run_shell")
            await f.app.reloadPermissions()
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "rule-remove-run_shell") }
            #expect(has(w, id: "rule-run_shell"))
            try w.click(w.element(identifier: "rule-remove-run_shell"))
            await f.app.flushSaves()
            #expect(await f.permissions.settings.rules["run_shell"] == nil)
            try await w.runUntil { !has(w, id: "rule-remove-run_shell") }
        }
    }

    @Test func chatApprovalShowsInOpenSettings() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            #expect(!has(w, id: "rule-remove-read_file"))
            await f.app.addAlwaysRule(for: "read_file")
            try await w.runUntil { has(w, id: "rule-remove-read_file") }
        }
    }

    @Test func networkOffHidesWebToolsFromNextGenerate() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-sw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let tools = ToolRegistry(tools: [StubTool(name: "read_file", group: .files, readOnly: true),
                                         StubTool(name: "web_search", group: .web, readOnly: true)])
        try await withFixture(script: ["replies": [["one"], ["two"]], "delayMs": 1, "recordParamsTo": record.path],
                               tools: tools) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            f.app.current?.permissionLevel = .askFirst
            func sentTools() -> [[String]] {
                guard let text = try? String(contentsOf: record, encoding: .utf8) else { return [] }
                return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
                    .map { ($0.tools ?? []).map(\.name) }
            }
            await f.send("first")
            f.app.updatePermissions { $0.scopes.network = false }   // not yet written: the next generate still sees it
            await f.send("second")
            let sent = sentTools()
            #expect(sent.count == 2)
            #expect(Set(sent[0]) == ["read_file", "web_search", "task_update"])
            #expect(sent[1] == ["read_file", "task_update"])
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test func searchEnginePersists() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "search-engine") }
            f.app.updatePermissions { $0.searchEngine = .brave }
            await f.app.flushSaves()
            #expect(await f.permissions.settings.searchEngine == .brave)
            let again = PermissionsStore(file: f.root.appendingPathComponent("permissions.json"), home: f.root)
            #expect(await again.settings.searchEngine == .brave)
        }
    }

    @Test func stepLimitPickerWritesSetting() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "step-limit") }
            try w.click(w.element(identifier: "step-limit"))
            #expect(w.presentedMenu?.items.map(\.title) == ["20 tool steps", "50 tool steps", "100 tool steps", "200 tool steps", "No limit"])
            try w.chooseMenuItem("100 tool steps")
            await f.app.flushSaves()
            #expect(await f.permissions.settings.maxToolSteps == 100)
            let text = try String(contentsOf: f.root.appendingPathComponent("permissions.json"), encoding: .utf8)
            #expect(text.contains("\"maxToolSteps\":100") || text.contains("\"maxToolSteps\" : 100"))
        }
    }

    @Test func rapidEditsCoalesceToTheLastValue() async throws {
        try await withFixture(withModels: false) { f in
            let url = f.root.appendingPathComponent("permissions.json")
            await f.permissions.waitForInitialWrite()
            let initial = try Data(contentsOf: url)
            for engine in [SearchEngine.brave, .bing, .google] { f.app.updatePermissions { $0.searchEngine = engine } }
            #expect(try Data(contentsOf: url) == initial, "nothing is written per edit before the debounce")
            await f.app.flushSaves()
            #expect(await f.permissions.settings.searchEngine == .google)
            let saved = try JSONDecoder().decode(PermissionSettings.self, from: Data(contentsOf: url))
            #expect(saved.searchEngine == .google)
        }
    }

    @Test func clearBrowsingDataCallsClear() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "clear-browser-data") }
            #expect(try w.element(identifier: "clear-browser-data").isEnabled == true, "the app provides the clearing")
            let spy = Counter()
            f.app.clearBrowserData = { spy.bump() }
            try w.click(w.element(identifier: "clear-browser-data"))
            #expect(await waitUntil { spy.count == 1 })
            #expect(await waitUntil { f.app.browserDataStatus == "Browsing data cleared." })
        }
    }

    @Test func foldersStoreRealPathsAndDenyListShowsHome() async throws {
        try await withFixture(withModels: false) { f in
            let real = f.root.appendingPathComponent("real", isDirectory: true)
            let link = f.root.appendingPathComponent("link")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            f.app.updatePermissions { PermissionsSettingsView.add(link, to: .writable, in: &$0) }
            #expect(f.app.permissionSettings.scopes.writable == [PermissionsSettingsView.realPath(real)])
            #expect(PermissionsSettingsView.display(f.root.path + "/.ssh", home: f.root.path) == "~/.ssh")
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "folder-remove-writable-0") }
            try w.click(w.element(identifier: "folder-remove-writable-0"))
            #expect(f.app.permissionSettings.scopes.writable.isEmpty)
        }
    }

    @Test func editDuringAlwaysRuleKeepsBoth() async throws {
        try await withFixture(withModels: false) { f in
            let adding = Task { await f.app.addAlwaysRule(for: "run_shell") }
            f.app.updatePermissions { $0.searchEngine = .bing }   // lands while the rule's write is in flight
            await adding.value
            await f.app.flushSaves()
            let stored = await f.permissions.settings
            #expect(stored.rules["run_shell"] == .always)
            #expect(stored.searchEngine == .bing)
            #expect(f.app.permissionSettings == stored)
        }
    }

    @Test func failedWriteStillDecidesOnTheEdit() async throws {
        try await withFixture(withModels: false) { f in
            // A folder where the file goes makes every write fail.
            let file = f.root.appendingPathComponent("permissions.json")
            await f.permissions.waitForInitialWrite()   // the first-launch write must land before the folder replaces it
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            try "x".write(to: file.appendingPathComponent("keep"), atomically: true, encoding: .utf8)
            f.app.updatePermissions { $0.scopes.network = false }
            let seen = await f.app.currentPermissions()
            #expect(seen.scopes.network == false, "the decision sees what Settings shows")
            #expect(f.app.permissionsSaveError != nil)
            await f.app.reloadPermissions()
            #expect(f.app.permissionSettings.scopes.network == false, "a reload keeps the edit that could not be written")
        }
    }

    @Test func appearanceTabHasTheGlassSwitch() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
            try await w.runUntil { has(w, id: "settings.tab.appearance") }
            let ids = ["settings.tab.permissions", "settings.tab.mcp", "settings.tab.serve", "settings.tab.appearance"]
            let xs = try ids.map { try w.element(identifier: $0).frame.minX.value }
            #expect(xs == xs.sorted(), "appearance is the fourth tab")
            try w.click(w.element(identifier: "settings.tab.appearance"))
            try await w.runUntil { has(w, id: "settings-appearance-glass") }
            #expect(f.app.appearance.glass == false, "off until chosen")
            #expect(try w.element(identifier: "settings-appearance-glass").isEnabled == AppearanceStyle.glassEnabledAtLaunch)
            if AppearanceStyle.glassEnabledAtLaunch {
                #expect(try w.element(identifier: "settings-appearance-glass").hint == "Off is lighter on battery and GPU.")
                try w.click(w.element(identifier: "settings-appearance-glass"))
                try await w.runUntil { f.app.appearance.glass }
                await f.app.flushSaves()
                #expect(await f.settings.glass, "saved")
                try w.click(w.element(identifier: "settings-appearance-glass"))
                try await w.runUntil { !f.app.appearance.glass }
            } else {
                #expect(try w.element(identifier: "settings-appearance-glass").hint == "Glass is off for this launch (BISMUTH_GLASS=0).")
            }
        }
    }

    @Test func appearanceToggleSavesSetting() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window(Size(width: Pixels(680), height: Pixels(720))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            try await w.runUntil { has(w, id: "settings.tab.appearance") }
            try w.click(w.element(identifier: "settings.tab.appearance"))
            try await w.runUntil { has(w, id: "settings-appearance-hide-tool-pictures") }
            #expect((try? w.element(label: "Start new chats with pictures from tools hidden")) != nil)
            #expect(!f.app.hideToolPicturesInNewChats)
            try w.click(w.element(identifier: "settings-appearance-hide-tool-pictures"))
            try await w.runUntil { f.app.hideToolPicturesInNewChats }
            await f.app.flushSaves()
            #expect(await f.settings.hideToolPicturesInNewChats == true, "saved")
        }
    }

    @Test func settingsWindowIsIslands() async throws {
        try await withFixture(withModels: false) { f in
            let w = try window(Size(width: Pixels(680), height: Pixels(720))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            try await w.runUntil { has(w, id: "island-settings") }
            let title = try w.element(identifier: "island-settings-title").frame
            let content = try w.element(identifier: "island-settings").frame
            #expect(abs(Float(title.size.height.value) - 38) < 0.5)
            #expect(content.minY.value >= title.maxY.value, "the content island sits under the title island")
            let tabs = try w.element(identifier: "settings.tab.permissions").frame
            #expect(tabs.minY.value >= content.minY.value && tabs.maxY.value <= content.maxY.value, "the strip is inside the island")
            #expect(!w.allRects.contains { r in
                let h = r.background
                let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
                return r.bounds.size.width > 600 && b.a > 0.99 && abs(b.r - 0xFA / 255) < 0.003 && abs(b.g - 0xFA / 255) < 0.003 && abs(b.b - 0xFB / 255) < 0.003
            }, "nothing paints a full-width chatFill")
        }
    }
}

@MainActor
extension SettingsWindowTests {
    @Test func autoLoadPicturesSwitchSitsBesideNetworkWithItsNote() async throws {
        try await withFixture(withModels: false) { f in
            let w = try TestWindow(size: Size(width: Pixels(600), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick(); w.tick()
            try await w.runUntil { (try? w.element(identifier: "settings.permissions.autoLoadImages")) != nil }
            #expect(f.app.permissionSettings.autoLoadImages == false)
            #expect((try? w.element(label: "Load pictures in answers automatically")) != nil)
            #expect((try? w.element(identifier: "settings.permissions.autoLoadImages"))?.hint == PermissionsSettingsView.autoLoadImagesNote)
            #expect(PermissionsSettingsView.autoLoadImagesNote
                == "The model picks these addresses, so a web page it read could use one to send out what\u{2019}s in the chat.")
            try w.click(w.element(identifier: "settings.permissions.autoLoadImages"))
            try await w.runUntil { f.app.permissionSettings.autoLoadImages }
            try w.click(w.element(identifier: "settings.permissions.autoLoadImages"))
            try await w.runUntil { !f.app.permissionSettings.autoLoadImages }
        }
    }
}
