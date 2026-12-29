import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import Observation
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
            // The message itself, besides the row's preview of it.
            try await window.runUntil { (try? window.elements { $0.value == "older question" || $0.label == "older question" }.count) == 2 }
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
            f.app.replyStartTimes[chat.id] = Date()
            try window.chooseMenuItem("Delete")
            #expect(await waitUntil { f.app.chatList.isEmpty })
            #expect(f.app.replyStartTimes[chat.id] == nil)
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
            #expect(try window.element(identifier: "limit-copy").hint == "Copy")
            try window.click(window.element(identifier: "limit-copy"))
            window.tick(); window.tick()
            #expect(try text(window, "limit-copied") == "Copied")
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
            #expect(has(window, id: "search-button"))
            #expect(!has(window, id: "chat-search"), "the field opens on request")
            #expect(try window.element(identifier: "model-settings").isEnabled == false, "no model, nothing to set")
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            try await window.runUntil { (try? window.element(identifier: "model-picker"))?.label?.contains(AppFixture.small) == true }
            #expect(try window.element(identifier: "model-settings").isEnabled)
        }
    }

    @Test func glassSwitchUpdatesTheStyleAndPersists() async throws {
        let f = try AppFixture()
        #expect(f.app.appearance.glass == false, "no glass before the settings are read either")
        await f.app.start()
        #expect(f.app.appearance.glass == false, "never saved")
        f.app.setGlass(true)
        #expect(f.app.appearance.glass == AppearanceStyle.glassEnabledAtLaunch)
        await f.app.flushSaves()
        #expect(await f.settings.glass)
        let again = f.relaunch()
        await again.start()
        #expect(again.appearance.glass == AppearanceStyle.glassEnabledAtLaunch)
        await again.flushSaves()
        await f.tearDown()
    }
}

@Observable private final class Live { var doing = "one" }

@MainActor
@Suite struct ChatListTests {
    private struct Shown {
        let window: TestWindow
        let chats: [ChatSummary]
    }

    /// The rows of `states` in a list, the first one selected.
    private func shown(_ chats: [ChatSummary], scheme: ColorScheme = .dark, row: @escaping @MainActor (ChatSummary) -> ChatRow) throws -> TestWindow {
        var picked: UUID? = chats[0].id
        let selection = Binding<UUID?>(get: { picked }, set: { picked = $0 })
        let window = try TestWindow(size: Size(width: Pixels(300), height: Pixels(400)), colorScheme: scheme) {
            ScrollView {
                List(selection: selection) {
                    ForEach(chats) { chat in Column { row(chat).equatable() }.tag(chat.id) }
                }
            }
        }
        window.tick()
        window.tick()
        return window
    }

    private func near(_ a: Hsla, _ b: Rgba) -> Bool {
        let a = a.toRgba()
        return abs(a.r - b.r) < 0.02 && abs(a.g - b.g) < 0.02 && abs(a.b - b.b) < 0.02
    }

