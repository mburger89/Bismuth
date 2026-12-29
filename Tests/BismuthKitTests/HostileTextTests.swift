@testable import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// What a chat's own words may do to the list, the title bar, the terminal and the phone.
@MainActor
@Suite struct HostileTextTests {
    static let marks = String(repeating: "\u{301}", count: 5_000)
    static let first = "In\u{202E}voice \u{2066}x\u{1B} a\(marks)"
    static let safe = "In\\u{202E}voice \\u{2066}x\\e a" + String(repeating: "\u{301}", count: 6)

    private func record() -> ChatRecord {
        ChatRecord(blocks: [.user(id: "u1", text: Self.first),
                            .assistant(id: "a1", text: "The \u{202E}needle\u{1B} is here", modelName: "m")])
    }

    @Test func theListTheTitleAndASearchShowItSafely() async throws {
        try await withFixture(withModels: false) { f in
            let record = record()
            try await f.chats.save(record)
            await f.app.refreshChatList()
            let row = try #require(f.app.chatList.first)
            #expect(row.title == Self.safe)
            #expect(row.preview == "The \\u{202E}needle\\e is here")

            f.app.searchText = "needle"
            #expect(await waitUntil { f.app.chatList.first?.match != nil })
            let found = try #require(f.app.chatList.first)
            let line = ChatRowText.line(state: .idle, activity: nil, preview: found.preview, match: found.match, saveFailed: false)
            let bold = try #require(line.bold)
            #expect(String(Array(line.text)[bold]) == "needle")
            #expect(line.text.contains("\\u{202E}needle\\e"))

            await f.app.open(record.id)
            let session = try #require(f.app.current)
            #expect(TitleIsland.title(session.shownTitle) == Self.safe)
            // What is saved stays as typed.
            #expect(session.title == record.title)
            #expect(try await f.chats.load(record.id).title == record.title)
        }
    }

