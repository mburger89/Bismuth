@testable import BismuthCore
@testable import BismuthKit
@testable import BismuthTerminal
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

private final class E2EInput: LineInput, @unchecked Sendable {
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    init() { (lines, continuation) = AsyncStream<String>.makeStream() }
    func type(_ line: String) { continuation.yield(line) }
    func end() { continuation.finish() }
    func pause() {}
    func resume() {}
}

private final class E2EOutput: TextOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var out = ""
    private var err = ""
    var text: String { lock.withLock { out } }
    var errors: String { lock.withLock { err } }
    func write(_ text: String) { lock.withLock { out += text } }
    func writeError(_ text: String) { lock.withLock { err += text } }
}

/// A real `TerminalSession` over a real socket to the fixture's `ControlServer`.
@MainActor
private final class Terminal {
    let input = E2EInput()
    let output = E2EOutput()
    let session: TerminalSession
    private var task: Task<Int32, Never>?

    init(path: URL, command: Command = .attachCurrent) throws {
        let connection = SocketConnection(try SocketClient.connect(path: path, timeout: .seconds(2)))
        session = TerminalSession(connection: connection, input: input, output: output, width: { 80 }, style: Style(color: false), command: command,
                                  finishRunAtEnd: command != .attachCurrent)
    }

    func start() { task = Task { await session.run() } }

    func waitFor(_ text: String, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if output.text.contains(text) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return output.text.contains(text)
    }

    /// Ends input and waits for the session to leave; its exit code.
    func finish() async -> Int32? {
        input.end()
        guard let task else { return nil }
        return await withTaskGroup(of: Int32?.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// The mirror's block ids and, for assistant text, the text.
    var mirrorSummary: [String] { summary(session.mirror.blocks.map(\.block.chatBlock)) }
}

private func summary(_ blocks: [ChatBlock]) -> [String] {
    blocks.map { block in
        if case .assistantText(let id, let text, _) = block { return "\(id) \(text)" }
        return "\(block.id)"
    }
}

@MainActor
@Suite struct TerminalEndToEndTests {
    @Test func e2eSendStreamApprove() async throws {
        let stub = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let script: [String: Any] = ["replies": [[callText("run_shell", ["command": "ls"])], ["Reply text."]], "delayMs": 1]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let session = try #require(f.app.current)
            session.permissionLevel = .askFirst
            let terminal = try Terminal(path: path)
            terminal.start()
            #expect(await terminal.waitFor("Small Model"))
            terminal.input.type("hello")
            #expect(await terminal.waitFor("needs approval"))
            #expect(stub.calls.isEmpty)
            terminal.input.type("a")
            #expect(await terminal.waitFor("Reply text."))
            #expect(await waitUntil { !session.isGenerating })
            #expect(stub.calls.count == 1)
            #expect(terminal.output.text.contains("run_shell"))
            #expect(terminal.output.text.contains("  done"))
            // Let the last events land, then compare what the terminal holds with the app's log.
            #expect(await waitUntil { terminal.mirrorSummary == summary(session.log.blocks) })
            #expect(terminal.mirrorSummary == summary(session.log.blocks))
            #expect(await terminal.finish() == 0)
        }
    }

    @Test func e2eSlashCompactAndTask() async throws {
        let stub = StubTool(name: "read_file", group: .files, readOnly: true, answer: String(repeating: "lorem ipsum dolor ", count: 222))
        let update = callText("task_update", ["goal": "Audit the notes", "plan": [["text": "read the notes", "status": "doing"]]])
        let script: [String: Any] = ["replies": [[update], [callText("read_file")], [callText("read_file")], ["Finished."], ["Second."]], "delayMs": 1,
                                     "summaryTokens": ["Short", " summary"]]
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = 4_096
            f.app.updateSettings(model, for: small)
            await f.app.select(model: small)
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            let terminal = try Terminal(path: path)
            terminal.start()
            #expect(await terminal.waitFor("Small Model"))
            terminal.input.type("go")
            #expect(await terminal.waitFor("Finished."))
            #expect(await waitUntil { !session.isGenerating })
            terminal.input.type("/task")
            // The card only: the goal line and the "Plan:" heading that follows it (the tool line has neither).
            #expect(await terminal.waitFor("Audit the notes\nPlan:\n  ▸ read the notes"))
            // A second request, so the first one's steps are old enough to compact.
            terminal.input.type("again")
            #expect(await terminal.waitFor("Second."))
            #expect(await waitUntil { !session.isGenerating })
            terminal.input.type("/compact")
            #expect(await terminal.waitFor("── Compacted"))
            #expect(await waitUntil { !session.isGenerating })
            let compactions = session.log.blocks.filter { if case .compaction = $0 { true } else { false } }
            #expect(compactions.count == 1)
            #expect(await terminal.finish() == 0)
        }
    }

