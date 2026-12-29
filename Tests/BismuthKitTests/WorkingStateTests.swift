@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String) -> String {
    "<tool_call>\n{\"name\":\"\(name)\",\"arguments\":{}}\n</tool_call>"
}

/// Runs until `release()`, so a test can look at the chat while a tool runs.
private final class GateTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "list_directory", description: "stub", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .files, choosesTarget: false)
    private let lock = NSLock()
    private var released = false
    private var started = false

    var running: Bool { lock.withLock { started } }
    func release() { lock.withLock { released = true } }
    func targetURL(for call: ToolCall) async -> URL? { nil }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        lock.withLock { started = true }
        while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(5)) }
        return ToolOutput(text: "ok")
    }
}

/// Every change of what a chat says it is waiting for, in order.
@MainActor
private final class Phases {
    var seen: [WorkingState.Wait?] = []
    /// Changes seen while a compaction was running, which should show nothing.
    var shownWhileCompacting = 0
    /// Runs at each change, as it is made: a wait can be over before a test that polls sees it.
    var onChange: ((WorkingState.Wait?) -> Void)?

    init(_ session: ChatSession) {
        session.onWorkingChange = { [weak self, weak session] wait in
            self?.seen.append(wait)
            if wait != nil, session?.isCompacting == true { self?.shownWhileCompacting += 1 }
            self?.onChange?(wait)
        }
    }
}

/// What a chat is waiting for, without a window.
@MainActor
@Suite struct WorkingStateTests {
    private let loading = WorkingState.Wait.loading(AppFixture.small)

    private func ready(_ f: AppFixture) async throws -> ChatSession {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        return try #require(f.app.current)
    }

    private func done(_ session: ChatSession) async -> Bool {
        await waitUntil(timeout: .seconds(30)) { !session.isGenerating }
    }

    @Test func wordsForEachWait() {
        let since = Date()
        let words = [WorkingState.Wait.loading("Qwen"), .otherChat, .reading, .working].map { WorkingState(wait: $0, since: since).words }
        #expect(words == ["Loading Qwen\u{2026}", "Waiting for another chat\u{2026}", "Reading your message\u{2026}", "Working\u{2026}"])
    }

    @Test func secondsShowFromThreeOn() {
        let since = Date(timeIntervalSinceReferenceDate: 1_000)
        let at = { (s: Double) in WorkingState(wait: .reading, since: since).seconds(at: since.addingTimeInterval(s)) }
        #expect(at(-1) == nil)
        #expect(at(0) == nil)
        #expect(at(2.9) == nil)
        #expect(at(3) == 3)
        #expect(at(12.6) == 12)
    }

