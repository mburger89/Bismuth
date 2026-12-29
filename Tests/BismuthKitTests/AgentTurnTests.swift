@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// What the scripted conversations are told and what they answer, shared by all of them so a test can read it at any time.
final class AgentScript: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [[AgentEvent]] = []
    private var open: AsyncStream<AgentEvent>.Continuation?
    private var sentMessages: [AgentMessage] = []
    private var steeredMessages: [AgentMessage] = []
    private var steerAnswer = true
    private var stopCount = 0
    private var closeCount = 0

    private var steerIsHeld = false
    private var closeIsHeld = false

    /// While set, `steer` does not answer.
    var holdsSteers: Bool {
        get { lock.withLock { steerIsHeld } }
        set { lock.withLock { steerIsHeld = newValue } }
    }

    /// A close begun while this is set returns only once it is cleared.
    var holdsCloses: Bool {
        get { lock.withLock { closeIsHeld } }
        set { lock.withLock { closeIsHeld = newValue } }
    }

    /// The open reply's stream ends with no final event.
    func end() {
        lock.withLock {
            open?.finish()
            open = nil
        }
    }

    var sent: [AgentMessage] { lock.withLock { sentMessages } }
    var steered: [AgentMessage] { lock.withLock { steeredMessages } }
    var stops: Int { lock.withLock { stopCount } }
    var closes: Int { lock.withLock { closeCount } }

    var takesSteers: Bool {
        get { lock.withLock { steerAnswer } }
        set { lock.withLock { steerAnswer = newValue } }
    }

    /// The whole answer to a coming message, in order of the calls. A message with none waits for `emit`.
    func answer(_ events: [AgentEvent]) { lock.withLock { queued.append(events) } }

    /// Adds events to the reply that is open; a final one ends it.
    func emit(_ events: AgentEvent...) { emit(events) }

    func emit(_ events: [AgentEvent]) {
        lock.withLock {
            for event in events { yield(event) }
        }
    }

    private func yield(_ event: AgentEvent) {
        open?.yield(event)
        switch event {
        case .finished, .stopped, .failed:
            open?.finish()
            open = nil
        default: break
        }
    }

    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        lock.withLock {
            sentMessages.append(message)
            open = continuation
            if !queued.isEmpty {
                for event in queued.removeFirst() { yield(event) }
            }
        }
        return stream
    }

    func steer(_ message: AgentMessage) -> Bool {
        lock.withLock {
            steeredMessages.append(message)
            return steerAnswer
        }
    }

    func stop() {
        lock.withLock {
            stopCount += 1
            yield(.stopped)
        }
    }

    func close() {
        lock.withLock {
            closeCount += 1
            yield(.stopped)
        }
    }
}

