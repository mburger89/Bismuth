import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The chats folder, made to refuse writes (as a full disk does) and working again.
@MainActor
private func setWritable(_ f: AppFixture, _ on: Bool) throws {
    try FileManager.default.setAttributes([.posixPermissions: on ? 0o700 : 0o500],
                                          ofItemAtPath: f.root.appendingPathComponent("chats").path)
}

@MainActor
private func ready(_ f: AppFixture) async throws -> ChatSession {
    await f.app.refreshModels()
    await f.app.select(model: try f.model(AppFixture.small))
    return try #require(f.app.current)
}

private func userTexts(_ blocks: [ChatBlock]) -> [String] {
    blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
}

private func userTexts(_ record: ChatRecord) -> [String] {
    record.blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
}

/// Runs `body` over a fixture and makes its chats folder writable again before it is removed.
@MainActor
private func withDisk(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
                      _ body: (AppFixture) async throws -> Void) async throws {
    try await withFixture(script: script) { f in
        defer { try? setWritable(f, true) }
        try await body(f)
    }
}

@MainActor private let slow: [String: Any] = ["tokens": Array(repeating: "tok ", count: 100), "delayMs": 10]

/// A chat that can't be saved must not be lost by leaving it.
@MainActor
@Suite struct UnsavedChatTests {
    @Test func aReplyThatCouldNotBeSavedIsThereOnReopening() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("saved")
            try setWritable(f, false)
            await f.send("not saved")
            f.app.newChat()
            await f.app.flushSaves()
            await f.app.open(chat.id)
            #expect(userTexts(f.app.current?.log.blocks ?? []) == ["saved", "not saved"])
            #expect(f.app.saveFailedChatIDs.contains(chat.id))
        }
    }

    @Test func aBackgroundReplyThatCouldNotBeSavedIsKept() async throws {
        try await withDisk(script: slow) { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            chat.send("go")
            f.app.newChat()
            #expect(await waitUntil(timeout: .seconds(30)) { !chat.isGenerating })
            await f.app.flushSaves()
            #expect(f.app.sessionFor(chat.id) === chat)
        }
    }

    @Test func aNewChatThatWasNeverSavedKeepsItsRowEverywhere() async throws {
        try await withDisk { f in
            let older = try await ready(f)
            await f.send("older")
            f.app.newChat()
            try setWritable(f, false)
            await f.send("never saved")
            let chat = try #require(f.app.current)
            await f.app.open(older.id)
            await f.app.flushSaves()
            #expect(await waitUntil { f.app.chatList.map(\.id) == [chat.id, older.id] })
            #expect(await f.app.allChats().map(\.id).contains(chat.id), "the terminal and the phone list these")
            f.app.searchText = "never"
            #expect(await waitUntil { f.app.chatList.map(\.id) == [chat.id] })
            f.app.searchText = ""
            await f.app.open(chat.id)
            #expect(f.app.current === chat)
        }
    }

    @Test func openingTheChatSavesItOnceTheFolderWorksAndKeepsItsPlace() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            await f.send("kept")
            f.app.newChat()
            await f.send("newer")
            let newer = try #require(f.app.current)
            try setWritable(f, true)
            await f.send("newest")
            await f.app.open(chat.id)
            await f.app.flushSaves()
            let record = try await f.chats.load(chat.id)
            #expect(userTexts(record) == ["kept"])
            #expect(f.app.saveFailedChatIDs.isEmpty)
            #expect(await waitUntil { f.app.chatList.map(\.id) == [newer.id, chat.id] }, "saving again is not a change")
            f.app.newChat()
            await f.app.flushSaves()
            #expect(f.app.sessionFor(chat.id) == nil, "saved, so it goes like any other")
        }
    }

    @Test func theSaveIsTriedAgainOnItsOwnWhileAChatIsUnsaved() async throws {
        try await withDisk { f in
            f.app.saveRetryInterval = .milliseconds(30)
            let chat = try await ready(f)
            #expect(f.app.saveRetry == nil, "no timer while everything is saved")
            try setWritable(f, false)
            await f.send("later")
            f.app.newChat()
            await f.app.flushSaves()
            let revision = f.app.chatsRevision
            try await Task.sleep(for: .milliseconds(150))
            await f.app.flushSaves()
            #expect(f.app.chatsRevision == revision, "a retry that fails again changes no list")
            #expect(chat.log.blocks.filter { if case .notice(_, .error, _) = $0 { true } else { false } }.count == 1)
            try setWritable(f, true)
            #expect(await waitUntil { f.app.saveFailedChatIDs.isEmpty && f.app.sessionFor(chat.id) == nil })
            #expect(f.app.saveRetry == nil)
            #expect(userTexts(try await f.chats.load(chat.id)) == ["later"])
        }
    }

    @Test func theTerminalAndThePhoneSayItCouldNotBeSaved() async throws {
        try await withServer { f, _, path in
            defer { try? setWritable(f, true) }
            let chat = try #require(f.app.current)
            try setWritable(f, false)
            await f.send("never saved")
            f.app.newChat()
            await f.app.flushSaves()
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(rows.first { $0.id == chat.id }?.state == .saveFailed)
            #expect(await client.request(.open(chatID: chat.id)) == .ok)
            #expect(f.app.current === chat)
            #expect(await client.request(.delete(chatID: chat.id)) == .ok)
            guard case .chats(let after)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(!after.contains { $0.id == chat.id })
        }
    }

    @Test func deletingAnUnsavedChatRemovesItForGood() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            await f.send("gone")
            f.app.newChat()
            await f.app.delete(chat.id)
            #expect(f.app.chatList.isEmpty)
            #expect(f.app.saveFailedChatIDs.isEmpty)
            #expect(f.app.sessionFor(chat.id) == nil)
            #expect(f.app.saveRetry == nil, "no more tries")
            try setWritable(f, true)
            await f.app.shutdown()
            #expect((try? await f.chats.load(chat.id)) == nil)
        }
    }

    @Test func quittingSavesWhatFailed() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            await f.send("at quit")
            f.app.newChat()
            try setWritable(f, true)
            await f.app.shutdown()
            let record = try await f.chats.load(chat.id)
            #expect(userTexts(record) == ["at quit"])
        }
    }

    @Test func leavingARunningReplyWhoseSaveFailedKeepsIt() async throws {
        try await withDisk(script: slow) { f in
            f.app.autosaveInterval = .milliseconds(50)
            let chat = try await ready(f)
            try setWritable(f, false)
            chat.send("running")
            #expect(await waitUntil { f.app.saveFailedChatIDs.contains(chat.id) })
            f.app.newChat()
            await f.app.open(chat.id)
            #expect(f.app.current === chat)
            f.app.newChat()
            #expect(await waitUntil(timeout: .seconds(30)) { !chat.isGenerating })
            await f.app.flushSaves()
            await f.app.open(chat.id)
            #expect(f.app.current === chat)
        }
    }

    @Test func queuedMessagesOfAnUnsavedChatAreSentAndKept() async throws {
        try await withDisk(script: slow) { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            chat.send("first")
            #expect(chat.submit("second", images: []) == .queued("q1"))
            f.app.newChat()
            #expect(await waitUntil(timeout: .seconds(60)) { !chat.isGenerating && chat.queue.isEmpty && userTexts(chat.log.blocks).count == 2 })
            await f.app.flushSaves()
            #expect(f.app.sessionFor(chat.id) === chat)
            try setWritable(f, true)
            await f.app.shutdown()
            let record = try await f.chats.load(chat.id)
            #expect(userTexts(record) == ["first", "second"])
        }
    }
}