    /// Like `runUntil`, for a window that a streaming reply keeps drawing.
    private func until(_ window: TestWindow, sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: () -> Bool) async throws {
        #expect(await waitUntil { window.tick(); return condition() }, sourceLocation: sourceLocation)
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> { try window.element(identifier: id).frame }

    /// Nothing drawn on the selected row may keep its own colour: it would sit on the accent. Rows that between them show
    /// every mark, and everything drawn in each: text, symbols, strokes (the ring) and fills.
    @Test(arguments: [ColorScheme.light, .dark])
    func everythingDrawnOnTheSelectedRowIsInTheAccentsInk(scheme: ColorScheme) throws {
        let onAccent = Rgba(hex: scheme == .dark ? 0x21222C : 0xFFFFFF)
        func isAccentInk(_ c: Rgba) -> Bool {
            abs(c.r - onAccent.r) < 0.04 && abs(c.g - onAccent.g) < 0.04 && abs(c.b - onAccent.b) < 0.04
        }
        let matched = SearchMatch(text: "the lease ends", range: 4..<9)
        let rows: [(name: String, state: ChatRowState, failed: Bool, match: SearchMatch?, hover: Bool)] = [
            ("preview", .idle, false, nil, false), ("working, progress", .running, false, nil, false),
            ("working, hovered", .running, false, nil, true), ("needs you", .awaitingApproval, false, nil, false),
            ("not saved", .idle, true, nil, false), ("match", .idle, false, matched, false)]
        for row in rows {
            let chat = ChatSummary(id: UUID(), title: "Claude chat", updatedAt: Date(), agent: .claude, preview: "p",
                                   match: row.match)
            let window = try shown([chat], scheme: scheme) {
                ChatRow(chat: $0, saveFailed: row.failed, state: row.state, time: "10:46",
                        live: { ChatActivity(asks: "Needs your OK", step: "a step", progress: "1 of 2") })
            }
            let id = chat.id.uuidString
            if row.hover {
                try window.hover(window.element(identifier: "chat-row-\(id)"))
                window.tick(); window.tick()
                #expect(has(window, "chat-stop-\(id)"))
            }
            let element = try window.element(identifier: "chat-row-\(id)")
            let text = window.drawnTextColors(in: element)
            #expect(!text.isEmpty)
            #expect(text.allSatisfy { isAccentInk($0.toRgba()) }, "\(row.name): text")
            let symbols = window.images(in: element)
            #expect(!symbols.isEmpty, "the cloud at least")
            for image in symbols {
                // Symbols and strokes are pictures: every pixel solid enough to read a colour from.
                let pixels = window.scene.textures[Int(image.texture)].pixels
                let wrong = stride(from: 0, to: pixels.count, by: 4).contains { at in
                    let alpha = Float(pixels[at + 3])
                    return alpha > 40 && !isAccentInk(Rgba(r: Float(pixels[at]) / alpha, g: Float(pixels[at + 1]) / alpha,
                                                           b: Float(pixels[at + 2]) / alpha, a: 1))
                }
                #expect(!wrong, "\(row.name): a symbol or stroke keeps its own ink")
            }
            // Fills and borders inside the row, leaving out the selection behind it.
            let scale = window.platformWindow.scaleFactor
            let box = element.frame
            for rect in window.allRects {
                let midX = (rect.bounds.origin.x + rect.bounds.size.width / 2) / scale
                let midY = (rect.bounds.origin.y + rect.bounds.size.height / 2) / scale
                guard rect.bounds.size.width / scale < box.size.width.value - 40,
                      midX >= box.minX.value, midX < box.maxX.value, midY >= box.minY.value, midY < box.maxY.value else { continue }
                for c in [rect.background, rect.borderColor] where c.a > 0 {
                    #expect(isAccentInk(Hsla(h: c.h, s: c.s, l: c.l, a: c.a).toRgba()), "\(row.name): a fill keeps its own ink")
                }
            }
        }
    }

    @Test func pointingAtAWorkingRowTurnsItsTimeIntoStop() throws {
        final class Count { var stops = 0 }
        let count = Count()
        let chats = ["a", "b"].map { ChatSummary(id: UUID(), title: $0, updatedAt: Date()) }
        let other = chats[1].id.uuidString
        let window = try shown(chats) { chat in
            ChatRow(chat: chat, state: .running, time: "10:46", stop: { count.stops += 1 })
        }
        #expect(!has(window, "chat-stop-\(other)"))
        try window.hover(window.element(identifier: "chat-row-\(other)"))
        window.tick(); window.tick()
        #expect(has(window, "chat-stop-\(other)"))
        #expect(!has(window, "chat-time-\(other)"))
        // Still there with the pointer on the button itself.
        try window.hover(window.element(identifier: "chat-stop-\(other)"))
        window.tick(); window.tick()
        #expect(has(window, "chat-stop-\(other)"))
        try window.click(window.element(identifier: "chat-stop-\(other)"))
        #expect(count.stops == 1)
        window.exitPointer()
        window.tick(); window.tick()
        #expect(!has(window, "chat-stop-\(other)"))
    }

    @Test func voiceOverAndTheContextMenuOfferStop() async throws {
        try await withFixture(script: ["tokens": (0..<600).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 10]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            for how in ["menu", "voiceover"] {
                let chat = try #require(f.app.current)
                chat.send(how)
                let row = "chat-row-\(chat.id.uuidString)"
                try await until(window) { has(window, row) && f.app.runningChatIDs.contains(chat.id) }
                window.tick()
                if how == "menu" {
                    try window.rightClick(window.element(identifier: row))
                    try await until(window) { window.presentedMenu != nil }
                    try window.chooseMenuItem("Stop")
                } else {
                    let element = try window.element(identifier: row)
                    #expect(window.platformWindow.simulateAccessibilityRequest(.customAction(element.id, 0)))
                }
                #expect(await waitUntil { !chat.isGenerating }, "\(how)")
                f.app.newChat()
            }
        }
    }

    @Test func aChatKeepsItsSelectionWhenItChangesGroupAndArrowsStepOverHeadings() async throws {
        try await withFixture(script: ["tokens": (0..<600).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 10]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let older = ChatRecord(title: "Older", createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1),
                                   blocks: [.user(id: "u1", text: "older question")])
            try await f.chats.save(older)
            await f.app.refreshChatList()
            let chat = try #require(f.app.current)
            chat.send("go")
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            let row = "chat-row-\(chat.id.uuidString)"
            try await until(window) { has(window, row) && has(window, "chat-group-Working") }
            #expect(try frame(window, "chat-group-Working").minY.value < frame(window, row).minY.value)
            #expect(try window.element(identifier: row).frame.minY.value < frame(window, "chat-group-Idle").minY.value)
            chat.stop()
            #expect(await waitUntil { !chat.isGenerating })
            try await until(window) { !has(window, "chat-group-Working") }
            #expect(f.app.current?.id == chat.id)
            #expect(try window.element(identifier: row).frame.minY.value > frame(window, "chat-group-Idle").minY.value)
            // From the older chat, up: the chat above, not the heading.
            chat.send("again")
            try await until(window) { has(window, "chat-group-Working") }
            try window.click(window.element(identifier: "chat-row-\(older.id.uuidString)"))
            try await until(window) { f.app.current?.id == older.id }
            // Opening a chat puts the keyboard in the composer; a click on the open chat leaves it in the list.
            @MainActor func keyboardToList(on id: UUID) async throws {
                try await until(window) { (try? window.element(identifier: "composer").isFocused) == true }
                try window.click(window.element(identifier: "chat-row-\(id.uuidString)"))
                window.tick()
            }
            try await keyboardToList(on: older.id)
            window.typeKey(.upArrow)
            try await until(window) { f.app.current?.id == chat.id }
            try await keyboardToList(on: chat.id)
            window.typeKey(.downArrow)
            try await until(window) { f.app.current?.id == older.id }
            chat.stop()
        }
    }