actor ScriptedConversation: AgentConversation {
    let script: AgentScript
    init(_ script: AgentScript) { self.script = script }
    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> { script.send(message) }
    func steer(_ message: AgentMessage) async -> Bool {
        let taken = script.steer(message)
        while script.holdsSteers { try? await Task.sleep(for: .milliseconds(5)) }
        return taken
    }
    func stop() async { script.stop() }
    func close() async {
        let held = script.holdsCloses
        script.close()
        while held, script.holdsCloses { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// Keeps every stream it gave out open, so a test can send events after a reply or its conversation is over.
private actor LeakyConversation: AgentConversation {
    private(set) var streams: [AsyncStream<AgentEvent>.Continuation] = []
    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        streams.append(continuation)
        return stream
    }
    func steer(_ message: AgentMessage) async -> Bool { false }
    func stop() async {}
    func close() async {}
}

/// The app's way to make conversations, replaced: what was asked for, and the script they all follow.
@MainActor
private final class Agents {
    let script = AgentScript()
    private(set) var made: [(agent: ChatAgent, resume: Bool)] = []

    init(_ f: AppFixture) async {
        f.app.makeConversation = { [self] agent, resume in
            made.append((agent, resume))
            return ScriptedConversation(script)
        }
        f.app.setAgentsOn(true)
        await f.app.refreshAgents()
    }
}

private let opus = ChatAgent(kind: .claude, model: "opus", modelName: "Opus")
private let sonnet = ChatAgent(kind: .claude, model: "sonnet", modelName: "Sonnet")
private let gpt = ChatAgent(kind: .codex, model: "gpt-x", modelName: "X")

/// One pixel.
private let png = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpkTQAAAABJRU5ErkJggg==")!

@MainActor
private func claude(_ f: AppFixture) throws -> ChatSession {
    f.app.choose(opus)
    return try #require(f.app.current)
}

@MainActor
private func codex(_ f: AppFixture, _ agent: ChatAgent = gpt) throws -> ChatSession {
    f.app.choose(agent)
    return try #require(f.app.current)
}

@MainActor
private func ended(_ session: ChatSession) async {
    #expect(await waitUntil { !session.isGenerating })
}

@MainActor
private func notices(_ session: ChatSession) -> [String] {
    session.log.blocks.compactMap { if case .notice(_, _, let text) = $0 { text } else { nil } }
}

@MainActor
private func answers(_ session: ChatSession) -> [String] {
    session.log.blocks.compactMap { if case .assistantText(_, let text, _) = $0 { text } else { nil } }
}

@MainActor
private func users(_ session: ChatSession) -> [String] {
    session.log.blocks.compactMap { if case .user(_, let text, _) = $0 { text } else { nil } }
}

@MainActor
private func tools(_ session: ChatSession) -> [ToolBlockRecord] {
    session.log.blocks.compactMap { if case .tool(_, let record) = $0 { record } else { nil } }
}

@MainActor
private func picture(_ f: AppFixture, _ chat: UUID, _ name: String) throws -> ImageAttachment {
    let file = try f.app.attachmentStore.save(png, ext: "png", chatID: chat)
    return ImageAttachment(name: name, file: file, pixelWidth: 1, pixelHeight: 1, byteCount: png.count)
}

private func video() -> ImageAttachment {
    let clip = VideoClip(seconds: 2, start: 0, end: 2, moments: [VideoMoment(seconds: 0, files: ["f.png"], startsScene: true)])
    return ImageAttachment(name: "v.mp4", file: "f.png", pixelWidth: 1, pixelHeight: 1, byteCount: 1, clip: clip)
}

@Suite(.serialized) @MainActor struct AgentTurnTests {
    @Test func answerIsShownAndSaved() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s-1"), .thinking("hm"), .text("Hel"), .text("lo"), .finished])
            session.send("hi")
            #expect(session.working?.wait == .reading)
            await ended(session)
            await f.app.flushSaves()

            #expect(agents.script.sent == [AgentMessage(text: "hi")])
            #expect(agents.made.count == 1)
            #expect(!agents.made[0].resume)
            #expect(session.agent?.session == "s-1")
            #expect(session.working == nil)
            #expect(notices(session).isEmpty)
            #expect(answers(session) == ["Hello"])
            guard case .assistantText(_, _, let name)? = session.log.blocks.last else { Issue.record("no answer"); return }
            #expect(name == "Claude Opus")
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText) == ["hi", "Hello"])
            #expect(saved.agent?.session == "s-1")

            // The next message goes to the same conversation, without what was said before.
            agents.script.answer([.session("s-1"), .text("again"), .finished])
            session.send("more")
            await ended(session)
            #expect(agents.script.sent.last == AgentMessage(text: "more"))
            #expect(agents.made.count == 1)
        }
    }

    @Test func theSessionIsSavedBeforeTheReplyEnds() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("s-early"))
            #expect(await waitUntil { session.agent?.session == "s-early" })
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.agent?.session == "s-early")
            agents.script.emit(.finished)
            await ended(session)
        }
    }

    @Test func engineIsNeverAsked() async throws {
        let params = FileManager.default.temporaryDirectory.appendingPathComponent("agent-params-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: params) }
        try await withFixture(script: ["tokens": ["no"], "recordParamsTo": params.path]) { f in
            let agents = await Agents(f)
            await f.app.refreshModels()
            let session = try claude(f)
            let turn = session.turnID
            var generates = 0
            session.beforeGenerate = { generates += 1 }
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            #expect(f.app.turnLine.current == nil)
            #expect(f.app.turnLine.waiting.isEmpty)
            #expect(!session.holdsTurn)
            #expect(session.turnID != turn)
            agents.script.emit(.text("yes"), .finished)
            await ended(session)
            #expect(generates == 0)
            #expect(f.app.loadHistory.isEmpty)
            #expect(f.app.loadedModelID == nil)
            #expect(!session.turnOpen)
            #expect(!FileManager.default.fileExists(atPath: params.path))
        }
    }

    @Test func runsBesideALocalReply() async throws {
        try await withFixture(script: ["tokens": (0..<4000).map { "w\($0) " }, "delayMs": 25]) { f in
            let agents = await Agents(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let local = try #require(f.app.current)
            local.send("local")
            f.app.newChat()
            let other = try claude(f)
            #expect(other !== local)
            other.send("online")
            #expect(await waitUntil { agents.script.sent.count == 1 && !answers(local).isEmpty })
            #expect(local.isGenerating && other.isGenerating)
            #expect(f.app.runningChatIDs == [local.id, other.id])
            agents.script.emit(.text("there"), .finished)
            await ended(other)
            #expect(local.isGenerating)
            local.stop()
            await ended(local)
            #expect(answers(other) == ["there"])
            #expect(answers(local).joined().hasPrefix("w0 "))
        }
    }

    @Test func localChatNeverReachesAnAgent() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            await f.send("one")
            f.app.current?.rerunLast()
            await ended(try #require(f.app.current))
            #expect(agents.made.isEmpty)
            #expect(agents.script.sent.isEmpty)
        }
    }

    @Test func agentChatNeverReachesTheEngine() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try claude(f)
            var generates = 0
            session.beforeGenerate = { generates += 1 }
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("one")
            await ended(session)
            // Another local model is selected meanwhile, from another chat.
            let local = f.app.newSession(by: .connection(1))
            _ = local
            let loads = f.app.loadHistory.count
            await f.app.select(model: try f.model(AppFixture.medium))
            agents.script.answer([.session("s"), .text("b"), .finished])
            session.send("two")
            await ended(session)
            #expect(generates == 0)
            #expect(f.app.loadHistory.count <= loads + 1)
            #expect(answers(session) == ["a", "b"])
            #expect(session.compact(hint: nil) == "Not available in chats with Claude.")
        }
    }

    @Test func stopKeepsPartialText() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.text("half"), .toolStarted(id: "t1", name: "WebSearch", input: ["query": .string("q")]))
            #expect(await waitUntil { !tools(session).isEmpty })
            session.stop()
            await ended(session)
            await f.app.flushSaves()
            #expect(agents.script.stops >= 1)
            #expect(answers(session) == ["half"])
            #expect(tools(session).map(\.status) == [.stopped])
            #expect(notices(session) == ["Stopped."])
            #expect(session.lastOutcome == .stoppedByUser)
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText).contains("half"))
        }
    }

    @Test func withoutASessionTheChatGoesAlong() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.failed(.offline)])
            session.send("one")
            await ended(session)
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("two")
            await ended(session)
            #expect(agents.script.sent.last?.text == "Earlier in this chat:\n\nUser: one\n\nThe next message:\n\ntwo")
            // The conversation that was sent to may hold the first message already, so it is not used again.
            #expect(agents.made.count == 2)
            #expect(agents.script.closes == 1)
        }
    }

    @Test func toolEventsBecomeRows() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([
                .toolStarted(id: "t1", name: "WebSearch", input: ["query": .string("swift 6")]),
                .toolFinished(id: "t1", result: "found", failed: false),
                .toolStarted(id: "t2", name: "WebFetch", input: ["url": .string("https://example.test/a?b=1")]),
                .toolFinished(id: "t2", result: "boom", failed: true),
                .toolStarted(id: "t3", name: "apply_patch", input: [:]),
                .refused(tool: "apply_patch"),
                .toolFinished(id: "t3", result: "no", failed: true),
                .refused(tool: "shell"),
                .text("done"), .finished,
            ])
            session.send("look it up")
            await ended(session)
            let rows = tools(session)
            #expect(rows.map(\.status) == [.done, .failed, .denied, .denied])
            #expect(rows.map(\.call.name) == ["WebSearch", "WebFetch", "apply_patch", "shell"])
            #expect(rows.first?.result == "found")
            #expect(ToolBlockView.summary(rows[0].call) == "Searched the web: swift 6")
            #expect(ToolBlockView.summary(rows[1].call) == "Read https://example.test/a?b=1")
            #expect(session.approvals.isEmpty)
            #expect(answers(session) == ["done"])
        }
    }

    @Test func queueGoesNext() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            guard case .queued = session.submit("two", images: []) else { Issue.record("not queued"); return }
            agents.script.answer([.session("s"), .text("second"), .finished])
            agents.script.emit(.session("s"), .text("first"), .finished)
            #expect(await waitUntil { agents.script.sent.count == 2 && !session.isGenerating })
            #expect(agents.script.sent.map(\.text) == ["one", "two"])
            #expect(answers(session) == ["first", "second"])
            #expect(session.queue.isEmpty)
        }
    }

    @Test func steerJoinsTheReply() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("s"), .text("start"))
            #expect(await waitUntil { answers(session) == ["start"] })
            guard case .queued(let id) = session.submit("also this", images: []) else { Issue.record("not queued"); return }
            #expect(session.steerQueued(id) == .steering)
            #expect(await waitUntil { session.agentHeldSteers == [id] })
            #expect(agents.script.steered == [AgentMessage(text: "also this")])
            agents.script.emit(.session("s"), .text("answering that"), .finished)
            await ended(session)
            #expect(agents.script.sent.count == 1)
            #expect(users(session) == ["one", "also this"])
            #expect(answers(session) == ["start", "answering that"])
            #expect(session.log.steeredUserIDs.count == 1)
            #expect(notices(session).isEmpty)
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.steeredUserIDs?.count == 1)
            #expect(saved.blocks.compactMap(\.searchableText) == ["one", "start", "also this", "answering that"])
        }
    }

    @Test func steerFallsBackToTheQueue() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            agents.script.takesSteers = false
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            guard case .queued(let id) = session.submit("later", images: []) else { Issue.record("not queued"); return }
            #expect(session.steerQueued(id) == .steering)
            #expect(await waitUntil { agents.script.steered.count == 1 && session.queue.items.first?.state == .queued })
            #expect(users(session) == ["one"])
            agents.script.answer([.session("s"), .text("second"), .finished])
            agents.script.emit(.session("s"), .text("first"), .finished)
            #expect(await waitUntil { agents.script.sent.count == 2 && !session.isGenerating })
            #expect(agents.script.sent.map(\.text) == ["one", "later"])
            #expect(session.log.steeredUserIDs.isEmpty)
        }
    }

    @Test func editStartsOverWithTheTranscript() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s1"), .thinking("not sent"), .text("First answer"), .finished])
            session.send("first")
            await ended(session)
            agents.script.answer([.session("s1"), .text("Second answer"), .finished])
            session.send("second")
            await ended(session)
            let edited = try #require(session.log.blocks.reversed().compactMap { block -> String? in
                if case .user(let id, _, _) = block { id } else { nil }
            }.first)

            agents.script.answer([.session("s2"), .text("New answer"), .finished])
            session.edit(edited, newText: "second, edited")
            await ended(session)
            #expect(agents.script.sent.last?.text
                == "Earlier in this chat:\n\nUser: first\n\nAssistant: First answer\n\nThe next message:\n\nsecond, edited")
            #expect(agents.script.closes == 1)
            #expect(agents.made.count == 2)
            #expect(!agents.made[1].resume)
            #expect(agents.made[1].agent.session == nil)
            #expect(session.agent?.session == "s2")
            #expect(answers(session) == ["First answer", "New answer"])

            // Once: the session holds it now.
            agents.script.answer([.session("s2"), .text("third answer"), .finished])
            session.send("third")
            await ended(session)
            #expect(agents.script.sent.last?.text == "third")

            // Run again does the same.
            agents.script.answer([.session("s3"), .text("third again"), .finished])
            session.rerunLast()
            await ended(session)
            #expect(agents.script.sent.last?.text == "Earlier in this chat:\n\nUser: first\n\nAssistant: First answer\n\n"
                + "User: second, edited\n\nAssistant: New answer\n\nThe next message:\n\nthird")
            #expect(session.agent?.session == "s3")
        }
    }

    @Test func picturesGoAlong() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            var earlier: [ImageAttachment] = []
            for i in 1...8 { earlier.append(try picture(f, session.id, "old\(i)")) }
            agents.script.answer([.session("s"), .text("seen"), .finished])
            #expect(session.send("eight", images: earlier) == nil)
            await ended(session)
            #expect(agents.script.sent.last?.pictures.count == 8)
            #expect(agents.script.sent.last?.pictures.first == AgentPicture(mediaType: "image/png", data: png))

            let new = try picture(f, session.id, "new")
            agents.script.answer([.session("s"), .text("ok"), .finished])
            #expect(session.send("one more", images: [new]) == nil)
            await ended(session)
            #expect(agents.script.sent.last?.pictures.count == 1)

            // A new session takes the newest earlier pictures, as far as one message allows, and names the rest.
            agents.script.answer([.session("s2"), .text("ok"), .finished])
            session.rerunLast()
            await ended(session)
            #expect(agents.script.sent.last?.pictures.count == 8)
            let text = try #require(agents.script.sent.last?.text)
            #expect(text.contains("[picture: old1]"))
            #expect(!text.contains("[picture: old2]"))
            #expect(!text.contains("[picture: new]"))
        }
    }

    /// A steer the program took before it said the session is gone is in the chat, so the retry has to carry it.
    @Test func sessionGoneRetryKeepsTheSteeredMessage() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s-1"), .text("first"), .finished])
            session.send("one")
            await ended(session)

            session.send("two")
            #expect(await waitUntil { agents.script.sent.count == 2 })
            guard case .queued(let id) = session.submit("and this", images: []) else { Issue.record("not queued"); return }
            _ = session.steerQueued(id)
            #expect(await waitUntil { agents.script.steered.count == 1 })
            agents.script.answer([.session("s-2"), .text("both"), .finished])
            agents.script.emit(.failed(.sessionGone))
            await ended(session)

            #expect(agents.script.sent.count == 3)
            #expect(agents.script.sent.last?.text
                == "Earlier in this chat:\n\nUser: one\n\nAssistant: first\n\nUser: two\n\nThe next message:\n\nand this")
            #expect(users(session) == ["one", "two", "and this"])
            #expect(answers(session) == ["first", "both"])
            #expect(session.queue.isEmpty)
        }
    }

    @Test func sessionGoneRetriesOnce() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("old"), .text("kept"), .finished])
            session.send("first")
            await ended(session)

            agents.script.answer([.failed(.sessionGone)])
            agents.script.answer([.session("new"), .text("back"), .finished])
            session.send("second")
            await ended(session)
            #expect(agents.script.sent.map(\.text) == ["first", "second",
                "Earlier in this chat:\n\nUser: first\n\nAssistant: kept\n\nThe next message:\n\nsecond"])
            #expect(agents.made.count == 2)
            #expect(!agents.made[1].resume)
            #expect(session.agent?.session == "new")
            #expect(notices(session).isEmpty)
            #expect(answers(session) == ["kept", "back"])

            // Twice in a row: its line, and the next send starts afresh.
            agents.script.answer([.failed(.sessionGone)])
            agents.script.answer([.failed(.sessionGone)])
            session.send("third")
            await ended(session)
            #expect(agents.script.sent.count == 5)
            #expect(notices(session) == [AgentFailure.sessionGone.line(.claude)])
            #expect(session.agent?.session == nil)
        }
    }

    @Test func limitLineAndSendAgain() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.failed(.limit("Limit reached, resets at 5pm"))])
            session.send("hi")
            await ended(session)
            #expect(notices(session) == ["Limit reached, resets at 5pm"])
            #expect(users(session) == ["hi"])
            agents.script.answer([.session("s"), .text("now"), .finished])
            session.rerunLast()
            await ended(session)
            #expect(agents.script.sent.map(\.text) == ["hi", "hi"])
            #expect(notices(session).isEmpty)
            #expect(answers(session) == ["now"])
        }
    }

    @Test func aStreamThatJustEndsIsACrash() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.end()
            await ended(session)
            #expect(notices(session) == ["Claude Code stopped unexpectedly. Send again to restart it."])
            #expect(session.lastOutcome == .failed)
        }
    }

    @Test func videoIsRefused() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            let line = "Claude can't watch videos."
            #expect(session.send("watch", images: [video()]) == line)
            #expect(session.submit("watch", images: [video()]) == .refused(line))
            #expect(session.log.blocks.isEmpty)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            #expect(session.submit("watch", images: [video()]) == .refused(line))
            #expect(session.queue.isEmpty)
            agents.script.emit(.finished)
            await ended(session)
        }
    }

    @Test func switchedOffSendsNothing() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("one")
            await ended(session)
            f.app.setAgentsOn(false)
            session.send("two")
            await ended(session)
            #expect(agents.script.sent.count == 1)
            #expect(notices(session) == ["Claude and Codex are switched off in Settings."])
            // A retry then loses nothing.
            let blocks = users(session)
            session.rerunLast()
            await ended(session)
            #expect(users(session) == blocks)
            #expect(answers(session) == ["a"])
            #expect(agents.script.sent.count == 1)
        }
    }

    @Test func switchingOffKeepsTheQueue() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            _ = session.submit("two", images: [])
            f.app.setAgentsOn(false)
            await ended(session)
            #expect(session.queue.items.map(\.text) == ["two"])
            #expect(users(session) == ["one"])
        }
    }

    @Test func aModelChangeEndsTheReplyAndTheQueueGoesOn() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("s"), .text("part"))
            #expect(await waitUntil { answers(session) == ["part"] })
            _ = session.submit("two", images: [])
            agents.script.answer([.session("s"), .text("new model"), .finished])
            f.app.choose(sonnet)
            #expect(await waitUntil { agents.script.sent.count == 2 && !session.isGenerating })
            #expect(notices(session) == [AppModel.modelChangedNotice])
            #expect(agents.made.count == 2)
            #expect(agents.made[1].agent.model == "sonnet")
            #expect(agents.made[1].resume)
            #expect(answers(session) == ["part", "new model"])
        }
    }

    @Test func aWebSearchChangeEndsTheReplyAndTheQueueGoesOn() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            _ = session.submit("two", images: [])
            agents.script.answer([.text("without the web"), .finished])
            f.app.setAgentWebSearch(false)
            #expect(await waitUntil { agents.script.sent.count == 2 && !session.isGenerating })
            #expect(notices(session) == ["Stopped."])
            #expect(agents.made.count == 2)
        }
    }

    @Test func deleteWhileWritingLeavesNothing() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("s"), .text("part"))
            #expect(await waitUntil { answers(session) == ["part"] })
            _ = session.submit("two", images: [])
            await f.app.delete(session.id)
            await ended(session)
            await f.app.flushSaves()
            #expect(agents.script.sent.count == 1)
            #expect(agents.script.closes == 1)
            #expect((try? await f.chats.load(session.id)) == nil)
        }
    }

    @Test func quitWhileWritingKeepsText() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("s"), .text("part"))
            #expect(await waitUntil { answers(session) == ["part"] })
            _ = session.submit("two", images: [])
            await f.app.shutdown()
            #expect(!session.isGenerating)
            #expect(agents.script.closes == 1)
            #expect(agents.script.sent.count == 1)
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText).contains("part"))
            #expect(saved.agent?.session == "s")
        }
    }

    @Test func statusSaysItLeaves() async throws {
        try await withFixture { f in
            _ = await Agents(f)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try claude(f)
            session.contextPercent = 40
            session.replySpeed = 12
            #expect(session.status == ChatStatus(modelName: "Claude Opus \u{00B7} Leaves this Mac", contextPercent: nil,
                                                 tokensPerSecond: nil))
        }
    }

    // MARK: - A message the program never took

    /// One answered message, then a second whose reply ends by `second` before the program reports a turn, then a third.
    private func thirdMessage(_ second: (ChatSession, Agents, AppFixture) async throws -> Void) async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("one")
            await ended(session)
            try await second(session, agents, f)
            await ended(session)
            #expect(session.agent?.session == nil)
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.agent?.session == nil)
            agents.script.answer([.session("t"), .text("b"), .finished])
            session.send("three")
            await ended(session)
            #expect(agents.script.sent.last?.text
                == "Earlier in this chat:\n\nUser: one\n\nAssistant: a\n\nUser: two\n\nThe next message:\n\nthree")
            #expect(agents.made.last?.resume == false)
            #expect(session.agent?.session == "t")
        }
    }

    @Test func switchedOffThenOnSendsWhatWasNeverSent() async throws {
        try await thirdMessage { session, _, f in
            f.app.setAgentsOn(false)
            session.send("two")
            await ended(session)
            f.app.setAgentsOn(true)
        }
    }

    @Test func aStopBeforeTheFirstEventSendsTheMessageAgain() async throws {
        try await thirdMessage { session, agents, _ in
            session.send("two")
            #expect(await waitUntil { agents.script.sent.count == 2 })
            session.stop()
            await ended(session)
            #expect(notices(session) == ["Stopped."])
        }
    }

    @Test func anEarlyCrashSendsTheMessageAgain() async throws {
        try await thirdMessage { session, agents, _ in
            agents.script.answer([.failed(.crashed)])
            session.send("two")
        }
    }

    @Test func aStopDuringTheSessionGoneRetry() async throws {
        try await thirdMessage { session, agents, _ in
            agents.script.answer([.failed(.sessionGone)])
            session.send("two")
            #expect(await waitUntil { agents.script.sent.count == 3 })
            session.stop()
            await ended(session)
            #expect(notices(session) == ["Stopped."])
            #expect(agents.script.sent.count == 3)
        }
    }

    @Test func aStopBeforeTheRetryIsSentSendsNoRetry() async throws {
        try await thirdMessage { session, agents, _ in
            agents.script.holdsCloses = true
            agents.script.answer([.failed(.sessionGone)])
            session.send("two")
            #expect(await waitUntil { agents.script.closes == 1 })
            session.stop()
            await ended(session)
            #expect(agents.script.sent.count == 2)
            agents.script.holdsCloses = false
        }
    }

    // MARK: - One program for a session

    /// An answered chat whose conversation `change` ends, with a close that takes until the test lets it go.
    private func nextMessageWaits(_ change: (AppFixture) -> Void) async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("one")
            await ended(session)
            agents.script.holdsCloses = true
            change(f)
            #expect(await waitUntil { agents.script.closes == 1 })
            agents.script.answer([.session("s"), .text("b"), .finished])
            session.send("two")
            try await Task.sleep(for: .milliseconds(200))
            #expect(agents.made.count == 1)
            #expect(agents.script.sent.count == 1)
            agents.script.holdsCloses = false
            await ended(session)
            #expect(agents.made.count == 2)
            #expect(agents.made.last?.resume == true)
            #expect(agents.script.sent.last?.text == "two")
        }
    }

    @Test func aWebSearchChangeWaitsForTheOldProgram() async throws {
        try await nextMessageWaits { $0.app.setAgentWebSearch(false) }
    }

    @Test func aModelChangeWaitsForTheOldProgram() async throws {
        try await nextMessageWaits { $0.app.choose(sonnet) }
    }

    @Test func stopEndsTheWaitForTheOldProgram() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.answer([.session("s"), .text("a"), .finished])
            session.send("one")
            await ended(session)
            agents.script.holdsCloses = true
            f.app.choose(sonnet)
            session.send("two")
            try await Task.sleep(for: .milliseconds(50))
            let stopped = ContinuousClock.now
            session.stop()
            await ended(session)
            #expect(ContinuousClock.now - stopped < .seconds(2))
            #expect(agents.script.sent.count == 1)
            #expect(notices(session) == ["Stopped."])
            agents.script.holdsCloses = false
        }
    }

    @Test func anotherChatsProgramIsNotWaitedFor() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let first = try claude(f)
            agents.script.answer([.session("s"), .text("a"), .finished])
            first.send("one")
            await ended(first)
            agents.script.holdsCloses = true
            f.app.newChat()
            #expect(await waitUntil { agents.script.closes == 1 })
            let other = try claude(f)
            agents.script.answer([.session("o"), .text("b"), .finished])
            other.send("two")
            #expect(await waitUntil(timeout: .seconds(2)) { !other.isGenerating })
            #expect(answers(other) == ["b"])
            agents.script.holdsCloses = false
        }
    }

    // MARK: - Where a steered message goes

    /// A reply that has started, with `texts` queued and marked to steer.
    private func steering(_ agents: Agents, _ session: ChatSession, _ texts: [String]) async throws -> [String] {
        session.send("one")
        #expect(await waitUntil { agents.script.sent.count == 1 })
        agents.script.emit(.session("s"), .text("start"))
        #expect(await waitUntil { answers(session) == ["start"] })
        var ids: [String] = []
        for text in texts {
            guard case .queued(let id) = session.submit(text, images: []) else { throw CancellationError() }
            #expect(session.steerQueued(id) == .steering)
            ids.append(id)
        }
        return ids
    }

    @Test func oldTextStaysAboveSteeredMessages() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            let ids = try await steering(agents, session, ["first steer", "second steer"])
            #expect(await waitUntil { session.agentHeldSteers == ids })
            #expect(session.working?.wait == .working)
            // Accepted, so it can't be taken back.
            session.deleteQueued(ids[0])
            #expect(session.takeQueued(ids[1]) == nil)
            agents.script.emit(.text(" and the rest"))
            #expect(await waitUntil { answers(session) == ["start and the rest"] })
            #expect(session.working?.wait == .working)
            #expect(users(session) == ["one"])
            agents.script.emit(.session("s"))
            #expect(await waitUntil { users(session) == ["one", "first steer", "second steer"] })
            #expect(session.working?.wait == .working)
            #expect(session.queue.isEmpty)
            agents.script.emit(.text("new"))
            #expect(await waitUntil { session.working == nil })
            agents.script.emit(.finished)
            await ended(session)
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText)
                == ["one", "start and the rest", "first steer", "second steer", "new"])
            #expect(saved.steeredUserIDs?.count == 2)
            #expect(saved.agent?.session == "s")
            #expect(agents.script.sent.count == 1)
        }
    }

    /// The reply ends before the program starts on the steered message: it is in the chat, not queued again, and the next
    /// message carries it.
    @Test func aSteerLandingAsTheReplyEnds() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            agents.script.holdsSteers = true
            _ = try await steering(agents, session, ["late"])
            #expect(await waitUntil { agents.script.steered.count == 1 })
            agents.script.emit(.finished)
            agents.script.holdsSteers = false
            await ended(session)
            #expect(users(session) == ["one", "late"])
            #expect(session.log.steeredUserIDs.count == 1)
            #expect(session.queue.isEmpty)
            #expect(agents.script.sent.count == 1)
            #expect(session.agent?.session == nil)
            agents.script.answer([.session("t"), .finished])
            session.send("next")
            await ended(session)
            #expect(agents.script.sent.last?.text
                == "Earlier in this chat:\n\nUser: one\n\nAssistant: start\n\nUser: late\n\nThe next message:\n\nnext")
        }
    }

    @Test func aHeldSteerSurvivesStopAndQuit() async throws {
        for quits in [false, true] {
            try await withFixture { f in
                let agents = await Agents(f)
                let session = try claude(f)
                let ids = try await steering(agents, session, ["held"])
                #expect(await waitUntil { session.agentHeldSteers == ids })
                if quits { await f.app.shutdown() } else { session.stop() }
                await ended(session)
                await f.app.flushSaves()
                let saved = try await f.chats.load(session.id)
                #expect(saved.blocks.compactMap(\.searchableText).filter { $0 != "Stopped." } == ["one", "start", "held"])
                #expect(saved.steeredUserIDs?.count == 1)
                #expect(session.queue.isEmpty)
                #expect(agents.script.sent.count == 1)
            }
        }
    }

    // MARK: - Holders and late events

    @Test func theLastHolderLeavingLetsTheReplyFinish() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            f.app.newChat()
            agents.script.emit(.session("s"), .text("done anyway"), .finished)
            await ended(session)
            #expect(await waitUntil { agents.script.closes == 1 })
            // The session is let go after the close, not with it.
            #expect(await waitUntil(timeout: .seconds(60)) { !f.app.liveSessions.contains { $0 === session } })
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.blocks.compactMap(\.searchableText) == ["one", "done anyway"])
        }
    }

    @Test func lateEventsFromAReplacedConversationAreIgnored() async throws {
        try await withFixture { f in
            _ = await Agents(f)
            var made: [LeakyConversation] = []
            f.app.makeConversation = { _, _ in
                made.append(LeakyConversation())
                return made[made.count - 1]
            }
            let session = try claude(f)
            session.send("one")
            #expect(await waitUntil { made.count == 1 })
            var old: [AsyncStream<AgentEvent>.Continuation] = []
            while old.isEmpty { old = await made[0].streams }
            old[0].yield(.session("s"))
            old[0].yield(.text("a"))
            old[0].yield(.finished)
            await ended(session)
            f.app.choose(sonnet)
            session.send("two")
            #expect(await waitUntil { made.count == 2 })
            var new: [AsyncStream<AgentEvent>.Continuation] = []
            while new.isEmpty { new = await made[1].streams }
            old[0].yield(.session("stale"))
            old[0].yield(.text("stale"))
            new[0].yield(.session("s"))
            new[0].yield(.text("b"))
            new[0].yield(.finished)
            await ended(session)
            #expect(answers(session) == ["a", "b"])
            #expect(session.agent?.session == "s")
        }
    }

    // MARK: - Codex

    @Test func codexAnswer() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            agents.script.answer([
                .session("th-1"), .thinking("hm"),
                .toolStarted(id: "w1", name: "web_search", input: ["query": .string("swift 6")]),
                .toolFinished(id: "w1", result: "Swift\nhttps://example.test", failed: false),
                .toolStarted(id: "w2", name: "web_search", input: ["query": .string("")]),
                .toolFinished(id: "w2", result: "", failed: false),
                .refused(tool: "Edit"), .text("found it"), .finished,
            ])
            session.send("look it up")
            await ended(session)
            #expect(agents.made.map(\.agent) == [gpt])
            #expect(session.agent?.session == "th-1")
            #expect(answers(session) == ["found it"])
            let rows = tools(session)
            #expect(rows.map(\.status) == [.done, .done, .denied])
            #expect(rows.map { ToolBlockView.summary($0.call) } == ["Searched the web: swift 6", "Searched the web", "Edit"])
            #expect(session.status == ChatStatus(modelName: "Codex X \u{00B7} Leaves this Mac", contextPercent: nil,
                                                 tokensPerSecond: nil))
            #expect(notices(session).isEmpty)
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            #expect(saved.agent?.session == "th-1")
        }
    }

    @Test func codexModelsAppearAfterFirstUse() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f, ChatAgent(kind: .codex, model: "", modelName: ""))
            #expect(f.app.codexModels.isEmpty)
            let models = [AgentModel(id: "a", name: "A-1"), AgentModel(id: "b", name: "B-2")]
            agents.script.answer([.session("th"), .models(models), .text("hi"), .finished])
            session.send("hi")
            await ended(session)
            #expect(f.app.codexModels == models)
            // The chat keeps Codex's own choice until a row is picked.
            #expect(session.agent?.title == "Codex")
            await f.app.flushSaves()
            let next = f.relaunch()
            await next.start()
            #expect(next.codexModels == models)
            await next.shutdown()
        }
    }

    /// Codex says in its own words that it no longer has the model; its new list replaces the rows, and picking one goes
    /// on in the same chat.
    @Test func aModelCodexNoLongerHas() async throws {
        try await withFixture { f in
            // A stand-in Codex, so the picker has its rows.
            let bin = f.root.appendingPathComponent("agent-bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let program = bin.appendingPathComponent("codex")
            try "#!/bin/sh\nexit 0\n".write(to: program, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
            let data = f.app.dataDirectory, home = f.root, path = bin.path
            f.app.makeLauncher = { AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: []) }
            let agents = await Agents(f)
            f.app.noteCodexModels([AgentModel(id: "gpt-x", name: "X")])
            #expect(f.app.agentRows.map(\.model) == ["gpt-x"])
            let session = try codex(f)
            agents.script.answer([.models([AgentModel(id: "new", name: "New")]),
                                  .failed(.other("The model gpt-x is not supported."))])
            session.send("one")
            await ended(session)
            #expect(notices(session) == ["The model gpt-x is not supported."])
            #expect(users(session) == ["one"])
            #expect(f.app.codexModels == [AgentModel(id: "new", name: "New")])
            #expect(session.agent?.title == "Codex X")
            // The old row is gone, and no other one is ticked in its place.
            #expect(f.app.agentRows.map(\.model) == ["new"])
            let w = try TestWindow(size: Size(width: Pixels(440), height: Pixels(700))) {
                VStack(spacing: 0) { ModelPickerView(app: f.app) }
            }
            w.tick()
            w.tick()
            #expect((try? w.element(identifier: "agent-row-codex-gpt-x")) == nil)
            #expect((try? w.element(identifier: "agent-row-codex-")) == nil)
            #expect(try !w.element(identifier: "agent-row-codex-new").isSelected)

            f.app.choose(ChatAgent(kind: .codex, model: "new", modelName: "New"))
            #expect(f.app.current === session)
            agents.script.answer([.session("th"), .text("yes"), .finished])
            session.rerunLast()
            await ended(session)
            #expect(agents.made.last?.agent.model == "new")
            #expect(answers(session) == ["yes"])
        }
    }

    /// The row is there from the start of the search, and takes the query when it is known: one row, saved with it.
    @Test func aRunningSearchTakesItsQuery() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            session.send("look it up")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("th"), .toolStarted(id: "w1", name: "web_search", input: ["query": .string("")]))
            #expect(await waitUntil { !tools(session).isEmpty })
            #expect(tools(session).map(\.status) == [.running])
            #expect(ToolBlockView.title(tools(session)[0]) == "Searching the web")
            let block = try #require(session.log.blocks.last?.id)
            let ui = ChatUIState()
            #expect(!ToolBlockView.prettyArguments(id: block, call: tools(session)[0].call, ui: ui).contains("swift"))

            agents.script.emit(.toolStarted(id: "w1", name: "web_search", input: ["query": .string("swift")]))
            #expect(await waitUntil { tools(session).first?.call.arguments["query"] == .string("swift") })
            #expect(tools(session).map(\.status) == [.running])
            #expect(session.log.blocks.last?.id == block)
            #expect(ToolBlockView.title(tools(session)[0]) == "Searched the web: swift")
            // Opened while it ran, the row shows the new arguments too.
            #expect(ToolBlockView.prettyArguments(id: block, call: tools(session)[0].call, ui: ui).contains("swift"))

            agents.script.emit(.toolFinished(id: "w1", result: "found", failed: false), .text("done"), .finished)
            await ended(session)
            #expect(tools(session).map(\.status) == [.done])
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            let queries = saved.blocks.compactMap { if case .tool(_, let record) = $0 { record.call.arguments["query"] } else { nil } }
            #expect(queries == [.string("swift")])
        }
    }

    /// Stopped before the query was known.
    @Test func aStoppedSearchReads() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            session.send("look it up")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.toolStarted(id: "w1", name: "web_search", input: ["query": .string("")]))
            #expect(await waitUntil { !tools(session).isEmpty })
            session.stop()
            await ended(session)
            #expect(tools(session).map(\.status) == [.stopped])
            #expect(ToolBlockView.title(tools(session)[0]) == "Searched the web")
        }
    }

    @Test func steerForCodex() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            session.send("one")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.session("th"), .text("start"))
            #expect(await waitUntil { answers(session) == ["start"] })
            guard case .queued(let id) = session.submit("also this", images: []) else { Issue.record("not queued"); return }
            #expect(session.steerQueued(id) == .steering)
            #expect(await waitUntil { session.agentHeldSteers == [id] })
            #expect(agents.script.steered == [AgentMessage(text: "also this")])
            agents.script.emit(.session("th"), .text("that too"), .finished)
            await ended(session)
            #expect(agents.script.sent.count == 1)
            #expect(users(session) == ["one", "also this"])
            #expect(answers(session) == ["start", "that too"])
        }
    }

    /// Every line a chat writes by itself names Codex and its company.
    @Test func aCodexChatNamesCodex() async throws {
        let lines: [(AgentFailure, String)] = [
            (.notInstalled, "Codex isn't installed. See Settings."),
            (.notSignedIn, "Codex isn't signed in. Run `codex login` in Terminal."),
            (.offline, "Couldn't reach OpenAI. Check your connection."),
            (.notStarting, "Codex isn't starting. macOS may be waiting for you to allow it."),
            (.crashed, "Codex stopped unexpectedly. Send again to restart it."),
            (.silent, "Codex sent nothing for 10 minutes, so the reply was stopped."),
            (.forbiddenTool("commandExecution"),
             "Codex tried to use a tool that isn't allowed in chats, so the reply was stopped."),
        ]
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            for (failure, line) in lines {
                agents.script.answer([.failed(failure)])
                session.send("hi")
                await ended(session)
                #expect(notices(session).last == line)
            }
            #expect(session.send("watch", images: [video()]) == "Codex can't watch videos.")
            #expect(session.submit("watch", images: [video()]) == .refused("Codex can't watch videos."))
            #expect(session.compact(hint: nil) == "Not available in chats with Codex.")
        }
    }

    // MARK: - The working row

    /// A piece with nothing to read (Claude sends empty ones, Codex a first one of line breaks) leaves the row up.
    @Test(arguments: [opus, gpt]) func theRowStaysUntilThereIsSomethingToRead(agent: ChatAgent) async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            f.app.choose(agent)
            let session = try #require(f.app.current)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            #expect(session.working?.wait == .reading)
            // Events arrive in order, so once the session is taken the pieces before it are too.
            agents.script.emit(.thinking(""), .text(""), .session("s1"))
            #expect(await waitUntil { session.agent?.session == "s1" })
            #expect(session.working?.wait == .reading)
            agents.script.emit(.thinking("\n"), .text("\n\n"), .session("s2"))
            #expect(await waitUntil { session.agent?.session == "s2" })
            #expect(session.working?.wait == .reading)

            agents.script.emit(.text("Hello"))
            #expect(await waitUntil { session.working == nil })
            agents.script.emit(.finished)
            await ended(session)
            // What was sent is kept as it was.
            #expect(answers(session) == ["\n\nHello"])
        }
    }

    @Test func theRowStaysAfterAToolUntilThereIsSomethingToRead() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 1 })
            agents.script.emit(.toolStarted(id: "w1", name: "web_search", input: ["query": .string("q")]),
                               .toolFinished(id: "w1", result: "", failed: false), .text("\n"), .session("s"))
            #expect(await waitUntil { session.agent?.session == "s" })
            #expect(session.working?.wait == .working)
            agents.script.emit(.thinking("hm"))
            #expect(await waitUntil { session.working == nil })
            agents.script.emit(.finished)
            await ended(session)
        }
    }

    /// The program no longer had the chat: while it is sent again, the row is back.
    @Test func theRowComesBackForTheSecondTry() async throws {
        try await withFixture { f in
            let agents = await Agents(f)
            let session = try codex(f)
            agents.script.answer([.failed(.sessionGone)])
            session.send("hi")
            #expect(await waitUntil { agents.script.sent.count == 2 })
            #expect(session.isGenerating)
            #expect(session.working?.wait == .reading)
            agents.script.emit(.text("there"), .finished)
            await ended(session)
            #expect(session.working == nil)
        }
    }

    @Test func eventsComeInBatches() async throws {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        for i in 0..<500 { continuation.yield(.text("\(i)")) }
        continuation.finish()
        var batches = AgentBatches(stream).makeAsyncIterator()
        #expect(await waitUntil { batches.pending == 500 })
        let first = await batches.next()
        #expect(first?.count == 500)
        #expect(first?.first == .text("0"))
        #expect(await batches.next() == nil)
    }
}