/// What was typed and not sent stays with its chat until the app quits.
@MainActor
@Suite struct UnsentInputTests {
    /// A saved chat left for a new one and opened again.
    private func leaveAndReturn(_ f: AppFixture, _ id: UUID) async throws -> ChatSession {
        f.app.newChat()
        await f.app.flushSaves()
        await f.app.open(id)
        return try #require(f.app.current)
    }

    @Test func aMessageDraftAndItsPictureStay() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("hi")
            chat.ui.composer.draft = "half a thought"
            let file = try f.app.attachmentStore.save(Data([1, 2, 3]), ext: "png", chatID: chat.id)
            chat.ui.composer.attachments = [ImageAttachment(name: "i.png", file: file, pixelWidth: 1, pixelHeight: 1, byteCount: 3)]
            let back = try await leaveAndReturn(f, chat.id)
            #expect(back.ui.composer.draft == "half a thought")
            #expect(back.ui.composer.attachments.map(\.file) == [file])
        }
    }

    @Test func anOpenEditStays() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("hi")
            chat.ui.editingID = "u1"
            chat.ui.editDraft = "hi there"
            let back = try await leaveAndReturn(f, chat.id)
            #expect(back.ui.editingID == "u1")
            #expect(back.ui.editDraft == "hi there")
        }
    }

    @Test func aTaskCardDraftStays() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("hi")
            chat.ui.setCardDraft("task-goal-text", "not saved yet")
            let back = try await leaveAndReturn(f, chat.id)
            #expect(back.ui.cardDraft("task-goal-text") == "not saved yet")
        }
    }

    @Test func aChatWithNothingTypedIsDropped() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("hi")
            chat.ui.composer.draft = "  \n"
            f.app.newChat()
            await f.app.flushSaves()
            #expect(f.app.sessionFor(chat.id) == nil)
        }
    }

    @Test func deletingAChatDropsWhatWasTyped() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            await f.send("hi")
            chat.ui.composer.draft = "secret"
            f.app.newChat()
            await f.app.delete(chat.id)
            #expect(f.app.sessionFor(chat.id) == nil)
        }
    }
}