    @Test func commandFOpensSearchAndEscapeClosesItAndRestoresTheList() async throws {
        try await withFixture(withModels: false) { f in
            for (title, at) in [("Bananas", 100.0), ("Apples", 200.0)] {
                try await f.chats.save(ChatRecord(title: title, createdAt: Date(timeIntervalSince1970: at),
                                                  updatedAt: Date(timeIntervalSince1970: at),
                                                  blocks: [.user(id: "u1", text: "about \(title.lowercased())")]))
            }
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            #expect(!has(window, "chat-search"))
            window.typeKey("f", modifierFlags: .command)
            try await until(window) { has(window, "chat-search") }
            window.tick()
            window.typeText("banana")
            try await until(window) { f.app.chatList.map(\.title) == ["Bananas"] }
            try await until(window) { has(window, "chat-group-1 chat") }
            window.typeKey(.escape)
            try await until(window) { !has(window, "chat-search") && f.app.chatList.count == 2 }
            #expect(f.app.searchText.isEmpty)
            // The icon opens it too, and its cross closes it.
            try window.click(window.element(identifier: "search-button"))
            try await until(window) { has(window, "chat-search") }
            try window.click(window.element(identifier: "chat-search-close"))
            try await until(window) { !has(window, "chat-search") }
        }
    }

