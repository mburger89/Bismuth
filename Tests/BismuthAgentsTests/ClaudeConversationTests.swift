import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

struct ClaudeConversationTests {
    private let fixture: AgentFixture
    private let session = UUID()

    init() throws { fixture = try AgentFixture() }

    // MARK: - The fake's lines

    private func send(_ json: String) -> String { #"{"send":\#(json)}"# }
    private func expect(_ text: String) -> String { #"{"expect":"\#(text)"}"# }
    /// Reads on until stdin closes, as the real program waits for its next message.
    private var waiting: String { expect("never sent") }
    private let hang = #"{"hang":true}"#
    /// The fake waits here until the test calls `open` with the same name.
    private func gate(_ name: String) -> String { #"{"waitFor":"\#(fixture.root.appendingPathComponent(name).path)"}"# }
    private func open(_ name: String) throws { try Data().write(to: fixture.root.appendingPathComponent(name)) }
    private func initLine(tools: String = #""WebFetch","WebSearch""#) -> String {
        send(#"{"type":"system","subtype":"init","session_id":"s-1","tools":[\#(tools)]}"#)
    }
    private func delta(_ text: String, _ type: String = "text") -> String {
        send(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"\#(type)_delta","\#(type)":"\#(text)"}}}"#)
    }
    private var done: String { send(#"{"type":"result","subtype":"success","is_error":false,"result":"ok"}"#) }
    private func error(_ text: String) -> String {
        send(#"{"type":"result","subtype":"success","is_error":true,"result":"\#(text)"}"#)
    }
    private var aborted: String { send(#"{"type":"result","subtype":"error_during_execution","is_error":true}"#) }
    private func toolUse(_ name: String) -> String {
        send(#"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"\#(name)","input":{"query":"q"}}]}}"#)
    }

    // MARK: - Helpers

    private func conversation(resume: Bool = false, timing: AgentTiming = .init()) -> ClaudeConversation {
        ClaudeConversation(setup: ClaudeSetup(model: "haiku", session: session, resume: resume, webSearch: true),
                           launcher: fixture.launcher, timing: timing)
    }

    /// The stream's events up to its end; a stream that doesn't end within 30 s fails the test.
    private func events(_ stream: AsyncStream<AgentEvent>) async -> [AgentEvent] {
        let reading = Task {
            var all: [AgentEvent] = []
            for await event in stream { all.append(event) }
            return all
        }
        let guardTask = Task {
            try await Task.sleep(for: .seconds(30))
            Issue.record("the reply did not end")
            reading.cancel()
        }
        defer { guardTask.cancel() }
        return await reading.value
    }

    private func answer(_ conversation: ClaudeConversation, _ text: String = "hi") async -> [AgentEvent] {
        await events(await conversation.send(AgentMessage(text: text)))
    }

    private func until(_ what: String, _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while await !condition() {
            guard ContinuousClock.now < deadline else { Issue.record("never: \(what)"); return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private func text(_ events: [AgentEvent]) -> String {
        events.map { if case .text(let piece) = $0 { piece } else { "" } }.joined()
    }

    // MARK: - Answers

    @Test func answersInOrder() async throws {
        try fixture.writeScript([expect("hi"), initLine(), delta("hm", "thinking"), delta("Hel"), delta("lo"), done, waiting])
        let claude = conversation()
        #expect(await answer(claude) == [.session("s-1"), .thinking("hm"), .text("Hel"), .text("lo"), .finished])
        let start = try #require(fixture.starts().first)
        #expect(start.arguments == ClaudeSetup(model: "haiku", session: session, resume: false, webSearch: true).arguments())
        // macOS adds the last one by itself.
        #expect(start.environment.filter { $0 != "__CF_USER_TEXT_ENCODING" }
            == ["BISMUTH_FAKE_LOG", "BISMUTH_FAKE_SCRIPT", "BISMUTH_RUN", "CLAUDE_CODE_DISABLE_ATTACHMENTS", "HOME", "LANG",
                "PATH", "TMPDIR", "USER"])
        await claude.close()
    }

    @Test func wholeMessagesAreNotRepeated() async throws {
        let start = send(#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1"}}}"#)
        let whole = send(#"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"Hello"}]}}"#)
        let unstreamed = send(#"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":" again"}]}}"#)
        try fixture.writeScript([expect("hi"), initLine(), start, delta("Hello"), whole, unstreamed, done, waiting])
        let claude = conversation()
        #expect(text(await answer(claude)) == "Hello again")
        await claude.close()
    }

    @Test func webToolsBecomeEvents() async throws {
        let found = send(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"found"}]}}"#)
        try fixture.writeScript([expect("hi"), initLine(), toolUse("WebSearch"), found, delta("x"), done, waiting])
        let claude = conversation()
        #expect(await answer(claude) == [
            .session("s-1"), .toolStarted(id: "t1", name: "WebSearch", input: ["query": .string("q")]),
            .toolFinished(id: "t1", result: "found", failed: false), .text("x"), .finished,
        ])
        await claude.close()
    }

    @Test func secondMessageUsesTheSameProgram() async throws {
        try fixture.writeScript([expect("one"), initLine(), delta("1"), done, expect("two"), initLine(), delta("2"), done, waiting])
        let claude = conversation()
        #expect(text(await answer(claude, "one")) == "1")
        #expect(text(await answer(claude, "two")) == "2")
        #expect(fixture.starts().count == 1)
        await claude.close()
    }

    @Test func resumesAfterIdle() async throws {
        try fixture.writeScript([expect("hi"), initLine(), done, waiting])
        let claude = conversation(timing: AgentTiming(idle: .milliseconds(50)))
        #expect(await answer(claude).last == .finished)
        await until("the idle program closed") { await claude.programID == nil }
        #expect(await answer(claude).last == .finished)
        let starts = fixture.starts()
        #expect(starts.count == 2)
        #expect(starts.first?.arguments.contains("--session-id") == true)
        #expect(starts.last?.arguments.suffix(2) == ["--resume", "s-1"])
        await claude.close()
    }

    @Test func sendingAsTheIdleProgramClosesStillAnswers() async throws {
        let turn = [expect("hi"), initLine(), done]
        try fixture.writeScript(turn + turn + turn + turn + [waiting])
        let claude = conversation(timing: AgentTiming(idle: .milliseconds(1)))
        for _ in 0..<4 { #expect(await answer(claude).last == .finished) }
        await claude.close()
    }

    @Test func aProgramThatDiedBetweenMessagesIsStartedAgain() async throws {
        try fixture.writeScript([expect("hi"), initLine(), done, #"{"exit":0}"#])
        let claude = conversation()
        #expect(await answer(claude).last == .finished)
        await until("the program's end was seen") { await claude.programID == nil }
        #expect(await answer(claude).last == .finished)
        #expect(fixture.starts().last?.arguments.contains("--resume") == true)
        await claude.close()
    }

    @Test func slashArrivesAsText() async throws {
        try fixture.writeScript([expect("logout"), initLine(), done, waiting])
        let claude = conversation()
        #expect(await answer(claude, "/logout").last == .finished)
        #expect(fixture.received().first?.contains("\u{200B}/logout") == true)
        await claude.close()
    }

    // MARK: - Tools

    @Test func aForbiddenToolEndsTheReply() async throws {
        // The tool call waits for a second message, so the pid is read while the program is surely there.
        try fixture.writeScript([expect("hi"), initLine(), #"{"ignoreSignals":true}"#, expect("go"), toolUse("Bash"), hang])
        let claude = conversation()
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        #expect(await reply.next() == .session("s-1"))
        let pid = try #require(await claude.programID)
        #expect(await claude.steer(AgentMessage(text: "go")))
        #expect(await reply.next() == .failed(.forbiddenTool("Bash")))
        #expect(await claude.programID == nil)
        await until("the program is gone") { !alive(pid) }
        await claude.close()
    }

    @Test func withoutWebSearchNoToolIsAllowed() async throws {
        for steps in [[expect("hi"), initLine(), waiting], [expect("hi"), initLine(tools: ""), toolUse("WebSearch"), waiting]] {
            try fixture.writeScript(steps)
            let claude = ClaudeConversation(setup: ClaudeSetup(model: "haiku", session: session, resume: false, webSearch: false),
                                            launcher: fixture.launcher)
            guard case .failed(.forbiddenTool) = await answer(claude).last else {
                Issue.record("a tool was allowed")
                return
            }
            await claude.close()
        }
    }

    @Test func aForbiddenToolBlockEndsTheReply() async throws {
        let block = send(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Read"}}}"#)
        try fixture.writeScript([expect("hi"), initLine(), block, hang])
        let claude = conversation()
        #expect(await answer(claude).last == .failed(.forbiddenTool("Read")))
        await claude.close()
    }

    @Test func aForbiddenToolInTheListEndsTheReply() async throws {
        try fixture.writeScript([expect("hi"), initLine(tools: #""WebSearch","Bash""#), delta("no"), done, waiting])
        let claude = conversation()
        #expect(await answer(claude) == [.failed(.forbiddenTool("Bash"))])
        #expect(await claude.programID == nil)
        await claude.close()
    }

    @Test func permissionIsRefused() async throws {
        let ask = send(#"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"WebFetch","input":{}}}"#)
        let other = send(#"{"type":"control_request","request_id":"r2","request":{"subtype":"hook_callback"}}"#)
        try fixture.writeScript([expect("hi"), initLine(), ask, expect("deny"), other, expect("error"), done, waiting])
        let claude = conversation()
        #expect(await answer(claude) == [.session("s-1"), .refused(tool: "WebFetch"), .finished])
        #expect(fixture.received().contains { $0.contains(#""behavior":"deny""#) && $0.contains("Not available in this chat.") })
        await claude.close()
    }

    // MARK: - Stop

    @Test func stopBeforeTheMessageIsWritten() async throws {
        try fixture.writeScript([expect("hi"), initLine(), done, waiting])
        let claude = conversation()
        // Both on the conversation's actor without a suspension between them, so nothing was started yet.
        let reply = await claude.sendAndStop(AgentMessage(text: "hi"))
        #expect(await events(reply) == [.stopped])
        #expect(await answer(claude).last == .finished)
        #expect(fixture.received().count == 1)
        await claude.close()
    }

    @Test func stopWhileStarting() async throws {
        try fixture.writeScript([expect("hi"), hang])
        let claude = conversation()
        let reply = await claude.send(AgentMessage(text: "hi"))
        await until("the message arrived") { !fixture.received().isEmpty }
        let pid = try #require(await claude.programID)
        await claude.stop()
        #expect(await events(reply) == [.stopped])
        await until("the program is gone") { !alive(pid) }
        await claude.close()
    }

    private func stopWhileWriting(times: Int) async throws {
        try fixture.writeScript([expect("one"), initLine(), delta("part"), expect("interrupt"), delta("late"), aborted,
                                 expect("two"), initLine(), delta("next"), done, waiting])
        let claude = conversation()
        var reply = await claude.send(AgentMessage(text: "one")).makeAsyncIterator()
        #expect(await reply.next() == .session("s-1"))
        #expect(await reply.next() == .text("part"))
        for _ in 0..<times { await claude.stop() }
        #expect(await reply.next() == .stopped)
        #expect(await reply.next() == nil)
        await claude.stop() // nothing is running
        #expect(await answer(claude, "two") == [.session("s-1"), .text("next"), .finished])
        #expect(fixture.starts().count == 1)
        #expect(fixture.received().filter { $0.contains("interrupt") }.count == 1)
        await claude.close()
    }

    @Test func stopWhileWriting() async throws { try await stopWhileWriting(times: 1) }

    @Test func stopTwice() async throws { try await stopWhileWriting(times: 2) }

    @Test func anInterruptStillUnwrittenWhenItsReplyEndsIsDropped() async throws {
        // The fake answers before it reads, and the message is larger than the pipe holds: the interrupt waits behind it.
        // It reads only once the reply has ended, so the interrupt's turn to be written comes after that.
        try fixture.writeScript([gate("answer"), initLine(), done, gate("read"), expect("big"), expect("two"), initLine(), done,
                                 waiting])
        let claude = conversation()
        let picture = AgentPicture(mediaType: "image/png", data: Data(count: 1 << 20))
        let reply = await claude.send(AgentMessage(text: "big", pictures: [picture]))
        await until("the program started") { await claude.programID != nil }
        await claude.stop()
        try open("answer")
        #expect(await events(reply).last == .stopped)
        try open("read")
        #expect(await answer(claude, "two").last == .finished)
        #expect(!fixture.received().contains { $0.contains("interrupt") })
        await claude.close()
    }

    @Test func stopAsTheResultArrives() async throws {
        let round = [#"{"until":"question"}"#, initLine(), delta("x"), done]
        try fixture.writeScript(Array(repeating: round, count: 8).flatMap { $0 } + [waiting])
        let claude = conversation()
        for _ in 0..<8 {
            var reply = await claude.send(AgentMessage(text: "question")).makeAsyncIterator()
            _ = await reply.next()
            #expect(await reply.next() == .text("x"))
            await claude.stop()
            let end = await rest(&reply)
            #expect(end == [.finished] || end == [.stopped])
        }
        #expect(fixture.starts().count == 1)
        await claude.close()
    }

    @Test func aDroppedConversationEndsItsReply() async throws {
        try fixture.writeScript([expect("hi"), initLine(), delta("part"), hang])
        var claude: ClaudeConversation? = conversation()
        let stream = try #require(await claude?.send(AgentMessage(text: "hi")))
        // Passed on, so that the wait for its end can have a limit without the reader going away.
        let (passed, passing) = AsyncStream<AgentEvent>.makeStream()
        let forwarding = Task {
            for await event in stream { passing.yield(event) }
            passing.finish()
        }
        var reply = passed.makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("part"))
        let pid = try #require(await claude?.programID)
        claude = nil
        #expect(await events(passed) == [.stopped])
        await until("the program is gone") { !alive(pid) }
        forwarding.cancel()
    }

    @Test func aReaderThatGoesAwayStopsTheReply() async throws {
        try fixture.writeScript([expect("one"), initLine(), delta("part"), expect("interrupt"), aborted,
                                 expect("two"), initLine(), done, waiting])
        let claude = conversation()
        let stream = await claude.send(AgentMessage(text: "one"))
        let reading = Task { for await _ in stream {} }
        await until("the message arrived") { !fixture.received().isEmpty }
        reading.cancel()
        await until("the reply was stopped") { await !claude.isReplying }
        #expect(await answer(claude, "two").last == .finished)
        await claude.close()
    }

    @Test func aSecondSendWhileAnsweringIsTurnedDown() async throws {
        try fixture.writeScript([expect("one"), initLine(), expect("interrupt"), aborted, waiting])
        let claude = conversation()
        let first = await claude.send(AgentMessage(text: "one"))
        #expect(await answer(claude, "two") == [.failed(.other("Claude is still answering."))])
        await until("the message arrived") { !fixture.received().isEmpty }
        await claude.stop()
        #expect(await events(first).last == .stopped)
        await claude.close()
    }

    // MARK: - Steer

    /// The end of a cut answer, as the program writes it: the part so far as a whole message, then a result.
    private func cut(_ message: String, _ part: String) -> [String] {
        [send(#"{"type":"assistant","message":{"id":"\#(message)","content":[{"type":"text","text":"\#(part)"}]}}"#), done]
    }

    private func turn(_ message: String, _ part: String) -> [String] {
        [initLine(), send(#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"\#(message)"}}}"#),
         delta(part)]
    }

    private func rest(_ reply: inout AsyncStream<AgentEvent>.Iterator) async -> [AgentEvent] {
        var all: [AgentEvent] = []
        while let event = await reply.next() { all.append(event) }
        return all
    }

    @Test func steerGoesOnInTheSameReply() async throws {
        let script = [expect("hi")] + turn("m1", "A") + [expect("more")] + cut("m1", "A") + turn("m2", "B") + [done, waiting]
        try fixture.writeScript(script)
        // Far longer than the test: once the next turn has begun, nothing waits for it.
        let claude = conversation(timing: AgentTiming(settle: .seconds(60)))
        #expect(await claude.steer(AgentMessage(text: "more")) == false) // nothing is running
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await claude.steer(AgentMessage(text: "more")))
        #expect(await rest(&reply) == [.session("s-1"), .text("B"), .finished])
        #expect(fixture.received().last?.contains(#""priority":"now""#) == true)
        await claude.close()
    }

    @Test func twoSteersInOneReply() async throws {
        let script = [expect("hi")] + turn("m1", "A") + [expect("more")] + cut("m1", "A") + turn("m2", "B")
            + [expect("again")] + cut("m2", "B") + turn("m3", "C") + [done, waiting]
        try fixture.writeScript(script)
        let claude = conversation(timing: AgentTiming(settle: .seconds(60)))
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        #expect(await reply.next() == .text("A"))
        #expect(await claude.steer(AgentMessage(text: "more")))
        #expect(await reply.next() == .session("s-1"))
        #expect(await reply.next() == .text("B"))
        #expect(await claude.steer(AgentMessage(text: "again")))
        #expect(await rest(&reply) == [.session("s-1"), .text("C"), .finished])
        await claude.close()
    }

    @Test func aSteerWithNoTurnOfItsOwnEndsTheReplyAndKeepsTheProgram() async throws {
        // Two messages answered by one turn: nothing more comes for the second. The cut answer's end and the next turn's
        // start come in one write, so the wait between them can't run out on a busy Mac.
        let next = #"{"sendAll":[{"type":"result","subtype":"success","is_error":false},"#
            + #"{"type":"system","subtype":"init","session_id":"s-1","tools":[]}]}"#
        let script = [expect("hi")] + turn("m1", "A") + [expect("more"), expect("again"), next, delta("B"), done, expect("two")]
            + turn("m3", "C") + [done, waiting]
        try fixture.writeScript(script)
        let claude = conversation(timing: AgentTiming(settle: .milliseconds(300)))
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await claude.steer(AgentMessage(text: "more")))
        #expect(await claude.steer(AgentMessage(text: "again")))
        #expect(await rest(&reply) == [.session("s-1"), .text("B"), .finished])
        #expect(await answer(claude, "two") == [.session("s-1"), .text("C"), .finished])
        #expect(fixture.starts().count == 1)
        await claude.close()
    }

    /// A reply with a steer whose turn doesn't start in time, then `late` once the test opens "late".
    private func replyBeforeALateTurn(_ claude: ClaudeConversation, _ late: [String]) async throws {
        let script = [expect("hi")] + turn("m1", "A") + [expect("more")] + cut("m1", "A") + [gate("late")] + late
        try fixture.writeScript(script)
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await claude.steer(AgentMessage(text: "more")))
        #expect(await rest(&reply) == [.finished])
        try open("late")
        await until("the late turn began") { await claude.hasLateTurn }
    }

    /// The next message goes to a new program, so nothing of the old one's turn reaches its reply.
    private func expectAFreshProgram(_ claude: ClaudeConversation) async throws {
        try fixture.writeScript([expect("two")] + turn("m3", "next") + [done, waiting])
        let old = try #require(await claude.programID)
        #expect(await answer(claude, "two") == [.session("s-1"), .text("next"), .finished])
        #expect(!alive(old))
        #expect(fixture.starts().count == 2)
        #expect(fixture.starts().last?.arguments.suffix(2) == ["--resume", "s-1"])
    }

    @Test func aLateTurnDoesNotReachTheNextReply() async throws {
        let claude = conversation(timing: AgentTiming(settle: .milliseconds(100)))
        try await replyBeforeALateTurn(claude, turn("m2", "late") + [waiting])
        try await expectAFreshProgram(claude)
        await claude.close()
    }

    @Test func aStrayLineWithNoResultDoesNotSwallowTheNextAnswer() async throws {
        let claude = conversation(timing: AgentTiming(settle: .milliseconds(100)))
        try await replyBeforeALateTurn(claude, [delta("stray"), waiting])
        try await expectAFreshProgram(claude)
        await claude.close()
    }

    @Test func aLateTurnThatEndedIsForgotten() async throws {
        let claude = conversation(timing: AgentTiming(settle: .milliseconds(100)))
        try await replyBeforeALateTurn(claude, turn("m2", "late") + [gate("over"), done, expect("two")] + turn("m3", "next")
            + [done, waiting])
        try open("over")
        await until("the late turn ended") { await !claude.hasLateTurn }
        #expect(await answer(claude, "two") == [.session("s-1"), .text("next"), .finished])
        #expect(fixture.starts().count == 1)
        await claude.close()
    }

    @Test func stopWhileStartingAgainAfterALateTurn() async throws {
        // The search for the program is held while "hold" exists.
        let hold = fixture.root.appendingPathComponent("hold")
        let bin = fixture.bin.path
        let launcher = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: {
            for _ in 0..<3000 where FileManager.default.fileExists(atPath: hold.path) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return bin
        }, extraFolders: [])
        let claude = ClaudeConversation(setup: ClaudeSetup(model: "haiku", session: session, resume: false, webSearch: true),
                                        launcher: launcher, timing: AgentTiming(settle: .milliseconds(100)))
        try await replyBeforeALateTurn(claude, turn("m2", "late") + [waiting])
        let old = try #require(await claude.programID)
        try open("hold")
        let reply = await claude.send(AgentMessage(text: "two"))
        await until("the old program is gone") { await claude.programID == nil && !alive(old) }
        await claude.stop()
        #expect(await events(reply) == [.stopped])
        try FileManager.default.removeItem(at: hold)
        try fixture.writeScript([expect("three"), initLine(), done, waiting])
        #expect(await answer(claude, "three").last == .finished)
        #expect(fixture.starts().count == 2)
        #expect(!fixture.received().contains { $0.contains(#""two""#) })
        await claude.close()
    }

    @Test func stopAfterASteerEndsTheProgram() async throws {
        try fixture.writeScript([expect("hi"), initLine(), delta("A"), expect("more"), expect("interrupt"), aborted, waiting])
        let claude = conversation()
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        _ = await reply.next()
        #expect(await claude.steer(AgentMessage(text: "more")))
        await claude.stop()
        #expect(await reply.next() == .stopped)
        // The waiting message must not be answered into nothing.
        #expect(await claude.programID == nil)
        await claude.close()
    }

    // MARK: - Failures

    private func failure(_ steps: [String], resume: Bool = false, timing: AgentTiming = .init()) async throws -> [AgentEvent] {
        try fixture.writeScript(steps)
        let claude = conversation(resume: resume, timing: timing)
        let all = await answer(claude)
        await claude.close()
        return all
    }

    @Test func limitTextIsKept() async throws {
        let event = send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1794057600}}"#)
        let all = try await failure([expect("hi"), initLine(), event, error("You've hit your limit · resets 3pm"), waiting])
        #expect(all.last == .failed(.limit("You've hit your limit · resets 3pm")))
    }

    @Test func limitsAreReportedAndTheReachedOneGoesWithTheFailure() async throws {
        let allowed = send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","resetsAt":4102444800,"utilization":0.4}}"#)
        let rejected = send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":4102444800}}"#)
        try fixture.writeScript([expect("hi"), initLine(), allowed, rejected, error("You've hit your limit · resets 3pm"), waiting])
        let reports = Reports()
        let claude = ClaudeConversation(setup: ClaudeSetup(model: "haiku", session: session, resume: false, webSearch: true),
                                        launcher: fixture.launcher, onLimits: { reports.add($0) })
        let resets = Date(timeIntervalSince1970: 4_102_444_800)
        let weekly = AgentLimit(name: "Weekly limit", percent: 40, resetsAt: resets)
        let hours = AgentLimit(name: "5-hour limit", percent: 100, resetsAt: resets)
        #expect(await answer(claude).last == .failed(.limit("You've hit your limit · resets 3pm", reached: hours)))
        #expect(reports.list == [AgentLimitsReport([weekly], full: false), AgentLimitsReport([hours], full: false)])
        await claude.close()
    }

    /// The window that turned a message down is allowed again: a later failure is not put down to it.
    @Test func anAllowedEventEndsTheRejection() async throws {
        func event(_ status: String, _ type: String) -> String {
            send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"\#(status)","rateLimitType":"\#(type)","resetsAt":4102444800}}"#)
        }
        let over = try await failure([expect("hi"), initLine(), event("rejected", "five_hour"),
                                      event("allowed", "five_hour"), error("Something else"), waiting])
        #expect(over.last == .failed(.other("Something else")))
        // Another window being allowed says nothing about it.
        let still = try await failure([expect("hi"), initLine(), event("rejected", "five_hour"),
                                       event("allowed", "seven_day"), error("Something else"), waiting])
        let hours = AgentLimit(name: "5-hour limit", percent: 100, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
        #expect(still.last == .failed(.limit("You've reached your Claude usage limit.", reached: hours)))
    }

    /// A refusal that names no window Bismuth knows stands until an allowed event that names none either.
    @Test func anAllowedEventOfAnotherLimitLeavesAnUnnamedRefusal() async throws {
        func event(_ status: String, _ type: String?) -> String {
            let type = type.map { #","rateLimitType":"\#($0)""# } ?? ""
            return send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"\#(status)","resetsAt":4102444800\#(type)}}"#)
        }
        let unnamed = AgentEvent.failed(.limit("You've reached your Claude usage limit."))
        let other = try await failure([expect("hi"), initLine(), event("rejected", "overage"),
                                       event("allowed", "five_hour"), error("Something else"), waiting])
        #expect(other.last == unnamed)
        // With a named refusal beside it, too.
        let both = try await failure([expect("hi"), initLine(), event("rejected", "five_hour"), event("rejected", nil),
                                      event("allowed", "five_hour"), error("Something else"), waiting])
        #expect(both.last == unnamed)
        let over = try await failure([expect("hi"), initLine(), event("rejected", nil),
                                      event("allowed", nil), error("Something else"), waiting])
        #expect(over.last == .failed(.other("Something else")))
    }

    /// Refusals are kept by their type, known or not: each ends only with an allowed event of its own.
    @Test func refusalsAreKeptByType() async throws {
        func event(_ status: String, _ type: String, _ resets: Int = 4_102_444_800) -> String {
            send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"\#(status)","resetsAt":\#(resets),"rateLimitType":"\#(type)"}}"#)
        }
        func ended(_ events: [String]) async throws -> AgentEvent? {
            try await failure([expect("hi"), initLine()] + events + [error("Something else"), waiting]).last
        }
        let unnamed = AgentEvent.failed(.limit("You've reached your Claude usage limit."))
        #expect(try await ended([event("rejected", "overage"), event("allowed", "some_new_type")]) == unnamed)
        #expect(try await ended([event("rejected", "overage"), event("allowed", "overage")]) == .failed(.other("Something else")))
        // The weekly one ends; the 5-hour one was not forgotten.
        let hours = AgentLimit(name: "5-hour limit", percent: 100, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
        #expect(try await ended([event("rejected", "five_hour"), event("rejected", "seven_day", 4_102_448_400),
                                 event("allowed", "seven_day")])
            == .failed(.limit("You've reached your Claude usage limit.", reached: hours)))
    }

    @Test func onlyAnAllowedStatusEndsARefusal() async throws {
        func event(_ status: String?, _ type: String?) -> String {
            let status = status.map { #""status":"\#($0)","# } ?? ""
            let type = type.map { #""rateLimitType":"\#($0)","# } ?? ""
            return send(#"{"type":"rate_limit_event","rate_limit_info":{\#(status)\#(type)"resetsAt":4102444800}}"#)
        }
        func ended(_ events: [String]) async throws -> AgentEvent? {
            try await failure([expect("hi"), initLine()] + events + [error("Something else"), waiting]).last
        }
        let hours = AgentLimit(name: "5-hour limit", percent: 100, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
        let refused = AgentEvent.failed(.limit("You've reached your Claude usage limit.", reached: hours))
        let rejected = event("rejected", "five_hour")
        #expect(try await ended([rejected, event(nil, "five_hour")]) == refused)
        #expect(try await ended([rejected, event("something_new", "five_hour")]) == refused)
        // Without a type it says nothing about a named one.
        #expect(try await ended([rejected, event("allowed", nil)]) == refused)
        #expect(try await ended([rejected, event("allowed_warning", "five_hour")]) == .failed(.other("Something else")))
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [AgentLimitsReport] = []
        func add(_ report: AgentLimitsReport) { lock.withLock { all.append(report) } }
        var list: [AgentLimitsReport] { lock.withLock { all } }
    }

    @Test func notSignedIn() async throws {
        try fixture.writeScript([expect("hi"), initLine(), error("Not logged in · Please run /login"), waiting])
        let claude = conversation()
        #expect(await answer(claude).last == .failed(.notSignedIn))
        // After signing in, a new program reads the login again.
        #expect(await claude.programID == nil)
        await claude.close()
    }

    @Test func resumeOfAMissingSession() async throws {
        let all = try await failure([#"{"stderr":"No conversation found with session ID: x"}"#, #"{"exit":1}"#], resume: true)
        #expect(all == [.failed(.sessionGone)])
    }

    @Test func resumeOfAMissingSessionSaidInAResult() async throws {
        let result = send(#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: x"]}"#)
        let all = try await failure([expect("hi"), result, waiting], resume: true)
        #expect(all == [.failed(.sessionGone)])
    }

    @Test func aSessionAlreadyInUseIsResumedNextTime() async throws {
        try fixture.writeScript([#"{"stderr":"Error: Session ID x is already in use."}"#, #"{"exit":1}"#])
        let claude = conversation()
        #expect(await answer(claude) == [.failed(.crashed)])
        _ = await answer(claude)
        #expect(fixture.starts().last?.arguments.contains("--resume") == true)
        await claude.close()
    }

    @Test func offline() async throws {
        let all = try await failure([expect("hi"), initLine(), error("API Error: Connection error."), waiting])
        #expect(all.last == .failed(.offline))
    }

    @Test func aLimitNeverShowsTheErrorOutput() async throws {
        let event = send(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}"#)
        let all = try await failure([expect("hi"), initLine(), event, #"{"stderr":"secret /path"}"#, #"{"exit":1}"#])
        #expect(all.last == .failed(.limit("You've reached your Claude usage limit.")))
    }

    @Test func crashMidAnswer() async throws {
        let all = try await failure([expect("hi"), initLine(), delta("part"), #"{"exit":1}"#])
        #expect(all == [.session("s-1"), .text("part"), .failed(.crashed)])
    }

    @Test func silentProgram() async throws {
        let all = try await failure([expect("hi"), initLine(), hang], timing: AgentTiming(silent: .milliseconds(100)))
        #expect(all == [.session("s-1"), .failed(.silent)])
    }

    @Test func neverStarts() async throws {
        let all = try await failure([expect("hi"), hang], timing: AgentTiming(starting: .milliseconds(100)))
        #expect(all == [.failed(.notStarting)])
    }

    @Test func notInstalled() async throws {
        try FileManager.default.removeItem(at: fixture.bin.appendingPathComponent("claude"))
        let claude = conversation()
        #expect(await answer(claude) == [.failed(.notInstalled)])
        await claude.close()
    }

    // MARK: - Close

    @Test func closeKillsAStubbornProgram() async throws {
        try fixture.writeScript([expect("hi"), #"{"ignoreSignals":true}"#, initLine(), done, hang])
        let claude = conversation()
        #expect(await answer(claude).last == .finished)
        let pid = try #require(await claude.programID)
        let before = ContinuousClock.now
        await claude.close()
        #expect(ContinuousClock.now - before < .seconds(3))
        #expect(!alive(pid))
    }

    @Test func twoClosesAtOnce() async throws {
        try fixture.writeScript([expect("hi"), #"{"ignoreSignals":true}"#, initLine(), hang])
        let claude = conversation()
        var reply = await claude.send(AgentMessage(text: "hi")).makeAsyncIterator()
        _ = await reply.next()
        let pid = try #require(await claude.programID)
        async let first: Void = claude.close()
        async let second: Void = claude.close()
        _ = await second
        #expect(!alive(pid))
        _ = await first
        #expect(await rest(&reply) == [.stopped])
    }

    @Test func endedProgramsAreForgotten() async throws {
        try fixture.writeScript([expect("hi"), initLine(), done, waiting])
        let claude = conversation(timing: AgentTiming(idle: .milliseconds(10)))
        for _ in 0..<3 {
            #expect(await answer(claude).last == .finished)
            await until("the program closed") { await claude.programID == nil }
        }
        await until("nothing is kept") { await claude.endingCount == 0 }
        await claude.close()
    }

    @Test func aLineTooLongEndsTheReply() async throws {
        let long = String(repeating: "x", count: 4000)
        try fixture.writeScript([expect("hi"), initLine(), delta(long), hang])
        let claude = ClaudeConversation(setup: ClaudeSetup(model: "haiku", session: session, resume: false, webSearch: true),
                                        launcher: fixture.launcher, timing: .init(), lineLimit: 1000)
        #expect(await answer(claude).last == .failed(.crashed))
        #expect(await claude.programID == nil)
        await claude.close()
    }

    @Test func closeEndsWhatTheProgramStarted() async throws {
        // A child of the program in its process group, which outlives the program unless the group is ended.
        let childFile = fixture.root.appendingPathComponent("child")
        let script = "#!/bin/sh\n/bin/sleep 60 </dev/null >/dev/null 2>&1 &\necho $! > '\(childFile.path)'\nexec /bin/cat >/dev/null\n"
        try Data(script.utf8).write(to: fixture.bin.appendingPathComponent("claude"))
        let claude = conversation()
        let reply = await claude.send(AgentMessage(text: "hi"))
        await until("the child started") { (try? String(contentsOf: childFile, encoding: .utf8))?.hasSuffix("\n") == true }
        let child = try #require(Int32(String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .newlines)))
        await claude.close()
        #expect(await events(reply) == [.stopped])
        await until("the child is gone") { !alive(child) }
    }

    @Test func closeWhileSending() async throws {
        try fixture.writeScript([expect("hi"), hang])
        let claude = conversation()
        let reply = await claude.send(AgentMessage(text: "hi"))
        await claude.close()
        #expect(await events(reply) == [.stopped])
        #expect(await claude.programID == nil)
        // A closed conversation starts nothing.
        let starts = fixture.starts().count
        #expect(await answer(claude) == [.stopped])
        #expect(fixture.starts().count == starts)
    }

    // MARK: - Signed in

    private func signedIn(_ steps: [String], limit: Duration = .seconds(10)) async throws -> Bool? {
        try fixture.writeScript(steps)
        return await ClaudeStatus.signedIn(launcher: fixture.launcher, limit: limit)
    }

    @Test func statusGivesUpOnASlowPathLookup() async {
        let launcher = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: {
            // Like the real lookup, this one can't be cancelled.
            await withCheckedContinuation { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + 8) { done.resume(returning: "/nowhere") }
            }
        }, extraFolders: [])
        let before = ContinuousClock.now
        #expect(await ClaudeStatus.signedIn(launcher: launcher, limit: .milliseconds(200)) == nil)
        #expect(ContinuousClock.now - before < .seconds(5))
    }

    @Test func statusReadsLoggedIn() async throws {
        #expect(try await signedIn([send(#"{"loggedIn":true,"email":"someone@example.com"}"#)]) == true)
        #expect(fixture.starts().last?.arguments == ["auth", "status"])
        #expect(try await signedIn([send(#"{"loggedIn":false}"#), #"{"exit":1}"#]) == false)
        #expect(try await signedIn([#"{"raw":"no idea"}"#]) == nil)
        #expect(try await signedIn([hang], limit: .milliseconds(200)) == nil)
        try FileManager.default.removeItem(at: fixture.bin.appendingPathComponent("claude"))
        #expect(try await signedIn([hang]) == nil)
    }
}

extension ClaudeConversation {
    /// `send`, then `stop` before the reply has had a turn on the actor.
    fileprivate func sendAndStop(_ message: AgentMessage) async -> AsyncStream<AgentEvent> {
        let reply = send(message)
        await stop()
        return reply
    }
}