/// Holds every save until released.
private actor Gate {
    private(set) var held = 0
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        guard !open else { return }
        held += 1
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        for one in waiting { one.resume() }
        waiting = []
    }
}

@MainActor
private func window(_ f: AppFixture) throws -> TestWindow {
    let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
    window.tick()
    window.tick()
    return window
}

/// The second line of a chat's row, nil when it has none.
@MainActor
private func line(_ window: TestWindow, _ id: UUID) -> String? {
    window.tick()
    window.tick()
    return (try? window.element(identifier: "chat-line-\(id.uuidString)"))?.value
}

@MainActor
private func top(_ window: TestWindow, _ id: UUID) throws -> Float {
    try window.element(identifier: "chat-row-\(id.uuidString)").frame.minY.value
}

/// A chat with a message, left open.
@MainActor
private func saved(_ f: AppFixture) async throws -> ChatSession {
    let chat = try await ready(f)
    await f.send("hi")
    return chat
}

/// A chat with nothing sent but something typed gets its own row in the window.
@MainActor
@Suite struct DraftRowTests {
    @Test func twoDraftsInTwoChatsHaveTheirOwnRows() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let first = try #require(f.app.current)
            first.ui.composer.draft = "the first\ndraft"
            f.app.newChat()
            let second = try #require(f.app.current)
            #expect(second !== first, "New chat is always fresh")
            #expect(second.ui.composer.draft.isEmpty)
            second.ui.composer.draft = "the second"
            await f.app.open(old.id)
            let view = try window(f)
            #expect(line(view, first.id) == "Draft: the first draft")
            #expect(line(view, second.id) == "Draft: the second")
            #expect(try top(view, second.id) < top(view, first.id), "newest first")
            #expect(await f.app.allChats().map(\.id) == [old.id], "the terminal and the phone list these")

            await f.app.open(first.id)
            #expect(f.app.current === first)
            #expect(first.ui.composer.draft == "the first\ndraft")
            first.ui.composer.draft = ""
            await f.app.open(old.id)
            #expect(line(view, first.id) == nil, "emptied and left")
            #expect(f.app.sessionFor(first.id) == nil)

