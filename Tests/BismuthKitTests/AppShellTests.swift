import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct AppShellTests {
    private func window(_ app: AppModel) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: app) }
        window.tick()
        window.tick()
        return window
    }

    /// A static text's string (the node carries it as its value).
    private func text(_ window: TestWindow, _ id: String) throws -> String {
        let element = try window.element(identifier: id)
        return element.value ?? element.label ?? ""
    }

    private func has(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func record(_ title: String, text: String, at date: Date) -> ChatRecord {
        ChatRecord(title: title, createdAt: date, updatedAt: date,
                   blocks: [.user(id: "u1", text: text), .assistant(id: "a2", text: "Sure", modelName: "m")])
    }

    // MARK: - Sidebar

    @Test func searchFiltersSidebar() async throws {
        try await withFixture(withModels: false) { f in
            try await f.chats.save(record("Bananas", text: "tell me about bananas", at: Date(timeIntervalSince1970: 100)))
            try await f.chats.save(record("Apples", text: "tell me about apples", at: Date(timeIntervalSince1970: 200)))
            await f.app.refreshChatList()
            #expect(f.app.chatList.map(\.title) == ["Apples", "Bananas"], "newest first")
            f.app.searchText = "banana"
            #expect(await waitUntil { f.app.chatList.map(\.title) == ["Bananas"] })
            f.app.searchText = ""
            #expect(await waitUntil { f.app.chatList.count == 2 })
        }
    }

    @Test func sidebarListsChatsAndOpensOne() async throws {
        try await withFixture(withModels: false) { f in
            let older = record("Older", text: "older question", at: Date(timeIntervalSince1970: 100))
            try await f.chats.save(older)
            try await f.chats.save(record("Newer", text: "newer question", at: Date(timeIntervalSince1970: 200)))
            await f.app.refreshChatList()
            let window = try window(f.app)
            try await window.runUntil { has(window, id: "chat-row-\(older.id.uuidString)") }
            try window.click(window.element(identifier: "chat-row-\(older.id.uuidString)"))
            try await window.runUntil { f.app.current?.id == older.id }
            try await window.runUntil { (try? window.element(label: "older question")) != nil }
        }
    }

    @Test func deleteViaContextMenu() async throws {
        try await withFixture(withModels: false) { f in
            let chat = record("Doomed", text: "doomed chat", at: Date(timeIntervalSince1970: 100))
            try await f.chats.save(chat)
            await f.app.refreshChatList()
            let window = try window(f.app)
            try await window.runUntil { has(window, id: "chat-row-\(chat.id.uuidString)") }
            try window.rightClick(window.element(identifier: "chat-row-\(chat.id.uuidString)"))
            try await window.runUntil { window.presentedMenu != nil }
            try window.chooseMenuItem("Delete")
            #expect(await waitUntil { f.app.chatList.isEmpty })
            #expect(await f.chats.list().isEmpty)
        }
    }

    @Test func newChatButtonStartsEmptyChat() async throws {
        try await withFixture(withModels: false) { f in
            let saved = record("Saved", text: "saved text", at: Date(timeIntervalSince1970: 100))
            try await f.chats.save(saved)
            await f.app.refreshChatList()
            await f.app.open(saved.id)
            #expect(f.app.current?.id == saved.id)
            let window = try window(f.app)
            try await window.runUntil { has(window, id: "new-chat") }
            try window.click(window.element(identifier: "new-chat"))
            try await window.runUntil { f.app.current?.id != saved.id }
            #expect(f.app.current?.log.blocks.isEmpty == true)
        }
    }

    // MARK: - Model rows

    @Test func offlineModelRowIsDisabled() async throws {
        try await withFixture(withModels: false) { f in
            let drive = f.root.appendingPathComponent("drive", isDirectory: true)
            try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
            try GGUFWriter.write(to: drive.appendingPathComponent("away.gguf"), name: "Away Model")
            let catalog = ModelCatalog(roots: ModelRoots(extraFolders: [drive]), cacheFile: f.root.appendingPathComponent("drive-cache.json"))
            let app = AppModel(engine: f.engine, catalog: catalog, chats: f.chats, settings: f.settings, budget: AppFixture.budget,
                               permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
            await app.refreshModels()
            #expect(app.models.first?.isOffline == false)
            // The drive is unplugged.
            try FileManager.default.removeItem(at: drive)
            await app.refreshModels()
            let away = try #require(app.models.first)
            #expect(away.isOffline)
            let row = app.row(for: away)
            #expect(row.badge == .offline)
            #expect(row.disabledReason == "Offline \u{2014} the drive holding this model isn't connected.")
            await app.select(model: away)
            #expect(app.loadedModelID == nil)
            #expect(await f.engine.state == .stopped, "an offline model never reaches the engine")
            // The picker shows it disabled, with the reason; chats still open.
            let window = try window(app)
            try window.click(window.element(identifier: "model-picker"))
            try await window.runUntil { has(window, id: "model-row-\(away.id)") }
            #expect(try window.element(identifier: "model-row-\(away.id)").isEnabled == false)
            #expect(try text(window, "model-reason-\(away.id)") == row.disabledReason)
        }
    }

    @Test func tooBigModelRowIsDisabled() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let huge = try f.model(AppFixture.huge)
            let row = f.app.row(for: huge)
            #expect(row.badge == .tooBig)
            #expect(row.disabledReason == "Too big for this Mac's memory at this context length.")
            await f.app.select(model: huge)
            #expect(f.app.loadedModelID == nil)
            #expect(await f.engine.state == .stopped)
            let window = try window(f.app)
            try window.click(window.element(identifier: "model-picker"))
            try await window.runUntil { has(window, id: "model-row-\(huge.id)") }
            #expect(try window.element(identifier: "model-row-\(huge.id)").isEnabled == false)
            #expect(try text(window, "model-reason-\(huge.id)") == row.disabledReason)
            let small = try f.model(AppFixture.small)
            #expect(f.app.row(for: small).badge == .fits)
            #expect(try window.element(identifier: "model-row-\(small.id)").isEnabled)
        }
    }

    @Test func raiseLimitSheetShowsCommand() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let medium = try f.model(AppFixture.medium)
            let row = f.app.row(for: medium)
            let required = try #require(row.requiredMB)
            #expect(row.badge == .needsLimit)
            let window = try window(f.app)
            try window.click(window.element(identifier: "model-picker"))
            try await window.runUntil { has(window, id: "model-row-\(medium.id)") }
            try window.click(window.element(identifier: "model-row-\(medium.id)"))
            let command = "sudo sysctl iogpu.wired_limit_mb=\(required)"
            try await window.runUntil { has(window, id: "limit-command") }
            #expect(f.app.limitPrompt?.command == command)
            #expect(try text(window, "limit-command").contains("iogpu.wired_limit_mb="))
            #expect(try text(window, "limit-command") == command)
            #expect(has(window, id: "limit-copy"))
            #expect(has(window, id: "limit-note"))
            try window.click(window.element(identifier: "limit-copy"))
            let copied = try #require(window.clipboardRepresentations.first, "Copy wrote to the clipboard")
            #expect(String(decoding: copied.bytes, as: UTF8.self) == command)
            #expect(f.app.loadedModelID == nil, "the app never loads it, nor runs the command")
            // A real sheet: Escape closes it and clears the prompt.
            window.typeKey(.escape)
            try await window.runUntil { !has(window, id: "limit-command") }
            #expect(f.app.limitPrompt == nil)
        }
    }

    // MARK: - Settings

    @Test func settingsChangeAppliesOnNextLoad() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            #expect(f.app.row(for: small).badge == .fits)
            let window = try window(f.app)
            try window.click(window.element(identifier: "model-settings"))
            try await window.runUntil { has(window, id: "context-length.131072") }
            // A very long context no longer fits: the badge follows the edit.
            try window.click(window.element(identifier: "context-length.131072"))
            try await window.runUntil { f.app.modelSettings(for: small).contextLength == 131_072 }
            #expect(f.app.row(for: small).badge == .tooBig)
            try window.click(window.element(identifier: "context-length.16384"))
            try window.click(window.element(identifier: "kv-cache.q8_0"))
            try await window.runUntil { f.app.modelSettings(for: small).kvCache == .q8_0 }
            let params = await f.app.loadParams(for: small)
            #expect(params.contextLength == 16_384)
            #expect(params.kvCache == .q8_0)
            #expect(params.path == small.fileURL.path)
            #expect(f.app.row(for: small).badge == .fits)
            // Persisted: a relaunch sees them.
            await f.app.flushSaves()
            let again = f.relaunch()
            await again.refreshModels()
            let reloaded = try #require(again.models.first { $0.id == small.id })
            #expect(again.modelSettings(for: reloaded).contextLength == 16_384)
        }
    }

    @Test func relaunchRestoresLastModel() async throws {
        try await withFixture { f in
            await f.app.start()
            #expect(f.app.loadedModelID == nil, "nothing remembered yet")
            let small = try f.model(AppFixture.small)
            await f.app.select(model: small)
            let again = f.relaunch()
            await again.start()
            #expect(again.loadedModelID == small.id)
            #expect(again.currentModel?.id == small.id)
        }
    }

    @Test func relaunchSkipsLastModelThatNoLongerFits() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let medium = try f.model(AppFixture.medium)
            try await f.settings.setLastModelID(medium.id)
            let again = f.relaunch()
            await again.start()
            #expect(again.loadedModelID == nil, "Medium needs the limit raised; it is not loaded on its own")
        }
    }

    @Test func topBarShowsPickerAndLoadState() async throws {
        try await withFixture { f in
            let window = try window(f.app)
            #expect(has(window, id: "model-picker"))
            #expect(has(window, id: "new-chat"))
            #expect(has(window, id: "chat-search"))
            #expect(try window.element(identifier: "model-settings").isEnabled == false, "no model, nothing to set")
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            try await window.runUntil { (try? window.element(identifier: "model-picker"))?.label?.contains(AppFixture.small) == true }
            #expect(try window.element(identifier: "model-settings").isEnabled)
        }
    }

    @Test func glassSwitchUpdatesTheStyleAndPersists() async throws {
        let f = try AppFixture()
        await f.app.start()
        #expect(f.app.appearance.glass == AppearanceStyle.glassEnabledAtLaunch)
        f.app.setGlass(false)
        #expect(f.app.appearance.glass == false)
        await f.app.flushSaves()
        #expect(await f.settings.glass == false)
        let again = f.relaunch()
        await again.start()
        #expect(again.appearance.glass == false)
        await again.flushSaves()
        await f.tearDown()
    }
}