    @Test func theTerminalAndThePhoneGetTheSafeTitle() async throws {
        try await withServer(selectModel: false) { f, _, path in
            let record = record()
            try await f.chats.save(record)
            await f.app.refreshChatList()
            await f.app.open(record.id)
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.first?.title == Self.safe)
            guard case .snapshot(let snapshot)? = await client.request(.attach(lastBlocks: 20)) else { Issue.record("no snapshot"); return }
            #expect(snapshot.title == Self.safe)
        }
    }

    @Test func thePlanStepInARowIsSafe() async throws {
        try await withFixture(withModels: false) { f in
            f.app.newChat()
            let session = try #require(f.app.current)
            session.activity.step = "Read \u{202E}fdp.exe\nnow"
            #expect(f.app.rowActivity(session).step == "Read \\u{202E}fdp.exe\\nnow")
        }
    }

    @Test func unchangedChatsAreNotWorkedOutAgain() async throws {
        try await withFixture(withModels: false) { f in
            for i in 0..<200 {
                try await f.chats.save(ChatRecord(title: "Chat \(i)", blocks: seedBlocks(2)))
            }
            await f.app.refreshChatList()
            let made = f.app.shownChats.computations
            #expect(made == 400)
            for key in 1...10 {
                f.app.searchText = String("question 0".prefix(key))
                await f.app.refreshChatList(chatsChanged: false)
            }
            f.app.searchText = ""
            for _ in 0..<10 { await f.app.refreshChatList() }
            _ = await f.app.allChats()
            #expect(f.app.shownChats.computations == made)

            var changed = try #require(await f.chats.list().first)
            var record = try await f.chats.load(changed.id)
            record.blocks.append(.assistant(id: "new", text: "a new last line", modelName: "m"))
            try await f.chats.save(record)
            await f.app.refreshChatList()
            changed = try #require(f.app.chatList.first { $0.id == changed.id })
            #expect(changed.preview == "a new last line")
            #expect(f.app.shownChats.computations == made + 1)

            await f.app.delete(changed.id)
            #expect(f.app.shownChats.kept == 199)
        }
    }

    @Test func noMarkLandsOnASpellingAcrossTheMatch() {
        for range in [1..<3, 0..<1] {
            let match = SearchMatch(text: "\u{202E}\u{301}x", range: range)
            let chat = ChatSummary(id: UUID(), title: "", updatedAt: Date(), match: match)
            #expect(ShownChats().shown(chat).match?.text == "\\u{202E}x")
        }
    }

    @Test func theRowsCutKeepsSpellingsWhole() throws {
        let text = "aaaa\\u{202E}bbbbbbbbbbbbNEEDLE"
        let match = SearchMatch(text: text, range: 24..<30)
        let line = ChatRowText.line(state: .idle, activity: nil, preview: "", match: match, saveFailed: false)
        #expect(line.text == "\u{2026}\\u{202E}bbbbbbbbbbbbNEEDLE")
        #expect(String(Array(line.text)[try #require(line.bold)]) == "NEEDLE")
    }

    @Test func aSpellingAtTheStartLeavesNothingOut() {
        // The cut falls in the spelling and moves back to the start.
        let text = "\\u{202E}" + String(repeating: "b", count: 12) + "NEEDLE"
        let line = ChatRowText.line(state: .idle, activity: nil, preview: "", match: SearchMatch(text: text, range: 20..<26),
                                    saveFailed: false)
        #expect(line.text == text)
        #expect(line.bold == 20..<26)
    }

    @Test func aDeletedChatsWordsAreNotKept() {
        let shown = ShownChats()
        let chat = ChatSummary(id: UUID(), title: Self.first, updatedAt: Date())
        _ = shown.shown(chat)
        shown.forget(chat.id)
        // A list read before the delete still names it.
        #expect(shown.shown(chat).title == Self.safe)
        #expect(shown.kept == 0)
    }

    @Test func theTitleBarShowsTheSafeTitle() async throws {
        try await withFixture(withModels: false) { f in
            let record = record()
            try await f.chats.save(record)
            await f.app.refreshChatList()
            await f.app.open(record.id)
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(60))) { VStack { TitleIsland(app: f.app) } }
            window.tick()
            #expect(try window.element(identifier: "chat-title").value == Self.safe)
        }
    }

    @Test func modelAndAttachmentNamesAreSpelledWhereTheyAreShown() async throws {
        try await withFixture(withModels: false) { f in
            let name = "evil\u{202E}fdp.model"
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("evil.gguf"), name: name)
            await f.app.refreshModels()
            let model = try #require(f.app.models.first)
            #expect(model.displayName.contains("\u{202E}"), "what is kept stays as it is")
            await f.app.select(model: model)
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            session.ui.composer.attach(data: ComposerImageTests.png(), typeHint: "image/png", name: "a\u{202E}gnp.exe")
            #expect(await waitUntil { session.ui.composer.attachments.count == 1 })
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick()
            window.tick()
            let chip = try #require(session.ui.composer.attachments.first)
            let shownChip = try window.element(identifier: "attachment-chip-\(chip.id.uuidString)")
            #expect(shownChip.label == VisibleText.label(chip.name))
            let remove = try window.element(identifier: "attachment-remove-\(chip.id.uuidString)")
            #expect(remove.label == "Remove \(VisibleText.label(chip.name))")
            let picker = try window.element(identifier: "model-picker")
            #expect(picker.label?.contains("\u{202E}") == false && picker.label?.contains("\\u{202E}") == true, "\(picker.label ?? "nil")")
        }
    }

    @Test func aWaitingChatNamesTheOtherSafely() async throws {
        try await withFixture(script: ["replies": [(0..<60).map { "a\($0) " }, ["second"]], "delayMs": 50]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let first = try #require(f.app.current)
            first.send(Self.first)
            #expect(await waitUntil { f.app.turnLine.current != nil })
            f.app.newChat()
            let second = try #require(f.app.current)
            second.send("two")
            #expect(f.app.rowActivity(second).waitsFor == Self.safe)
            first.stop()
            second.stop()
        }
    }

    @Test func aSwitchToAHostileChatTellsItsSafeTitle() async throws {
        try await withServer(selectModel: false) { f, _, path in
            let record = record()
            try await f.chats.save(record)
            await f.app.refreshChatList()
            let client = try TestClient(path: path)
            _ = await client.hello()
            _ = await client.request(.attach(lastBlocks: 20))
            await f.app.open(record.id)
            let event = await client.waitForEvent { if case .chatSwitched = $0 { true } else { false } }
            guard case .chatSwitched(_, let title)? = event else { Issue.record("no chatSwitched"); return }
            #expect(title == Self.safe)
        }
    }
}