            await f.app.delete(second.id)
            #expect(line(view, second.id) == nil)
            #expect(f.app.sessionFor(second.id) == nil)
        }
    }

    @Test func aDraftWhoseWordsAreDeletedLosesItsRowOnNewChat() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.draft = "hello"
            await f.app.open(old.id)
            await f.app.open(chat.id)
            let view = try window(f)
            #expect(line(view, chat.id) == "Draft: hello")
            chat.ui.composer.draft = ""
            f.app.newChat()
            #expect(f.app.current?.id == chat.id)
            #expect(line(view, chat.id) == nil)
        }
    }

    @Test func aSearchFindsADraftsWholeTextAndMarksTheWords() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.draft = String(repeating: "filler ", count: 100) + "the Needle\nis here"
            await f.app.open(old.id)
            @MainActor func search(_ query: String) async -> ChatSummary? {
                f.app.searchText = query
                #expect(await waitUntil { f.app.listQuery == query })
                return f.app.listedChats.first { $0.id == chat.id }
            }
            let match = try #require(await search("needle")?.match)
            #expect(String(Array(match.text)[match.range]) == "Needle")
            #expect(match.text.contains("is here"))
            #expect(await search("Draft") == nil, "the row\u{2019}s own word is not the chat\u{2019}s")
            #expect(await search("filler")?.match != nil)
        }
    }

    @Test func aDraftThatIsSentBecomesAnOrdinaryRow() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.draft = "hello"
            await f.app.open(old.id)
            let view = try window(f)
            #expect(line(view, chat.id) == "Draft: hello")
            await f.app.open(chat.id)
            chat.ui.composer.draft = ""
            await f.send("hello")
            await f.app.open(old.id)
            let words = line(view, chat.id)
            #expect(words != nil && words?.hasPrefix("Draft:") == false)
        }
    }

    @Test func picturesAloneAreCounted() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.attachments = try (0..<2).map { _ in
                let file = try f.app.attachmentStore.save(Data([1, 2, 3]), ext: "png", chatID: chat.id)
                return ImageAttachment(name: "i.png", file: file, pixelWidth: 1, pixelHeight: 1, byteCount: 3)
            }
            await f.app.open(old.id)
            #expect(line(try window(f), chat.id) == "Draft: 2 pictures")
        }
    }

    @Test func aTaskCardInAChatWithNoMessageIsKept() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.updateCard { $0.goal = CardLine(text: "ship it", by: .user) }
            await f.app.open(old.id)
            #expect(f.app.sessionFor(chat.id) === chat)
            #expect(line(try window(f), chat.id) == "Draft: ship it")
        }
    }

    @Test func aLeftChatWhosePictureCouldNotBeReadGoes() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.host = chat
            chat.ui.composer.attach(data: Data("no picture".utf8), typeHint: nil, name: nil)
            await f.app.open(old.id)
            #expect(await waitUntil { chat.ui.composer.pending == 0 })
            #expect(await waitUntil { f.app.sessionFor(chat.id) == nil })
            #expect(line(try window(f), chat.id) == nil)
        }
    }

    @Test func aPictureStillBeingReadIsKeptWhenItsNewChatIsLeft() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            chat.ui.composer.host = chat
            chat.ui.composer.attach(data: ComposerImageTests.png(), typeHint: "image/png", name: "a.png")
            await f.app.open(old.id)
            #expect(await waitUntil { chat.ui.composer.pending == 0 })
            #expect(f.app.sessionFor(chat.id) === chat)
            let picture = try #require(chat.ui.composer.attachments.first)
            #expect(FileManager.default.fileExists(atPath: f.app.attachmentStore.url(chatID: chat.id, file: picture.file).path))
            #expect(line(try window(f), chat.id) == "Draft: 1 picture")
        }
    }

    @Test func aPictureStillBeingReadIsThereOnReturningToASavedChat() async throws {
        try await withDisk { f in
            let chat = try await saved(f)
            chat.ui.composer.host = chat
            chat.ui.composer.attach(data: ComposerImageTests.png(), typeHint: "image/png", name: "a.png")
            f.app.newChat()
            #expect(await waitUntil { chat.ui.composer.pending == 0 })
            await f.app.open(chat.id)
            let picture = try #require(f.app.current?.ui.composer.attachments.first)
            #expect(FileManager.default.fileExists(atPath: f.app.attachmentStore.url(chatID: chat.id, file: picture.file).path))
        }
    }

    @Test func aPictureSentWhileStillBeingReadIsSentAfterLeaving() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            // The test keeps no hold on the chat: in the app only the list of open chats does.
            @MainActor func sendAndName() throws -> UUID {
                let chat = try #require(f.app.current)
                chat.ui.composer.host = chat
                chat.ui.composer.attach(data: ComposerImageTests.png(), typeHint: "image/png", name: "a.png")
                chat.ui.composer.send()
                return chat.id
            }
            let id = try sendAndName()
            await f.app.open(old.id)
            func pictures() async -> [ImageAttachment] {
                let blocks = (try? await f.chats.load(id))?.blocks ?? []
                return blocks.reduce(into: []) { found, block in
                    if case .user(_, _, let images) = block { found += images }
                }
            }
            var sent: [ImageAttachment] = []
            for _ in 0..<300 where sent.isEmpty {
                sent = await pictures()
                try await Task.sleep(for: .milliseconds(10))
            }
            let picture = try #require(sent.first)
            #expect(FileManager.default.fileExists(atPath: f.app.attachmentStore.url(chatID: id, file: picture.file).path))
        }
    }

    @Test func pickingAnAgentGivesTheNewOpenChatNoDraftRow() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            old.ui.composer.host = old
            old.ui.composer.attach(data: ComposerImageTests.png(), typeHint: "image/png", name: "a.png")
            #expect(await waitUntil { old.ui.composer.pending == 0 })
            f.app.agentsOn = true
            f.app.choose(ChatAgent(kind: .claude, model: "opus", modelName: ""))
            #expect(f.app.current !== old)
            #expect(f.app.current?.ui.composer.attachments.count == 1)
            #expect(f.app.draftRows.isEmpty)
        }
    }

    @Test func aDraftsRowSpellsOutHiddenCharacters() async throws {
        try await withDisk { f in
            let old = try await saved(f)
            f.app.newChat()
            let chat = try #require(f.app.current)
            let typed = "pay \u{202E}txt.exe"
            chat.ui.composer.draft = typed
            await f.app.open(old.id)
            let shown = line(try window(f), chat.id)
            #expect(shown == VisibleText.label("Draft: \(typed)"))
            #expect(shown?.unicodeScalars.contains("\u{202E}") == false)
        }
    }

    @Test func aChatThatWaitsForAnOKSaysSoEvenUnsaved() {
        let line = ChatRowText.line(state: .awaitingApproval, activity: nil, preview: "p", match: nil, saveFailed: true)
        #expect(line.text == "Needs your OK")
    }

    @Test func theTerminalsNewChatLeavesADraftAlone() async throws {
        try await withServer { f, _, path in
            let chat = try #require(f.app.current)
            chat.ui.composer.draft = "mine"
            chat.permissionLevel = .fullAccess
            let client = try TestClient(path: path)
            _ = await client.hello()
            #expect(await client.request(.newChat) == .ok)
            let fresh = try #require(f.app.current)
            #expect(fresh !== chat)
            #expect(fresh.permissionLevel == nil)
            #expect(fresh.ui.composer.draft.isEmpty)
            #expect(chat.ui.composer.draft == "mine" && chat.permissionLevel == .fullAccess)
            guard case .chats(let rows)? = await client.request(.chats) else { Issue.record("no chats"); return }
            #expect(!rows.contains { $0.id == chat.id }, "a draft is the window's")
        }
    }
}