@MainActor
@Suite struct ChatRowSelectionTests {
    /// The selected row draws on the accent fill. The state word and date must still be built there, in both colour schemes
    /// (they read `backgroundProminence` to take the title's colour instead of the red and the grey).
    @Test(arguments: [ColorScheme.light, .dark], [ChatRowState.awaitingApproval, .running])
    func theStateWordShowsOnTheSelectedRowAndOnOthers(scheme: ColorScheme, state: ChatRowState) throws {
        let chats = [ChatSummary(id: UUID(), title: "Picked", updatedAt: Date()), ChatSummary(id: UUID(), title: "Other", updatedAt: Date())]
        var picked: UUID? = chats[0].id
        let selection = Binding<UUID?>(get: { picked }, set: { picked = $0 })
        let window = try TestWindow(size: Size(width: Pixels(300), height: Pixels(200)), colorScheme: scheme) {
            List(chats, selection: selection, rowHeight: Pixels(48)) { chat in
                Column { ChatRow(chat: chat, state: state).equatable() }
            }
        }
        window.tick()
        window.tick()
        let word = state == .awaitingApproval ? "Needs OK" : "Running"
        for chat in chats {
            #expect(try window.element(identifier: "chat-state-\(chat.id.uuidString)").value == word)
        }
    }
}

