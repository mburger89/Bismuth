import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": [String: Any]()])
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// Every chat that is open anywhere or running stays live; replies keep running when nobody watches.
@MainActor
@Suite struct LiveSessionsTests {
    private static let slow: [String: Any] = ["tokens": Array(repeating: "tok ", count: 100), "delayMs": 10]
    private static let long: [String: Any] = ["tokens": (0..<600).map { $0 % 2 == 0 ? "tok " : "tik " }, "delayMs": 10]

    private func ready(_ f: AppFixture) async throws {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
    }

    private func hasUser(_ record: ChatRecord) -> Bool {
        record.blocks.contains { if case .user = $0 { true } else { false } }
    }

    private func assistantText(_ session: ChatSession) -> String {
        session.log.blocks.compactMap { if case .assistantText(_, let t, _) = $0 { t } else { nil } }.joined()
    }

    private func noticeTexts(_ session: ChatSession) -> [String] {
        session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
    }

    @Test func switchingChatsKeepsReplyRunning() async throws {
        try await withFixture(script: Self.slow) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            let b = try #require(f.app.current)
            #expect(b.id != a.id)
            #expect(a.isGenerating, "switching away does not stop the reply")
            #expect(f.app.runningChatIDs == [a.id])
            #expect(await waitUntil { !a.isGenerating })
            #expect(!a.isStopping)
            #expect(assistantText(a).hasPrefix("tok tok"))
            #expect(!assistantText(a).isEmpty)
            #expect(a.lastStopOrigin == nil)
            await f.app.flushSaves()
            let record = try await f.chats.load(a.id)
            #expect(assistantText(a).count == 400)
            #expect(hasUser(record))
        }
    }

    @Test func reopeningRunningChatGivesSameSession() async throws {
        try await withFixture(script: Self.slow) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            await f.app.open(a.id)
            #expect(f.app.current === a)
            #expect(f.app.sessionFor(a.id) === a)
            await a.stopAndWait()
        }
    }

    @Test func twoChatsRunAtOnceTakeTurns() async throws {
        try await withFixture(script: Self.slow) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            let b = try #require(f.app.current)
            b.send("two")
            #expect(await waitUntil { f.app.runningChatIDs == [a.id, b.id] })
            // They share the one engine: while one holds the turn the other waits in line (a step is 100 tokens long here).
            #expect(await waitUntil { f.app.turnLine.current != nil && !f.app.turnLine.waiting.isEmpty })
            #expect(await waitUntil(timeout: .seconds(30)) { !a.isGenerating && !b.isGenerating })
            #expect(assistantText(a).count == 400)
            #expect(assistantText(b).count == 400)
        }
    }

    @Test func modelSwitchStopsAllRunningWithNotice() async throws {
        try await withFixture(script: Self.long) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            let b = try #require(f.app.current)
            let idle = f.app.newSession(by: .connection(1))
            b.send("two")
            #expect(await waitUntil { f.app.runningChatIDs == [a.id, b.id] })
            await f.app.select(model: try f.model(AppFixture.medium))
            #expect(!a.isGenerating && !b.isGenerating)
            for s in [a, b] {
                #expect(s.lastStopOrigin == .modelSwitch)
                #expect(noticeTexts(s) == ["Stopped: the model changed."], "one notice, not a plain Stopped. as well")
            }
            #expect(noticeTexts(idle).isEmpty)
            await f.app.flushSaves()
            let record = try await f.chats.load(a.id)
            #expect(record.blocks.count == a.log.blocks.count, "the notice was saved with the chat")
        }
    }

    @Test func aChatOpenedRightAfterTheModelSwitchStopsItHasTheNotice() async throws {
        try await withFixture(script: Self.long) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()   // nobody holds A now: it lives only while its reply runs, and is dropped when that ends
            let medium = try f.model(AppFixture.medium)
            let switching = Task { await f.app.select(model: medium) }
            // The moment the stop has let the background session go, open the chat from a phone connection.
            #expect(await waitUntil(timeout: .seconds(20)) { !a.isGenerating })
            await f.app.flushSaves()   // it goes once it is saved
            #expect(f.app.sessionFor(a.id) == nil, "dropped: nobody held it")
            let reopened = try #require(await f.app.holdSession(a.id, by: .connection(9)))
            #expect(noticeTexts(reopened) == ["Stopped: the model changed."], "the notice was written before the drop and saved")
            #expect(f.app.sessionFor(a.id) === reopened, "one session for the chat")
            await switching.value
            #expect(await f.app.holdSession(a.id, by: .connection(10)) === reopened)
            f.app.release(a.id, by: .connection(9))
            f.app.release(a.id, by: .connection(10))
        }
    }

    @Test func deleteStopsBackgroundChat() async throws {
        try await withFixture(script: Self.long) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            await f.app.delete(a.id)
            #expect(!a.isGenerating)
            #expect(f.app.sessionFor(a.id) == nil)
            #expect(f.app.runningChatIDs.isEmpty)
            #expect((try? await f.chats.load(a.id)) == nil)
        }
    }

    @Test func releasedIdleChatIsDropped() async throws {
        try await withFixture(script: Self.slow) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            #expect(f.app.sessionFor(a.id) === a, "kept while its reply runs")
            #expect(await waitUntil { !a.isGenerating })
            await f.app.flushSaves()   // it goes once it is saved
            #expect(f.app.sessionFor(a.id) == nil)
            #expect((try? await f.chats.load(a.id)) != nil)
            // A held chat stays; a released idle one goes.
            let held = try #require(await f.app.holdSession(a.id, by: .connection(7)))
            #expect(f.app.sessionFor(a.id) === held)
            f.app.release(a.id, by: .connection(7))
            #expect(f.app.sessionFor(a.id) == nil)
        }
    }

    @Test func chatOpenOnTwoHoldersIsOneSession() async throws {
        try await withFixture(script: Self.slow) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { !a.isGenerating })
            await f.app.flushSaves()
            f.app.newChat()
            let first = try #require(await f.app.holdSession(a.id, by: .connection(1)))
            let second = try #require(await f.app.holdSession(a.id, by: .connection(2)))
            #expect(first === second)
            f.app.releaseAll(heldBy: .connection(1))
            #expect(f.app.sessionFor(a.id) === first)
            f.app.releaseAll(heldBy: .connection(2))
            #expect(f.app.sessionFor(a.id) == nil)
        }
    }

    @Test func shutdownStopsBackgroundChats() async throws {
        try await withFixture(script: Self.long) { f in
            try await ready(f)
            let a = try #require(f.app.current)
            a.send("one")
            #expect(await waitUntil { a.isGenerating })
            f.app.newChat()
            await f.app.shutdown()
            #expect(!a.isGenerating)
            #expect(a.lastStopOrigin == .shutdown)
            let record = try await f.chats.load(a.id)
            #expect(hasUser(record))
        }
    }

    @Test func rowShowsRunningAndApproval() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        let f = try AppFixture(script: ["replies": [[callText("read_file")], ["done"]], "delayMs": 1],
                               tools: ToolRegistry(tools: [stub]))
        do {
            try await ready(f)
            let a = try #require(f.app.current)
            a.permissionLevel = .askFirst
            a.send("go")
            #expect(await waitUntil { f.app.rowState(for: a.id) == .awaitingApproval })
            f.app.newChat()
            #expect(f.app.awaitingApprovalChatIDs == [a.id], "a background chat still shows its approval")
            let chat = ChatSummary(id: a.id, title: "t", updatedAt: Date())
            let idle = ChatRow(chat: chat)
            #expect(idle != ChatRow(chat: chat, state: .running))
            #expect(ChatRow(chat: chat, state: .running) != ChatRow(chat: chat, state: .awaitingApproval))
            f.app.stopReply(in: a.id)
            #expect(await waitUntil { !a.isGenerating })
            #expect(f.app.rowState(for: a.id) == .idle)
        } catch {
            await f.tearDown()
            throw error
        }
        await f.tearDown()
    }

    @Test func noticeNeverEntersPrompt() async throws {
        var log = ChatLog()
        log.appendUser("hello", images: [])
        log.appendNotice(.info, AppModel.modelChangedNotice)
        let messages = log.wireMessages(systemPrompt: "sys")
        #expect(!messages.contains { $0.content.contains("model changed") })
    }
}