/// The order of saves, retries and deletes.
@MainActor
@Suite struct SaveOrderTests {
    @Test func aRetryDuringANewerSaveKeepsTheNewTime() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            await f.send("one")
            try setWritable(f, true)
            try await Task.sleep(for: .milliseconds(100))
            let between = Date()
            try await Task.sleep(for: .milliseconds(100))
            let gate = Gate()
            f.app.beforeSave = { _ in await gate.pass() }
            f.app.persist(chat)
            while await gate.held == 0 { try await Task.sleep(for: .milliseconds(5)) }
            await f.app.open(chat.id)   // asks for a retry while the newer save is being written
            await gate.release()
            await f.app.flushSaves()
            #expect(try await f.chats.load(chat.id).updatedAt > between)
        }
    }

    @Test func aChatDeletedWhileItIsBeingSavedStaysDeleted() async throws {
        try await withDisk { f in
            let chat = try await saved(f)
            let gate = Gate()
            f.app.beforeSave = { _ in await gate.pass() }
            f.app.persist(chat)
            while await gate.held == 0 { try await Task.sleep(for: .milliseconds(5)) }
            f.app.newChat()
            let deleting = Task { await f.app.delete(chat.id) }
            try await Task.sleep(for: .milliseconds(50))
            await gate.release()
            await deleting.value
            await f.app.flushSaves()
            #expect((try? await f.chats.load(chat.id)) == nil)
            #expect(f.app.chatList.isEmpty)
            #expect(f.app.saveFailedChatIDs.isEmpty && f.app.saveRetry == nil)
        }
    }

    @Test func severalUnsavedChatsAreAllSavedLater() async throws {
        try await withDisk { f in
            f.app.saveRetryInterval = .milliseconds(30)
            let first = try await ready(f)
            try setWritable(f, false)
            await f.send("first")
            f.app.newChat()
            await f.send("second")
            let second = try #require(f.app.current)
            f.app.newChat()
            await f.app.flushSaves()
            #expect(f.app.saveFailedChatIDs == [first.id, second.id])
            try setWritable(f, true)
            #expect(await waitUntil { f.app.saveFailedChatIDs.isEmpty && f.app.saveRetry == nil })
            #expect(userTexts(try await f.chats.load(first.id)) == ["first"])
            #expect(userTexts(try await f.chats.load(second.id)) == ["second"])
        }
    }

    @Test func theSaveNoticeGoesWhenASaveWorks() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            @MainActor func notices() -> Int {
                chat.log.blocks.count { if case .notice(_, .error, _) = $0 { true } else { false } }
            }
            try setWritable(f, false)
            await f.send("one")
            #expect(notices() == 1)
            try setWritable(f, true)
            await f.send("two")
            #expect(notices() == 0)
            let record = try await f.chats.load(chat.id)
            #expect(!record.blocks.contains { if case .notice(_, .error, _) = $0 { true } else { false } })
        }
    }
}