    @Test func e2eTwoTerminalsSeeSameStream() async throws {
        try await withServer(script: ["tokens": ["Hello", " ", "there", " ", "friend"], "delayMs": 5]) { f, _, path in
            let session = try #require(f.app.current)
            let first = try Terminal(path: path)
            let second = try Terminal(path: path)
            first.start()
            second.start()
            #expect(await first.waitFor("Small Model"))
            #expect(await second.waitFor("Small Model"))
            first.input.type("hi")
            #expect(await first.waitFor("Hello there friend"))
            #expect(await second.waitFor("Hello there friend"))
            #expect(await waitUntil { !session.isGenerating })
            // The second terminal never typed the message and still saw it.
            #expect(second.output.text.contains("> hi\n"))
            #expect(await waitUntil { first.mirrorSummary == second.mirrorSummary && first.mirrorSummary == summary(session.log.blocks) })
            #expect(first.mirrorSummary == summary(session.log.blocks))
            #expect(second.mirrorSummary == summary(session.log.blocks))
            #expect(await first.finish() == 0)
            #expect(await second.finish() == 0)
        }
    }

    /// `bismuth new "msg"` with stdin at EOF and no model chosen: the error notice prints and the exit is 1, every time.
    @Test func e2eOneShotWithoutModelExitsOne() async throws {
        for _ in 0..<5 {
            try await withServer(selectModel: false) { _, _, path in
                let terminal = try Terminal(path: path, command: .new("hello"))
                terminal.input.end()
                terminal.start()
                #expect(await terminal.finish() == 1)
                #expect(terminal.output.text.contains("Choose a model first."))
            }
        }
    }

    /// With a model the one-shot prints the reply and exits 0.
    @Test func e2eOneShotWithModelPrintsTheReply() async throws {
        try await withServer { _, _, path in
            let terminal = try Terminal(path: path, command: .new("hello"))
            terminal.input.end()
            terminal.start()
            #expect(await terminal.finish() == 0)
            #expect(terminal.output.text.contains("Hello world"))
        }
    }

    @Test func e2eWindowSwitchFollows() async throws {
        try await withServer { f, _, path in
            let other = ChatRecord(title: "Other chat", blocks: seedBlocks(2))
            try await f.chats.save(other)
            await f.app.refreshChatList()
            let terminal = try Terminal(path: path)
            terminal.start()
            #expect(await terminal.waitFor("Small Model"))
            let firstID = try #require(f.app.current?.id)
            await f.app.open(other.id)
            #expect(await terminal.waitFor("Switched to \"question 0\""))
            #expect(await terminal.waitFor("answer 1"))
            #expect(await waitUntil { terminal.session.mirror.blocks.count == 2 })
            terminal.input.type("hello again")
            #expect(await terminal.waitFor("Hello world"))
            let session = try #require(f.app.current)
            #expect(session.id == other.id && session.id != firstID)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.log.blocks.contains { if case .user(_, let t, _) = $0 { t == "hello again" } else { false } })
            #expect(await terminal.finish() == 0)
        }
    }

    @Test func terminalQueuesDuringReplyAndSteers() async throws {
        try await withServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 50]) { f, _, path in
            let session = try #require(f.app.current)
            let terminal = try Terminal(path: path)
            terminal.start()
            #expect(await terminal.waitFor("Small Model"))
            terminal.input.type("first")
            #expect(await waitUntil { session.isGenerating })
            terminal.input.type("later")
            #expect(await terminal.waitFor("Queued."))
            #expect(await terminal.waitFor("Queued: 1 later"))
            #expect(session.queue.items.map(\.text) == ["later"])
            terminal.input.type("/steer")
            #expect(await terminal.waitFor("steering…"))
            session.stop()
            #expect(await terminal.finish() == 0)
        }
    }

    @Test func continueFromTheTerminal() async throws {
        let call = callText("stub_tool")
        let script: [String: Any] = ["replies": Array(repeating: [call], count: 4) + [["Finished."]], "delayMs": 1]
        let stub = StubTool(name: "stub_tool", group: .files, readOnly: true)
        try await withServer(script: script, tools: ToolRegistry(tools: [stub])) { f, _, path in
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            let terminal = try Terminal(path: path)
            terminal.start()
            #expect(await terminal.waitFor("Small Model"))
            terminal.input.type("go")
            #expect(await terminal.waitFor("The model is repeating itself."))
            #expect(session.pausedNoticeID != nil)
            // The prompt shows while paused, so a typed line steers.
            #expect(await waitUntil {
                (terminal.output.text.components(separatedBy: "The model is repeating itself.").last ?? "").contains("> ")
            })
            terminal.input.type("/continue")
            #expect(await terminal.waitFor("Finished."))
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.pausedNoticeID == nil)
            // With nothing paused the client answers itself and sends nothing.
            let before = terminal.output.text.components(separatedBy: "Nothing to continue.").count
            terminal.input.type("/continue")
            #expect(await waitUntil { terminal.output.text.components(separatedBy: "Nothing to continue.").count == before + 1 })
            #expect(await terminal.finish() == 0)
        }
    }
}