@MainActor
@Suite struct ChatRowInkTests {
    private let roles: [ChatRow.Role] = [.title, .date, .state, .stop]

    /// Light mode, selected: the accent fill is strong, so everything in the row is white, as in macOS.
    @Test(arguments: [ChatRowState.idle, .awaitingApproval, .running])
    func selectedRowIsWhiteInLightMode(state: ChatRowState) {
        for role in roles {
            #expect(ChatRow.ink(role, state: state, selected: true, scheme: .light) == .white, "\(role)")
        }
    }

    /// Dark mode, selected: left as it was (the colours the row inherits).
    @Test func selectedRowKeepsItsLookInDarkMode() {
        for role in roles {
            #expect(ChatRow.ink(role, state: .awaitingApproval, selected: true, scheme: .dark) == nil, "\(role)")
        }
    }

    /// An unselected row is as before in both schemes: the grey date, the red or grey state, the rest inherited.
    @Test(arguments: [ColorScheme.light, .dark])
    func unselectedRowIsAsBefore(scheme: ColorScheme) {
        #expect(ChatRow.ink(.title, state: .idle, selected: false, scheme: scheme) == nil)
        #expect(ChatRow.ink(.stop, state: .running, selected: false, scheme: scheme) == nil)
        #expect(ChatRow.ink(.date, state: .idle, selected: false, scheme: scheme) == .mutedInk)
        #expect(ChatRow.ink(.state, state: .awaitingApproval, selected: false, scheme: scheme) == .errorInk)
        #expect(ChatRow.ink(.state, state: .running, selected: false, scheme: scheme) == .mutedInk)
    }
}