/// Quitting while a chat can't be saved.
@MainActor
@Suite struct UnsavedQuitTests {
    private static let one = "1 chat couldn\u{2019}t be saved. Quitting loses its newest messages."

    @Test func theWindowAsksAndCancelKeepsTheApp() async throws {
        try await withDisk { f in
            _ = try await ready(f)
            try setWritable(f, false)
            await f.send("unsaved")
            let view = try window(f)
            for (button, quits) in [("Cancel", false), ("Quit Anyway", true)] {
                let answer = Task { await f.app.mayQuit() }
                try await view.runUntil { view.presentedAlert != nil }
                #expect(view.presentedAlert?.title == Self.one)
                #expect(view.presentedAlert?.buttons.map(\.title) == ["Quit Anyway", "Cancel"])
                try view.respondToAlert(button: button)
                #expect(await answer.value == quits)
            }
            #expect(!f.app.isShuttingDown)
        }
    }

    @Test func severalAreCountedAndEscapeCancels() async throws {
        try await withDisk { f in
            _ = try await ready(f)
            try setWritable(f, false)
            await f.send("first")
            f.app.newChat()
            await f.send("second")
            let view = try window(f)
            let answer = Task { await f.app.mayQuit() }
            try await view.runUntil { view.presentedAlert != nil }
            #expect(view.presentedAlert?.title
                        == "2 chats couldn\u{2019}t be saved. Quitting loses their newest messages.")
            try view.respondToAlert(buttonAt: nil)
            #expect(await answer.value == false)
        }
    }

    @Test func nothingIsAskedOnceTheLastTryWorks() async throws {
        try await withDisk { f in
            let chat = try await ready(f)
            try setWritable(f, false)
            await f.send("unsaved")
            try setWritable(f, true)
            #expect(await f.app.mayQuit())
            #expect(userTexts(try await f.chats.load(chat.id)) == ["unsaved"])
        }
    }

    @Test func theWindowIsBroughtForwardBeforeTheQuestion() async throws {
        try await withDisk { f in
            _ = try await ready(f)
            var asks: [Bool] = []
            f.app.presentQuitQuestion = { [app = f.app] closing in
                asks.append(closing)
                #expect(closing == (app.quitQuestion == nil), "other sheets are closed before the question is up, never after")
                return true
            }
            #expect(await f.app.mayQuit())
            #expect(asks.isEmpty, "nothing unsaved: nothing is moved")
            try setWritable(f, false)
            await f.send("unsaved")
            let first = Task { await f.app.mayQuit() }
            #expect(await waitUntil { f.app.quitQuestion != nil })
            let second = Task { await f.app.mayQuit() }
            #expect(await waitUntil { asks.count == 2 })
            #expect(asks == [true, false])
            f.app.answerQuit(false)
            #expect(await first.value == false)
            #expect(await second.value == false)
        }
    }

    @Test func withNoWindowToAskInTheAppStays() async throws {
        try await withDisk { f in
            _ = try await ready(f)
            f.app.presentQuitQuestion = { _ in false }
            try setWritable(f, false)
            await f.send("unsaved")
            #expect(await f.app.mayQuit() == false)
            #expect(f.app.quitQuestion == nil)
        }
    }

    @Test func restartToUpdateAsksTheSameQuestion() async throws {
        try await withDisk { f in
            _ = try await ready(f)
            let driver = FakeUpdateDriver()
            let model = UpdateModel()
            let controller = UpdateController(driver: driver, model: model, shutdown: { driver.events.append("shutdown") },
                                              mayRestart: { [app = f.app] in await app.mayQuit() })
            controller.start(bundleURL: URL(fileURLWithPath: "/Applications/Bismuth.app"),
                             info: ["SUFeedURL": "https://example.invalid/appcast.xml",
                                    "SUPublicEDKey": Data(repeating: 7, count: 32).base64EncodedString()],
                             environment: [:])
            controller.readyToInstall(version: "0.2.0")
            try setWritable(f, false)
            await f.send("unsaved")
            for quits in [false, true] {
                model.restartToUpdate()
                #expect(await waitUntil { f.app.quitQuestion != nil || driver.events.contains("installNow") })
                #expect(f.app.quitQuestion == Self.one)
                #expect(!driver.events.contains("shutdown"))
                f.app.answerQuit(quits)
                if !quits {
                    try await Task.sleep(for: .milliseconds(50))
                    #expect(!driver.events.contains("shutdown") && !driver.events.contains("installNow"))
                    #expect(model.readyVersion == "0.2.0")
                }
            }
            #expect(await waitUntil { driver.events.suffix(2) == ["shutdown", "installNow"] })
        }
    }

    @Test func restartToUpdateAsksNothingWhenAllIsSaved() async throws {
        try await withDisk { f in
            _ = try await saved(f)
            let driver = FakeUpdateDriver()
            let model = UpdateModel()
            let controller = UpdateController(driver: driver, model: model, shutdown: { driver.events.append("shutdown") },
                                              mayRestart: { [app = f.app] in await app.mayQuit() })
            controller.start(bundleURL: URL(fileURLWithPath: "/Applications/Bismuth.app"),
                             info: ["SUFeedURL": "https://example.invalid/appcast.xml",
                                    "SUPublicEDKey": Data(repeating: 7, count: 32).base64EncodedString()],
                             environment: [:])
            controller.readyToInstall(version: "0.2.0")
            model.restartToUpdate()
            #expect(await waitUntil { driver.events.suffix(2) == ["shutdown", "installNow"] })
            #expect(f.app.quitQuestion == nil)
        }
    }

    @Test func theTerminalsQuitIsRefused() async throws {
        try await withServer { f, _, path in
            defer { try? setWritable(f, true) }
            try setWritable(f, false)
            await f.send("unsaved")
            let client = try TestClient(path: path)
            _ = await client.hello()
            #expect(await client.request(.quit) == .refused(Self.one))
            #expect(!f.app.isShuttingDown)
            // The window asks too. Once the chat can be saved, the terminal's quit answers that question.
            let asked = Task { await f.app.mayQuit() }
            #expect(await waitUntil { f.app.quitQuestion != nil })
            try setWritable(f, true)
            #expect(await client.request(.quit) == .ok)
            #expect(await asked.value)
            #expect(f.app.quitQuestion == nil)
        }
    }
}