    @Test func aChatWhoseAgentReachedItsLimitSaysSoInItsRow() async throws {
        try await withFixture(withModels: false) { f in
            let record = ChatRecord(title: "Ferries", createdAt: Date(), updatedAt: Date(),
                                    blocks: [.user(id: "u1", text: "which ferry")])
            try await f.chats.save(record)
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            let line = "chat-line-\(record.id.uuidString)"
            try await until(window) { has(window, line) }
            let before = try window.element(identifier: line).value
            f.app.agentLimitsReached[record.id] = ReachedLimit(
                kind: .claude, limit: AgentLimit(name: "5-hour limit", percent: 100, resetsAt: Date().addingTimeInterval(2)))
            try await until(window) { (try? window.element(identifier: line).value)??.hasPrefix("Claude limit reached") == true }
            // It starts again by itself.
            try await window.runUntil(timeout: .seconds(20)) { (try? window.element(identifier: line).value) == before }
        }
    }

    private static let slow: [String: Any] = ["tokens": (0..<900).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 10]

    /// Running chats are saved every 2 s with a new date: they must not trade places under the pointer.
    @Test func runningChatsKeepTheirOrderAndTimesAcrossSaves() async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let first = try #require(f.app.current)
            first.send("first")
            f.app.newChat()
            let second = try #require(f.app.current)
            second.send("second")
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            @MainActor func top(_ chat: ChatSession) throws -> Float { try frame(window, "chat-row-\(chat.id.uuidString)").minY.value }
            @MainActor func time(_ chat: ChatSession) throws -> String? { try window.element(identifier: "chat-time-\(chat.id.uuidString)").value }
            try await until(window) { has(window, "chat-row-\(first.id.uuidString)") && has(window, "chat-row-\(second.id.uuidString)") }
            #expect(try top(second) < top(first), "newest reply first")
            let started = try #require(f.app.replyStartTimes[first.id])
            // A reply that started yesterday shows yesterday, however often it is saved.
            f.app.replyStartTimes[first.id] = started.addingTimeInterval(-3 * 86400)
            window.tick()
            let shownBefore = try time(first)
            #expect(shownBefore != (try time(second)))
            for chat in [first, second, first] {
                f.app.persist(chat)
                await f.app.flushSaves()
                window.tick()
                #expect(try top(second) < top(first))
                #expect(try time(first) == shownBefore)
            }
            // A chat that needs you keeps its place too.
            f.app.approvalsChanged(first.id, waiting: true)
            f.app.approvalsChanged(second.id, waiting: true)
            window.tick()
            #expect(try top(second) < top(first))
            f.app.persist(first)
            await f.app.flushSaves()
            window.tick()
            #expect(try top(second) < top(first))
            #expect(try time(first) == shownBefore)
            first.stop(); second.stop()
        }
    }

    @Test func aWaitingRowNamesTheChatAheadOfIt() async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var chats: [ChatSession] = []
            for words in ["Receipts", "Photos", "Leases"] {
                f.app.newChat()
                let chat = try #require(f.app.current)
                chat.send(words)
                chats.append(chat)
                #expect(await waitUntil { f.app.turnLine.current != nil && f.app.turnLine.waiting.count == chats.count - 1 })
            }
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            @MainActor func line(_ chat: ChatSession) -> String? {
                (try? window.element(identifier: "chat-line-\(chat.id.uuidString)"))?.value
            }
            try await until(window) { line(chats[1]) == "Starts after Receipts" && line(chats[2]) == "Starts after Photos" }
            for chat in chats { chat.stop() }
        }
    }

    @Test func aChatWaitingForAModelShowsThatAndNotOldWords() async throws {
        try await withFixture(script: ["tokens": ["a"], "delayMs": 4000]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let chat = try #require(f.app.current)
            chat.send("go")
            chat.showWorking(.loading("Big Model"))
            // What the row had before the load began.
            chat.activity = ChatActivity(step: "An old step", doing: "Old words")
            let activity = f.app.rowActivity(chat)
            #expect(activity.step == nil)
            #expect(activity.doing == "Loading Big Model\u{2026}")
            chat.stop()
        }
    }

    @Test func streamingDoesNotWorkTheTitleOutAgain() async throws {
        try await withFixture(script: ["tokens": (0..<60).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 5]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let chat = try #require(f.app.current)
            chat.send("a title")
            #expect(chat.title == "a title")
            let computed = chat.titleComputations
            #expect(await waitUntil { !chat.isGenerating })
            #expect(chat.titleComputations == computed, "\(chat.titleComputations - computed) more while streaming")
            #expect(chat.title == "a title")
        }
    }

    @Test func headingsFollowTheSearchTheListWasLoadedFor() async throws {
        try await withFixture(withModels: false) { f in
            try await f.chats.save(ChatRecord(title: "Bananas", createdAt: Date(), updatedAt: Date(),
                                              blocks: [.user(id: "u1", text: "yellow")]))
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick()
            // Typed, and the search not yet run: the list is still the whole one.
            f.app.searchText = "ban"
            window.tick()
            #expect(has(window, "chat-group-Idle"))
            try await until(window) { has(window, "chat-group-1 chat") }
        }
    }

    @Test func aChangedLocaleWritesTheTimesAgain() async throws {
        try await withFixture(withModels: false) { f in
            let before = f.app.listDay
            NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
            #expect(await waitUntil { f.app.listDay > before })
        }
    }

    /// The sidebar itself with 1,000 chats: few rows are built, and groups only when chats or states change.
    @Test func aThousandChatsBuildFewRowsAndGroupOnlyOnChange() async throws {
        try await withFixture(withModels: false) { f in
            let chats = (0..<1000).map { ChatSummary(id: UUID(), title: "chat \($0)", updatedAt: Date(timeIntervalSince1970: Double(2000 - $0))) }
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick()
            f.app.chatList = chats
            window.tick(); window.tick()
            #expect(has(window, "chat-group-Idle"))
            let rows = try window.elements { $0.identifier?.hasPrefix("chat-row-") == true }.count
            #expect(rows > 0 && rows < 40, "\(rows) rows")
            let computed = f.app.chatListMemo.computations
            #expect(computed > 0)
            f.app.refreshListTimes()
            window.tick()
            f.app.openSearch()
            window.tick()
            f.app.closeSearch()
            window.tick()
            #expect(f.app.chatListMemo.computations == computed)
            f.app.approvalsChanged(chats[500].id, waiting: true)
            window.tick()
            #expect(f.app.chatListMemo.computations == computed + 1)
            #expect(has(window, "chat-group-Needs you"))
        }
    }

    /// A long or right-to-left title is cut short; the time beside it keeps its place.
    @Test(arguments: [String(repeating: "A very long title ", count: 8), String(repeating: "\u{5E9}\u{5DC}\u{5D5}\u{5DD} \u{5E2}\u{5D5}\u{5DC}\u{5DD} ", count: 8)])
    func aLongOrRightToLeftTitleLeavesTheTimeWhole(title: String) throws {
        let chats = [ChatSummary(id: UUID(), title: "a", updatedAt: Date()),
                     ChatSummary(id: UUID(), title: title, updatedAt: Date(), agent: .claude)]
        let window = try shown(chats) { ChatRow(chat: $0, time: "10:46 AM") }
        let short = try frame(window, "chat-time-\(chats[0].id.uuidString)")
        let long = try frame(window, "chat-time-\(chats[1].id.uuidString)")
        let row = try frame(window, "chat-row-\(chats[1].id.uuidString)")
        #expect(abs(long.size.width.value - short.size.width.value) < 0.5, "time cut to \(long.size.width.value)")
        #expect(abs(long.maxX.value - short.maxX.value) < 0.5)
        #expect(long.maxX.value <= row.maxX.value)
        let cloud = try frame(window, "chat-cloud-\(chats[1].id.uuidString)")
        #expect(cloud.size.width.value > 8 && cloud.maxX.value <= long.minX.value)
    }

    /// Rows never draw over the search field or take its clicks, scrolled or not.
    @Test func theListStartsBelowTheSearchField() async throws {
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick()
            f.app.chatList = (0..<60).map { ChatSummary(id: UUID(), title: "chat \($0)", updatedAt: Date()) }
            f.app.openSearch()
            for _ in 0..<3 { window.tick() }
            let first = try window.elements { $0.identifier?.hasPrefix("chat-row-") == true }.map(\.frame.minY.value).min()
            // Where the drawing has it: under the field (92), the pulled-up inset (6) and the heading (32).
            #expect(first == 130)
            let field = try frame(window, "chat-search")
            // The field's box is 32 high around its text.
            let bottom = (field.minY.value + field.maxY.value) / 2 + 16
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -230)
            for _ in 0..<3 { window.tick() }
            let rows = try window.elements { $0.identifier?.hasPrefix("chat-row-") == true && $0.visibleFrame.size.height.value > 0 }
            let cut = rows.filter { $0.visibleFrame.size.height.value < $0.frame.size.height.value - 1 }
            #expect(!cut.isEmpty, "scrolled")
            let top = try #require(rows.map(\.visibleFrame.minY.value).min())
            #expect(top >= bottom - 0.5, "rows from \(top), field to \(bottom)")
            // The field's lowest points are the field's.
            try window.click(window.element(identifier: "composer"))
            window.tick()
            #expect(try !window.element(identifier: "chat-search").isFocused)
            window.click(at: Point(x: Pixels((field.minX.value + field.maxX.value) / 2), y: Pixels(bottom - 1)))
            window.tick(); window.tick()
            #expect(try window.element(identifier: "chat-search").isFocused)
        }
    }

    private func saved(_ title: String, at seconds: Double) -> ChatRecord {
        let date = Date(timeIntervalSince1970: seconds)
        return ChatRecord(title: title, createdAt: date, updatedAt: date, blocks: [.user(id: "u1", text: "words")])
    }

    /// Every change of the search text shows the results from their top, and closing the search the list from its top.
    @Test func searchingAndClosingTheSearchShowTheListFromItsTop() async throws {
        try await withFixture(withModels: false) { f in
            for i in 0..<30 {
                let at = Date(timeIntervalSince1970: Double(10_000 - i))
                try await f.chats.save(ChatRecord(title: "chat \(i)", createdAt: at, updatedAt: at,
                                                  blocks: [.user(id: "u1", text: i % 2 == 1 ? "the ferry coffee" : "other words")]))
            }
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            @MainActor func y(_ id: String) -> Float? { try? frame(window, id).minY.value }
            @MainActor func settle() { for _ in 0..<3 { window.tick() } }
            @MainActor func search(_ text: String, finds count: Int) async throws {
                f.app.searchText = text
                #expect(await waitUntil { f.app.listQuery == text && f.app.chatList.count == count })
                settle()
            }
            settle()
            let top = try #require(y("chat-group-Idle"))
            f.app.openSearch()
            settle()
            let underField = try #require(y("chat-group-Idle"))
            try await search("ferry coffee", finds: 15)
            #expect(y("chat-group-15 chats") == underField)
            // Scrolled in the results, then the text changes without changing what is found.
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -230)
            settle()
            #expect(y("chat-group-15 chats") != underField, "scrolled")
            try await search("ferry", finds: 15)
            #expect(y("chat-group-15 chats") == underField)
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -230)
            settle()
            try window.click(window.element(identifier: "chat-search-close"))
            try await until(window) { !has(window, "chat-search") && f.app.chatList.count == 30 }
            settle()
            #expect(y("chat-group-Idle") == top)
            // Closed with nothing typed, scrolled.
            f.app.openSearch()
            settle()
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -230)
            settle()
            f.app.closeSearch()
            settle()
            #expect(y("chat-group-Idle") == top)
            // The text taken away with the field still open.
            f.app.openSearch()
            try await search("ferry", finds: 15)
            try await search("", finds: 30)
            #expect(y("chat-group-Idle") == underField)
        }
    }

    /// Without a search, a chat saved or added keeps the reader's place.
    @Test func aSavedOrNewChatLeavesAScrolledListWhereItIs() async throws {
        try await withFixture(withModels: false) { f in
            var records: [ChatRecord] = []
            for i in 0..<30 {
                records.append(saved("chat \(i)", at: Double(10_000 - i)))
                try await f.chats.save(records[i])
            }
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -600)
            for _ in 0..<3 { window.tick() }
            let read = "chat-row-\(records[14].id.uuidString)"
            let before = try frame(window, read).minY.value
            try await f.chats.save(saved("added", at: 20_000))
            records[25].updatedAt = Date(timeIntervalSince1970: 30_000)
            try await f.chats.save(records[25])
            await f.app.refreshChatList()
            for _ in 0..<3 { window.tick() }
            #expect(try frame(window, read).minY.value == before)
        }
    }

    /// A list at its top stays there, so what comes above its first row is seen: a running chat's new group, and a
    /// changed chat at the top of its group.
    @Test func aChatAboveTheFirstRowIsSeenInAListAtItsTop() async throws {
        try await withFixture(script: ["tokens": (0..<600).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 10]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var records: [ChatRecord] = []
            for i in 0..<30 {
                records.append(saved("chat \(i)", at: Double(10_000 - i)))
                try await f.chats.save(records[i])
            }
            await f.app.refreshChatList()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            let top = try frame(window, "chat-group-Idle").minY.value
            @MainActor func height(_ id: UUID) -> Float {
                (try? window.element(identifier: "chat-row-\(id.uuidString)"))?.visibleFrame.size.height.value ?? 0
            }
            records[25].updatedAt = Date()
            try await f.chats.save(records[25])
            await f.app.refreshChatList()
            for _ in 0..<3 { window.tick() }
            #expect(height(records[25].id) > 40)
            #expect(try frame(window, "chat-group-Idle").minY.value == top)
            let chat = try #require(f.app.current)
            chat.send("go")
            try await until(window) {
                f.app.runningChatIDs.contains(chat.id) && f.app.listedChats.contains { $0.id == chat.id }
            }
            for _ in 0..<3 { window.tick() }
            #expect(height(chat.id) > 40)
            #expect((try? frame(window, "chat-group-Working").minY.value) == top)
            chat.stop()
            try await until(window) { !chat.isGenerating && !has(window, "chat-group-Working") }
            // Scrolled away from the top, the group comes and the reader's place is kept.
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -600)
            for _ in 0..<3 { window.tick() }
            let read = "chat-row-\(records[14].id.uuidString)"
            let before = try frame(window, read).minY.value
            chat.send("again")
            try await until(window) { f.app.runningChatIDs.contains(chat.id) }
            for _ in 0..<3 { window.tick() }
            #expect(try frame(window, read).minY.value == before)
            chat.stop()
        }
    }

    @Test func aNewDayWritesTheTimesAgain() async throws {
        try await withFixture(withModels: false) { f in
            let before = f.app.listDay
            NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
            #expect(await waitUntil { f.app.listDay > before })
        }
    }

    /// A running chat's words change often; only its own row is built again.
    @Test func aRunningChatsChangeRebuildsOnlyItsRow() throws {
        final class Count { var reads = [0, 0] }
        let live = [Live(), Live()]
        let count = Count()
        let chats = ["a", "b"].map { ChatSummary(id: UUID(), title: $0, updatedAt: Date()) }
        let window = try shown(chats) { chat in
            let i = chat.title == "a" ? 0 : 1
            return ChatRow(chat: chat, state: .running, live: { count.reads[i] += 1; return ChatActivity(doing: live[i].doing) })
        }
        let before = count.reads
        live[1].doing = "two"
        window.tick(); window.tick()
        #expect(try window.element(identifier: "chat-line-\(chats[1].id.uuidString)").value == "two")
        #expect(count.reads[0] == before[0], "the other row was not built again")
        #expect(count.reads[1] > before[1])
    }

    @Test func aThousandChatsBuildOnlyTheRowsInView() throws {
        let chats = (0..<1000).map { ChatSummary(id: UUID(), title: "chat \($0)", updatedAt: Date()) }
        final class Count { var rows = Set<UUID>() }
        let count = Count()
        let window = try shown(chats) { chat in
            count.rows.insert(chat.id)
            return ChatRow(chat: chat)
        }
        count.rows = []
        window.resize(to: Size(width: Pixels(280), height: Pixels(400)))
        window.tick(); window.tick()
        #expect(!count.rows.isEmpty && count.rows.count < 40, "\(count.rows.count) rows built")
    }
}