    @Test func plainReply() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let phases = Phases(session)
            let before = Date()
            session.send("hi")
            // There at once, before the reply's task has run.
            let first = try #require(session.working)
            #expect(first.wait == .reading)
            #expect(first.since >= before && first.since <= Date())
            #expect(await done(session))
            #expect(phases.seen == [.reading, nil])
            #expect(session.working == nil)
        }
    }

    @Test func goneWithTheFirstPieceWhileTheReplyStillRuns() async throws {
        try await withFixture(script: ["tokens": (0..<100).map { "w\($0) " }, "delayMs": 20]) { f in
            let session = try await ready(f)
            session.send("hi")
            #expect(await waitUntil { session.log.blocks.count >= 2 })
            #expect(session.isGenerating)
            #expect(session.working == nil)
            session.stop()
            #expect(await done(session))
        }
    }

    /// The first words of a thinking model end the wait too; an opening tag cut in half shows nothing yet.
    @Test func goneWithTheFirstThinking() async throws {
        try await withFixture(script: ["tokens": ["<thi", "nk>", "hmm", "</think>", "yes"], "delayMs": 100]) { f in
            let session = try await ready(f)
            let phases = Phases(session)
            session.send("hi")
            var withoutText = 0
            session.afterGenerate = { _ in withoutText = phases.seen.count }
            #expect(await done(session))
            #expect(phases.seen == [.reading, nil])
            #expect(withoutText == 2)
        }
    }

    @Test func loadsTheModelFirst() async throws {
        try await withFixture(script: ["tokens": ["Hello"], "delayMs": 1, "loadDelayMs": 300]) { f in
            let session = try await ready(f)
            f.app.engineDidStop()
            let phases = Phases(session)
            session.send("hi")
            #expect(session.working?.wait == loading)
            let loadingSince = try #require(session.working?.since)
            #expect(await waitUntil { session.working?.wait == .reading } || phases.seen.contains(.reading))
            #expect(await done(session))
            #expect(phases.seen == [loading, .reading, nil])
            #expect(loadingSince <= Date())
        }
    }

    @Test func waitsForAnotherChatAndSwitchingKeepsEachState() async throws {
        try await withFixture(script: ["replies": [(0..<60).map { "a\($0) " }, ["second"]], "delayMs": 25]) { f in
            let first = try await ready(f)
            first.send("one")
            #expect(await waitUntil { f.app.turnLine.current != nil })
            f.app.newChat()
            let second = try #require(f.app.current)
            #expect(second.id != first.id)
            let phases = Phases(second)
            second.send("two")
            #expect(second.working?.wait == .otherChat)
            #expect(await waitUntil { first.log.blocks.count >= 2 })
            // Back to the first chat, which streams, and again to the one that waits.
            await f.app.open(first.id)
            #expect(f.app.current?.working == nil)
            await f.app.open(second.id)
            #expect(f.app.current === second)
            #expect(second.working?.wait == .otherChat)
            #expect(await done(first))
            #expect(await done(second))
            #expect(phases.seen == [.otherChat, .reading, nil])
        }
    }

    /// A pick in the title bar that is still loading holds the engine; a send then waits for that load, not for a chat.
    @Test func waitingBehindAPickThatLoadsSaysLoading() async throws {
        try await withFixture(script: ["tokens": ["Hello"], "delayMs": 1, "loadDelayMs": 600]) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            let session = try #require(f.app.current)
            let pick = Task { await f.app.select(model: small) }
            #expect(await waitUntil { f.app.loadState == .loading(AppFixture.small) })
            let phases = Phases(session)
            session.send("hi")
            #expect(session.working?.wait == loading)
            await pick.value
            #expect(await done(session))
            #expect(phases.seen.last == .some(nil))
            #expect(!phases.seen.isEmpty)
            #expect(phases.seen.contains(.reading))
        }
    }

    /// A call to `list_directory` as a model writes it, in the pieces it streams as.
    private let longCall = ["<tool_call>", "\n{\"name\":", "\"list_directory\",", "\"arguments\":", "{}}", "\n", "</tool_call>"]

    /// Sends, and looks at the chat while the call is still being written. Returns every phase of the run.
    private func phasesAroundACall(replies: [[String]],
                                   whileWriting: @escaping @MainActor (ChatSession) -> Void = { _ in }) async throws -> [WorkingState.Wait?] {
        let tool = GateTool()
        tool.release()
        var seen: [WorkingState.Wait?] = []
        try await withFixture(script: ["replies": replies, "delayMs": 60], tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            let phases = Phases(session)
            var looked = false
            // In the first step, not the wait after a tool.
            phases.onChange = { [weak session] wait in
                guard !looked, let session, wait == .working, session.toolSteps == 1 else { return }
                looked = true
                whileWriting(session)
            }
            session.send("go")
            #expect(await done(session))
            #expect(looked, "nothing was shown while the call was written")
            seen = phases.seen
        }
        return seen
    }

    @Test func wordsThenALongCall() async throws {
        let seen = try await phasesAroundACall(replies: [["Let me look. "] + longCall, ["done"]]) { session in
            // The words are there and the call is not: the row is all that says something goes on.
            #expect(session.log.blocks.contains { if case .assistantText = $0 { true } else { false } })
            #expect(!session.log.blocks.contains { if case .tool = $0 { true } else { false } })
        }
        // Gone with the call's block, back for the step after the tool.
        #expect(seen == [.reading, nil, .working, nil, .working, nil])
    }

    @Test func thinkingThenALongCall() async throws {
        let seen = try await phasesAroundACall(replies: [["<think>", "hmm", "</think>", "\n\n"] + longCall, ["done"]]) { session in
            #expect(session.log.blocks.contains { if case .thinking = $0 { true } else { false } })
        }
        #expect(seen == [.reading, nil, .working, nil, .working, nil])
    }

    @Test func aCallWithNothingBeforeItIsWorkNotReading() async throws {
        let seen = try await phasesAroundACall(replies: [longCall, ["done"]])
        #expect(seen == [.reading, .working, nil, .working, nil])
    }

    @Test func aCallThatTurnsOutUnreadable() async throws {
        let seen = try await phasesAroundACall(replies: [["Here. ", "<tool_call>", "not ", "a call ", "</tool_call>"], ["done"]])
        #expect(seen == [.reading, nil, .working, nil, .working, nil])
    }

    @Test func stopInTheMiddleOfACall() async throws {
        let replies = [["Writing. ", "<tool_call>"] + [String](repeating: "a ", count: 60)]
        let seen = try await phasesAroundACall(replies: replies) { session in
            session.stop()
            #expect(session.working == nil)
        }
        #expect(seen == [.reading, nil, .working, nil])
    }

    @Test func aLessThanSignThatIsNoCallShowsNothing() async throws {
        let tool = GateTool()
        try await withFixture(script: ["replies": [["a ", "<", "b and ", "<tool_", "box> or ", "<tool_call", "er>", " end <"]], "delayMs": 40],
                              tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            let phases = Phases(session)
            await f.send("go")
            #expect(phases.seen == [.reading, nil])
        }
    }

    @Test func goneWhileAToolRunsAndWorkingAfterIt() async throws {
        let tool = GateTool()
        try await withFixture(script: ["replies": [[callText("list_directory")], ["done"]], "delayMs": 1],
                              tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            let phases = Phases(session)
            session.send("go")
            #expect(await waitUntil { tool.running })
            #expect(session.working == nil)
            tool.release()
            #expect(await done(session))
            #expect(phases.seen == [.reading, nil, .working, nil])
        }
    }

    @Test func goneWhileACallAsksAndWorkingAfterTheAnswer() async throws {
        let tool = GateTool()
        tool.release()
        try await withFixture(script: ["replies": [[callText("list_directory")], ["done"]], "delayMs": 1],
                              tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            var settings = await f.permissions.settings
            settings.rules = ["list_directory": .ask]
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let phases = Phases(session)
            session.send("go")
            #expect(await waitUntil { !session.approvals.isEmpty })
            #expect(session.working == nil)
            session.approve(try #require(session.approvals.keys.first), always: false)
            #expect(await done(session))
            #expect(phases.seen == [.reading, nil, .working, nil])
        }
    }

    @Test func goneWhilePausedForALoop() async throws {
        try await withPausedReplySession { session, phases in
            #expect(session.working == nil)
            session.continueReply()
            #expect(await done(session))
            #expect(phases.seen.suffix(2) == [.working, nil])
        }
    }

    private func withPausedReplySession(_ body: (ChatSession, Phases) async throws -> Void) async throws {
        let script: [String: Any] = ["replies": Array(repeating: [callText("list_directory")], count: 4) + [["Done."]], "delayMs": 1]
        let tool = GateTool()
        tool.release()
        try await withFixture(script: script, tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            let phases = Phases(session)
            session.send("go")
            #expect(await waitUntil { session.pausedNoticeID != nil })
            try await body(session, phases)
        }
    }

    @Test func stopDuringTheWait() async throws {
        try await withFixture(script: ["tokens": ["Hello"], "delayMs": 5_000]) { f in
            let session = try await ready(f)
            let phases = Phases(session)
            session.send("hi")
            session.stop()
            // Gone with the click: the composer says "Stopping…" from here.
            #expect(session.working == nil)
            #expect(await done(session))
            #expect(phases.seen == [.reading, nil])
        }
    }

    @Test func stopWhileWaitingForAnotherChat() async throws {
        try await withFixture { f in
            let session = try await ready(f)
            let other = EngineTurnLine.Holder(id: UUID(), label: "Chat", isChat: true)
            #expect(await f.app.turnLine.take(other))
            let phases = Phases(session)
            session.send("hi")
            #expect(session.working?.wait == .otherChat)
            session.stop()
            #expect(session.working == nil)
            #expect(await done(session))
            #expect(phases.seen == [.otherChat, nil])
            f.app.turnLine.release(other.id)
        }
    }

    @Test func engineErrorEndsTheWait() async throws {
        try await withFixture(script: ["tokens": ["Hello"], "delayMs": 1, "crashAfter": 0]) { f in
            let session = try await ready(f)
            let phases = Phases(session)
            await f.send("hi")
            #expect(phases.seen == [.reading, nil])
            #expect(session.working == nil)
        }
    }

    @Test func aQueuedMessageStartsItsOwnWait() async throws {
        try await withFixture(script: ["replies": [(0..<20).map { "a\($0) " }, ["second"]], "delayMs": 20]) { f in
            let session = try await ready(f)
            let phases = Phases(session)
            session.send("one")
            _ = session.submit("two", images: [])
            #expect(await waitUntil(timeout: .seconds(30)) { !session.isGenerating && session.queue.isEmpty })
            #expect(phases.seen == [.reading, nil, .reading, nil])
        }
    }

    @Test func goneWhileCompacting() async throws {
        let tool = GateTool()
        tool.release()
        let long = String(repeating: "word ", count: 120)
        try await withFixture(script: ["replies": [[long], [callText("list_directory")], ["done"]], "delayMs": 1,
                                       "summaryTokens": ["a summary"]], tools: ToolRegistry(tools: [tool])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            await f.send("first")
            await f.send("second")
            let phases = Phases(session)
            // A `/compact` of its own shows the bar above the box, and no row.
            #expect(session.compact(hint: nil) == nil)
            #expect(session.working == nil)
            #expect(await done(session))
            #expect(phases.seen.allSatisfy { $0 == nil })

            // One typed during a run goes before the next step: nothing shows while it compacts, the wait after it does.
            await f.send("third")
            phases.seen = []
            session.send("fourth")
            #expect(session.compact(hint: nil) == nil)
            #expect(await done(session))
            #expect(session.log.blocks.contains { if case .compaction = $0 { true } else { false } })
            #expect(phases.shownWhileCompacting == 0)
            #expect(phases.seen.last == .some(nil))
        }
    }

    /// A read of the next prompt is no reply: nothing shows during it, and a message sent then reads, not waits for a chat.
    @Test func aReadAheadShowsNothing() async throws {
        let record = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-working-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        let stub = StubTool(name: "read_file", group: .files, readOnly: true)
        try await withFixture(script: ["replies": [[callText("read_file")], ["done"], ["again"]], "delayMs": 1,
                                       "reportPromptTokens": [3_000, 3_200], "prefillMs": 4_000, "recordParamsTo": record.path],
                              tools: ToolRegistry(tools: [stub])) { f in
            let session = try await ready(f)
            session.permissionLevel = .fullAccess
            let phases = Phases(session)
            await f.send("read it")
            #expect(await waitUntil { f.app.readAheadRunning })
            #expect(session.working == nil)
            let before = phases.seen.count
            session.send("more")
            #expect(session.working?.wait == .reading)
            #expect(await done(session))
            #expect(phases.seen.dropFirst(before).allSatisfy { $0 != .otherChat })
        }
    }
}
