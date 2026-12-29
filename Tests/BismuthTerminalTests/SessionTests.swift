import BismuthCore
import Foundation
import Testing
@testable import BismuthTerminal

/// A bool two threads share.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: - Fakes

final class FakeConnection: RemoteConnection, @unchecked Sendable {
    enum Out {
        case reply(RemoteReply)
        case event(RemoteEvent)
        case drop
    }

    let messages: AsyncThrowingStream<ServerMessage, Error>
    private let continuation: AsyncThrowingStream<ServerMessage, Error>.Continuation
    private let lock = NSLock()
    private var requests: [RemoteRequest] = []
    private var dropped = false
    private let script: @Sendable (RemoteRequest) -> [Out]

    init(script: @escaping @Sendable (RemoteRequest) -> [Out]) {
        let (stream, continuation) = AsyncThrowingStream<ServerMessage, Error>.makeStream()
        messages = stream
        self.continuation = continuation
        self.script = script
    }

    var sent: [RemoteRequest] { lock.withLock { requests } }

    func send(_ message: ClientMessage) throws {
        // As the socket: nothing can be sent once the connection is gone, whatever is still to be read.
        if lock.withLock({ dropped }) { throw CocoaError(.fileWriteUnknown) }
        lock.withLock { requests.append(message.request) }
        for out in script(message.request) {
            switch out {
            case .reply(let reply): continuation.yield(.reply(id: message.id, reply))
            case .event(let event): continuation.yield(.event(event))
            case .drop: drop()
            }
        }
    }

    func emit(_ event: RemoteEvent) { continuation.yield(.event(event)) }
    func drop() {
        lock.withLock { dropped = true }
        continuation.finish()
    }
    func close() { continuation.finish() }
}

final class FakeInput: LineInput, @unchecked Sendable {
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lines = stream
        self.continuation = continuation
    }

    func type(_ line: String) { continuation.yield(line) }
    func end() { continuation.finish() }
    func pause() {}
    func resume() {}
}

final class FakeOutput: TextOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var out = ""
    private var err = ""
    var text: String { lock.withLock { out } }
    var errors: String { lock.withLock { err } }
    func write(_ text: String) { lock.withLock { out += text } }
    func writeError(_ text: String) { lock.withLock { err += text } }
}

let chatA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
let chatB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

func snapshot(_ blocks: [RemoteBlock] = [], card: TaskCard = TaskCard(), flags: RemoteFlags = RemoteFlags(),
              chat: UUID = chatA, title: String = "Chat one", hasMoreBefore: Bool = false) -> RemoteSnapshot {
    RemoteSnapshot(chatID: chat, title: title, modelName: "Model", card: card, blocks: blocks, hasMoreBefore: hasMoreBefore,
                   flags: flags, permissionLevel: nil, loadLine: nil)
}

func user(_ id: String, _ text: String) -> RemoteBlock { RemoteBlock(block: .user(id: id, text: text, images: [])) }

func shellBlock(_ id: String, status: ToolStatus, result: String? = nil, reply: Int? = nil) -> RemoteBlock {
    let call = ToolCall(id: "c-\(id)", name: "run_shell", arguments: ["command": .string("ls -la")])
    return RemoteBlock(block: .tool(id: id, record: ToolBlockRecord(call: call, status: status, result: result, reply: reply)))
}

/// A server that answers hello, attach and chats, and `.ok` to the rest; `extra` answers first.
func server(_ snapshot: RemoteSnapshot, chats: [RemoteChat] = [],
            extra: @escaping @Sendable (RemoteRequest) -> [FakeConnection.Out]? = { _ in nil }) -> FakeConnection {
    FakeConnection { request in
        if let answer = extra(request) { return answer }
        switch request {
        case .hello: return [.reply(.hello(version: RemoteProtocol.version, appVersion: "test", commands: [
            RemoteCommandInfo(name: "compact", help: "Compact the chat now", takesArgument: true),
            RemoteCommandInfo(name: "new", help: "Start a new chat", takesArgument: false),
        ]))]
        case .attach: return [.reply(.snapshot(snapshot))]
        case .chats: return [.reply(.chats(chats))]
        default: return [.reply(.ok)]
        }
    }
}

@MainActor
struct Harness {
    let connection: FakeConnection
    let input = FakeInput()
    let output = FakeOutput()
    let session: TerminalSession
    let task: Task<Int32, Never>

    init(_ connection: FakeConnection, command: Command = .attachCurrent, width: Int = 60, finishRunAtEnd: Bool = false,
         interactive: Bool = true, assumeYes: Bool = false, color: Bool = false, reconnect: TerminalSession.Reconnect? = nil) {
        self.connection = connection
        let input = self.input
        let output = self.output
        let session = TerminalSession(connection: connection, input: input, output: output, width: { width },
                                      style: Style(color: color), command: command,
                                      interactive: interactive, assumeYes: assumeYes, finishRunAtEnd: finishRunAtEnd, reconnect: reconnect)
        self.session = session
        task = Task { await session.run() }
    }

    func waitFor(_ what: String = "condition", _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what); output was:\n\(output.text)")
    }

    func waitForOutput(_ text: String) async { await waitFor("\"\(text)\"") { output.text.contains(text) } }
    func waitForSent(_ what: String, _ matches: @escaping (RemoteRequest) -> Bool) async {
        await waitFor(what) { connection.sent.contains(where: matches) }
    }

    func finish() async -> Int32 {
        input.end()
        return await task.value
    }
}

// MARK: - Tests

@MainActor
@Suite struct SessionTests {
    @Test func argumentsParse() {
        func parse(_ args: String...) -> Command? { try? Arguments.parse(args).get() }
        #expect(parse() == .attachCurrent)
        #expect(parse("chats") == .chats(json: false))
        #expect(parse("chats", "--json") == .chats(json: true))
        #expect(parse("models", "--json") == .models(json: true))
        #expect(parse("models") == .models(json: false))
        #expect(parse("open", "3") == .open("3"))
        #expect(parse("open", "my", "chat") == .open("my chat"))
        #expect(parse("new") == .new(nil))
        #expect(parse("new", "hello", "there") == .new("hello there"))
        #expect(parse("quit") == .quit)
        for bad in [["open"], ["chats", "--yaml"], ["quit", "now"], ["frobnicate"], ["--json"]] {
            #expect(Arguments.parse(bad) == .failure(UsageError(Arguments.usage)), "\(bad)")
        }
    }

    @Test func attachPrintsCardThenBlocks() async {
        let card = TaskCard(goal: CardLine(text: "Ship the release", by: .model))
        let h = Harness(server(snapshot([user("u1", "first question"),
                                         RemoteBlock(block: .assistant(id: "a1", text: "the answer", modelName: "m"))], card: card)))
        await h.waitForOutput("the answer")
        let text = h.output.text
        let positions = ["Chat one", "Ship the release", "first question", "the answer"].map { text.range(of: $0)?.lowerBound }
        #expect(positions.allSatisfy { $0 != nil })
        #expect(positions == positions.compactMap { $0 }.sorted().map { Optional($0) })
        #expect(h.connection.sent.first == .hello(version: RemoteProtocol.version))
        #expect(h.connection.sent.contains(.attach(lastBlocks: 20)))
        #expect(await h.finish() == 0)
        #expect(h.connection.sent.last == .detach)
    }

    @Test func refusedSendAtEndOfInputShowsTheLineAndExitsOne() async {
        let refuse = server(snapshot()) { request in
            if case .send = request { return [.reply(.refused("A reply is still running — /stop first."))] }
            return nil
        }
        let h = Harness(refuse, command: .new("hello"))
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        #expect(await h.finish() == 1)
        #expect(h.output.text.contains("A reply is still running"))
    }

    @Test func eventsAfterAnAcceptedSendArePrintedBeforeLeaving() async {
        let conn = server(snapshot(), extra: { request in
            if case .send = request {
                return [.reply(.ok), .event(.blockAppended(RemoteBlock(block: .notice(id: "n1", kind: .info, text: "Choose a model first."))))]
            }
            return nil
        })
        let h = Harness(conn, command: .new("hello"), finishRunAtEnd: true)
        #expect(await h.finish() == 0)
        #expect(h.output.text.contains("Choose a model first."))
    }

    @Test func oneShotSendWaitsForTheRunAndExitsOneOnAnErrorNotice() async throws {
        let running = Flag(false)  // idle when the shell command starts; the send starts the run
        let conn = server(snapshot(), extra: { request in
            switch request {
            case .send:
                running.value = true
                return [.reply(.ok)]
            case .chats:
                let state: RemoteChatState = running.value ? .generating : .idle
                return [.reply(.chats([RemoteChat(id: chatA, title: "t", updatedAt: Date(), state: state, isCurrent: true)]))]
            default: return nil
            }
        })
        let h = Harness(conn, command: .new("hello"), finishRunAtEnd: true)
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        h.input.end()
        try await Task.sleep(for: .milliseconds(400))
        // Still waiting: the run has not ended.
        #expect(!h.output.text.contains("Choose a model first."))
        conn.emit(.blockAppended(RemoteBlock(block: .notice(id: "n1", kind: .error, text: "Choose a model first."))))
        running.value = false
        conn.emit(.flagsChanged(RemoteFlags()))
        #expect(await h.task.value == 1)
        #expect(h.output.text.contains("Choose a model first."))
    }

    @Test func oneShotRunExitsWhenPaused() async throws {
        let running = Flag(false)
        let paused = RemoteFlags(generating: true, pausedNoticeID: "n1")
        let conn = server(snapshot(), extra: { request in
            switch request {
            case .send:
                running.value = true
                return [.reply(.ok)]
            case .chats:
                let state: RemoteChatState = running.value ? .generating : .idle
                return [.reply(.chats([RemoteChat(id: chatA, title: "t", updatedAt: Date(), state: state, isCurrent: true)]))]
            default: return nil
            }
        })
        let h = Harness(conn, command: .new("hello"), finishRunAtEnd: true)
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        h.input.end()
        conn.emit(.blockAppended(RemoteBlock(block: .notice(id: "n1", kind: .info, text: "The model is repeating itself."))))
        conn.emit(.flagsChanged(paused))
        #expect(await h.task.value == 1)
        #expect(h.output.text.contains("The model is repeating itself."))
        #expect(!conn.sent.contains(.continueReply))
    }

    @Test func noChatsSaysSo() async {
        let h = Harness(server(snapshot()), command: .chats(json: false))
        #expect(await h.task.value == 0)
        #expect(h.output.text.contains("No chats yet."))
    }

    @Test func noPromptBetweenASentLineAndItsReply() async {
        let conn = server(snapshot())
        let h = Harness(conn)
        await h.waitForOutput("> ")
        h.input.type("hello")
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        try? await Task.sleep(for: .milliseconds(150))
        // The one prompt that was shown; the sent line adds no second one while the reply is pending.
        #expect(h.output.text.components(separatedBy: "> ").count == 2)
        _ = await h.finish()
    }

    @Test func longResultIsClippedByDisplayRows() {
        let renderer = BlockRenderer(width: 40, style: Style(color: false), showThinking: false)
        let result = String(repeating: "x", count: 38 * 30)   // one line, 30 rows at this width
        let lines = renderer.render(shellBlock("t1", status: .done, result: result), stepNumber: 3)
        #expect(lines.count == 1 + 20 + 1)
        #expect(lines.last?.contains("/show 3 for the rest") == true)
    }

    @Test func pendingApprovalShownOnAttach() async {
        let h = Harness(server(snapshot([user("u1", "run it"), shellBlock("t1", status: .awaitingApproval)],
                                        flags: RemoteFlags(generating: true))), width: 100)
        await h.waitForOutput("[d]eny")
        #expect(h.output.text.contains("▸ run_shell  ls -la   needs approval  [a]pprove once  [A]lways  [d]eny"))
        _ = await h.finish()
    }

    @Test(arguments: [("a", false, false), ("A", true, false), ("d", false, true)])
    func bareLetterAnswersApproval(letter: String, always: Bool, deny: Bool) async {
        let h = Harness(server(snapshot([shellBlock("t1", status: .awaitingApproval)], flags: RemoteFlags(generating: true))))
        await h.waitForOutput("[d]eny")
        h.input.type(letter)
        let expected: RemoteRequest = deny ? .deny(blockID: "t1") : .approve(blockID: "t1", always: always)
        await h.waitForSent("\(expected)") { $0 == expected }
        // Answered: another bare letter is now an ordinary message.
        h.input.type("a")
        await h.waitForSent("send a") { $0 == .send(text: "a", imagePaths: []) }
        _ = await h.finish()
    }

    @Test func headerShowsSandboxOff() async {
        var off = snapshot()
        off.sandboxOff = true
        let h = Harness(server(off))
        await h.waitForOutput("Chat one \u{00B7} Model \u{00B7} sandbox off")
        _ = await h.finish()
    }

    @Test func headerOmitsSandboxOffByDefault() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("Chat one")
        #expect(!h.output.text.contains("sandbox off"))
        _ = await h.finish()
    }

    @Test func bareLetterIsAMessageWhenNothingWaits() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("d")
        await h.waitForSent("send d") { $0 == .send(text: "d", imagePaths: []) }
        _ = await h.finish()
    }

    @Test func switchAsksWhenRunning() async {
        let other = RemoteChat(id: chatB, title: "Second chat", updatedAt: Date(), state: .idle, isCurrent: false)
        let current = RemoteChat(id: chatA, title: "Chat one", updatedAt: Date(), state: .generating, isCurrent: true)
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true)), chats: [current, other]))
        await h.waitForOutput("Chat one")
        h.input.type("/open 2")
        await h.waitForOutput("Chat 1 is still running; switching stops it. Switch? [y/N]")
        h.input.type("n")
        h.input.type("hello")  // proves the loop carried on
        await h.waitForSent("send hello") { $0 == .send(text: "hello", imagePaths: []) }
        #expect(!h.connection.sent.contains(.open(chatID: chatB)))
        h.input.type("/open Second")
        await h.waitForOutput("Switch? [y/N]")
        h.input.type("y")
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        await h.waitFor("second attach") { h.connection.sent.filter { $0 == .attach(lastBlocks: 20) }.count == 2 }
        _ = await h.finish()
    }

    @Test func openWhileIdleDoesNotAsk() async {
        let other = RemoteChat(id: chatB, title: "Second chat", updatedAt: Date(), state: .idle, isCurrent: false)
        let h = Harness(server(snapshot(), chats: [other]))
        await h.waitForOutput("> ")
        h.input.type("/open 1")
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        #expect(!h.output.text.contains("Switch?"))
        _ = await h.finish()
    }

    @Test func sigintStopsThenDetaches() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.session.interrupt()
        await h.waitForSent("stop") { $0 == .stop }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!h.connection.sent.contains(.detach))
        h.connection.emit(.flagsChanged(RemoteFlags()))
        await h.waitForOutput("> ")
        h.session.interrupt()
        #expect(await h.task.value == 0)
        #expect(h.connection.sent.last == .detach)
        #expect(h.connection.sent.filter { $0 == .stop }.count == 1)
    }

    @Test func continueSendsTheRequestWhenPaused() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true, pausedNoticeID: "n1"))))
        await h.waitForOutput("> ")
        h.input.type("/continue")
        await h.waitForSent("continue") { $0 == .continueReply }
        h.input.end()
        _ = await h.task.value
        #expect(!h.connection.sent.contains { if case .send = $0 { true } else { false } })
    }

    @Test func continueWhenNotPausedSendsNothing() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/continue")
        await h.waitForOutput("Nothing to continue.")
        #expect(await h.finish() == 0)
        #expect(!h.connection.sent.contains(.continueReply))
        #expect(!h.connection.sent.contains { if case .send = $0 { true } else { false } })
    }

    @Test func promptShowsWhilePaused() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true, pausedNoticeID: "n1"))))
        await h.waitForOutput("> ")
        h.input.type("keep going")
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        _ = await h.finish()
    }

    private static let waits = "Waiting for you: /continue to go on, /stop to end, or type a message."

    @Test func aPauseSaysThatItWaits() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        #expect(!h.output.text.contains(Self.waits))
        h.connection.emit(.flagsChanged(RemoteFlags(generating: true, pausedNoticeID: "n1")))
        await h.waitForOutput(Self.waits)
        h.connection.emit(.flagsChanged(RemoteFlags(generating: true, contextPercent: 3, pausedNoticeID: "n1")))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(h.output.text.components(separatedBy: Self.waits).count == 2, "said once")
        _ = await h.finish()
    }

    @Test func anAttachToAPausedChatSaysThatItWaits() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true, pausedNoticeID: "n1"))))
        await h.waitForOutput(Self.waits)
        _ = await h.finish()
    }

    @Test func interruptStillStopsWhilePaused() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true, pausedNoticeID: "n1"))))
        await h.waitForOutput("> ")
        h.session.interrupt()
        await h.waitFor("first stop") { h.connection.sent.filter { $0 == .stop }.count == 1 }
        h.input.type("/stop")
        await h.waitFor("typed stop") { h.connection.sent.filter { $0 == .stop }.count == 2 }
        _ = await h.finish()
    }

    @Test func promptShowsWhenAPauseStartsMidRun() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!h.output.text.contains("> "))
        h.connection.emit(.flagsChanged(RemoteFlags(generating: true, pausedNoticeID: "n1")))
        await h.waitForOutput("> ")
        _ = await h.finish()
    }

    @Test func oneShotAlreadyPausedAtStartExitsOneAndPrintsTheNotice() async {
        let notice = RemoteBlock(block: .notice(id: "n1", kind: .info, text: "The model is repeating itself."))
        let h = Harness(server(snapshot([notice], flags: RemoteFlags(generating: true, pausedNoticeID: "n1"))), finishRunAtEnd: true)
        await h.waitForOutput("The model is repeating itself.")
        #expect(await h.finish() == 1)
        #expect(!h.connection.sent.contains(.continueReply))
        #expect(!h.output.text.contains(Self.waits))
    }

    /// A script reads a one-shot run's output, and the program is gone before anything could be typed.
    @Test func aOneShotRunThatPausesSaysNothingOfWaiting() async throws {
        let running = Flag(false)
        let conn = server(snapshot(), extra: { request in
            switch request {
            case .send:
                running.value = true
                return [.reply(.ok)]
            case .chats:
                let state: RemoteChatState = running.value ? .generating : .idle
                return [.reply(.chats([RemoteChat(id: chatA, title: "t", updatedAt: Date(), state: state, isCurrent: true)]))]
            default: return nil
            }
        })
        let h = Harness(conn, command: .new("hello"), finishRunAtEnd: true)
        await h.waitForSent("send") { if case .send = $0 { true } else { false } }
        h.input.end()
        conn.emit(.blockAppended(RemoteBlock(block: .notice(id: "n1", kind: .info, text: "The model is repeating itself."))))
        conn.emit(.flagsChanged(RemoteFlags(generating: true, pausedNoticeID: "n1")))
        #expect(await h.task.value == 1)
        #expect(!h.output.text.contains(Self.waits))
    }

    @Test func sigintWhenIdleExitsZero() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.session.interrupt()
        #expect(await h.task.value == 0)
        #expect(h.connection.sent.last == .detach)
    }

    @Test func unknownSlashGoesAsMessage() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/frobnicate now")
        h.input.type("/approvex")
        await h.waitForSent("approvex") { $0 == .send(text: "/approvex", imagePaths: []) }
        #expect(h.connection.sent.contains(.send(text: "/frobnicate now", imagePaths: [])))
        _ = await h.finish()
    }

    @Test func attachedImagesGoWithTheNextSend() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/attach /tmp/a b.png")
        h.input.type("look")
        await h.waitForSent("send") { $0 == .send(text: "look", imagePaths: ["/tmp/a b.png"]) }
        h.input.type("again")
        await h.waitForSent("send again") { $0 == .send(text: "again", imagePaths: []) }
        _ = await h.finish()
    }

    @Test func editReplacesTheLastMessageInline() async {
        let h = Harness(server(snapshot([user("u1", "helo wrld")])))
        await h.waitForOutput("helo wrld")
        h.input.type("/edit")
        await h.waitForOutput("Use /edit <new text>. Your last message was:")
        #expect(!h.connection.sent.contains { if case .edit = $0 { true } else { false } })
        h.input.type("/edit hello world")
        await h.waitForSent("edit") { $0 == .edit(blockID: "u1", text: "hello world") }
        _ = await h.finish()
    }

    @Test func helpListsTheServersCommandsAndTheTerminalOnes() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("/help")
        await h.waitForOutput("/edit <text>")
        #expect(h.output.text.contains("/compact [text]   Compact the chat now"))
        #expect(!h.connection.sent.contains(.send(text: "/help", imagePaths: [])))
        _ = await h.finish()
    }

    @Test func badArgumentsPrintUsageAndSendNothing() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        for line in ["/show", "/show x", "/attach", "/thinking maybe", "/open"] { h.input.type(line) }
        await h.waitFor("usage lines") { h.output.text.contains("Use /open") && h.output.text.contains("Use /thinking") }
        #expect(h.output.text.contains("Use /show <step number>."))
        #expect(!h.connection.sent.contains { if case .send = $0 { true } else { false } })
        _ = await h.finish()
    }

    @Test func droppedConnectionExitsOne() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.connection.drop()
        #expect(await h.task.value == 1)
        #expect(h.output.errors.contains("Bismuth closed the connection."))
    }

    @Test func fellBehindReconnectsAndPrintsAFreshSnapshot() async {
        let second = server(snapshot([user("u9", "fresh view")]))
        let h = Harness(server(snapshot([user("u1", "old view")])), reconnect: { second })
        await h.waitForOutput("old view")
        h.connection.emit(.fellBehind)
        h.connection.drop()
        await h.waitForOutput("fresh view")
        #expect(h.output.text.contains("fell behind, reattaching"))
        #expect(second.sent.prefix(2) == [.hello(version: RemoteProtocol.version), .attach(lastBlocks: 20)])
        #expect(!h.output.errors.contains("closed the connection"))
        #expect(await h.finish() == 0)
    }

    @Test func fellBehindWithoutReconnectReattachesInPlace() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.connection.emit(.fellBehind)
        await h.waitFor("second attach") { h.connection.sent.filter { $0 == .attach(lastBlocks: 20) }.count == 2 }
        _ = await h.finish()
    }

    @Test func chatSwitchedReattachesButOwnChatIsIgnored() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.connection.emit(.chatSwitched(chatID: chatA, title: "Chat one"))
        h.input.type("ping")
        await h.waitForSent("ping") { $0 == .send(text: "ping", imagePaths: []) }
        #expect(h.connection.sent.filter { $0 == .attach(lastBlocks: 20) }.count == 1)
        h.connection.emit(.chatSwitched(chatID: chatB, title: "Elsewhere"))
        await h.waitForOutput("Switched to \"Elsewhere\".")
        await h.waitFor("second attach") { h.connection.sent.filter { $0 == .attach(lastBlocks: 20) }.count == 2 }
        _ = await h.finish()
    }

    @Test func assistantTextStreamsOnceAndWrapsAtTheWidth() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))), width: 20)
        await h.waitForOutput("Chat one")
        let id = "a1"
        h.connection.emit(.blockAppended(RemoteBlock(block: .assistant(id: id, text: "", modelName: "m"))))
        for piece in ["The quick brown ", "fox jumps over ", "the lazy dog"] {
            h.connection.emit(.textAppended(blockID: id, text: piece))
        }
        h.connection.emit(.blockChanged(RemoteBlock(block: .assistant(id: id, text: "The quick brown fox jumps over the lazy dog", modelName: "m"))))
        h.connection.emit(.flagsChanged(RemoteFlags()))
        await h.waitForOutput("> ")
        let lines = h.output.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let body = lines.drop { !$0.hasPrefix("The") }
        #expect(body.allSatisfy { displayWidth($0) <= 20 })
        let joined = body.joined().replacingOccurrences(of: "> ", with: "")
        #expect(joined.components(separatedBy: "lazy dog").count == 2, "printed once: \(joined)")
        _ = await h.finish()
    }

    @Test func aCallThatWaitsForAnEarlierOneSaysWaiting() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.connection.emit(.blockAppended(shellBlock("t1", status: .awaitingApproval, reply: 1)))
        h.connection.emit(.blockAppended(shellBlock("t2", status: .running, reply: 1)))
        await h.waitForOutput("waiting")
        #expect(!h.output.text.contains("running"))
        _ = await h.finish()
    }

    @Test func toolHeaderPrintsOnceThenTheResult() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.connection.emit(.blockAppended(shellBlock("t1", status: .running)))
        h.connection.emit(.blockChanged(shellBlock("t1", status: .done, result: "file-one\nfile-two")))
        h.connection.emit(.flagsChanged(RemoteFlags()))
        await h.waitForOutput("file-two")
        #expect(h.output.text.components(separatedBy: "▸ run_shell").count == 2)
        // The header said "running"; the completion says how it ended, so "running" is not left standing.
        #expect(h.output.text.contains("  done\n"))
        _ = await h.finish()
    }

    /// An agent's search is shown before what it looks for is known; the query is printed when it arrives, also when that is
    /// with the result.
    @Test(arguments: [false, true]) func aSearchPrintsItsQueryWhenKnown(withTheResult: Bool) async {
        func search(_ query: String, _ status: ToolStatus, _ result: String? = nil) -> RemoteBlock {
            let call = ToolCall(id: "w1", name: "web_search", arguments: ["query": .string(query)])
            return RemoteBlock(block: .tool(id: "s1", record: ToolBlockRecord(call: call, status: status, result: result)))
        }
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.connection.emit(.blockAppended(search("", .running)))
        await h.waitForOutput("▸ web_search  running")
        if !withTheResult { h.connection.emit(.blockChanged(search("swift", .running))) }
        h.connection.emit(.blockChanged(search("swift", .done, "Swift.org")))
        h.connection.emit(.flagsChanged(RemoteFlags()))
        await h.waitForOutput("Swift.org")
        #expect(!h.output.text.contains("query= "))
        #expect(h.output.text.components(separatedBy: "query=swift").count == 2)
        #expect(h.output.text.contains(withTheResult ? "query=swift  done" : "  done\n"))
        _ = await h.finish()
    }

    @Test func approvalNeededEventPromptsOnce() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.connection.emit(.blockAppended(shellBlock("t1", status: .awaitingApproval)))
        h.connection.emit(.approvalNeeded(blockID: "t1", tool: "run_shell", arguments: "ls -la"))
        await h.waitForOutput("[d]eny")
        h.input.type("/always")
        await h.waitForSent("always") { $0 == .approve(blockID: "t1", always: true) }
        #expect(h.output.text.components(separatedBy: "needs approval").count == 2)
        _ = await h.finish()
    }

    @Test func typedLineIsNotPrintedAgainWhenTheServerEchoesIt() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("hello there")
        await h.waitForSent("send") { $0 == .send(text: "hello there", imagePaths: []) }
        h.connection.emit(.blockAppended(user("u2", "hello there")))
        h.connection.emit(.blockAppended(user("u3", "from another client")))
        await h.waitForOutput("from another client")
        #expect(!h.output.text.contains("> hello there"))
        _ = await h.finish()
    }

    @Test func serverRepliesPrint() async {
        let h = Harness(server(snapshot()) { request in
            if case .send(let text, _) = request, text.hasPrefix("/model") { return [.reply(.refused("No such model."))] }
            return nil
        })
        await h.waitForOutput("> ")
        h.input.type("/model nope")
        await h.waitForOutput("No such model.")
        _ = await h.finish()
    }

    @Test func chatsCommandPrintsTheListAndJSON() async {
        let chat = RemoteChat(id: chatA, title: "Chat one", updatedAt: Date(timeIntervalSince1970: 0), state: .idle, isCurrent: true)
        let list = Harness(server(snapshot(), chats: [chat]), command: .chats(json: false))
        #expect(await list.task.value == 0)
        #expect(list.output.text.contains("Chat one"))
        let json = Harness(server(snapshot(), chats: [chat]), command: .chats(json: true))
        #expect(await json.task.value == 0)
        let data = Data(json.output.text.utf8)
        let decoded = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        #expect(decoded?.count == 1)
        #expect(decoded?.first?["title"] as? String == "Chat one")
        #expect(!json.connection.sent.contains(.attach(lastBlocks: 20)))
    }

    @Test func newWithMessageAttachesThenSends() async {
        let h = Harness(server(snapshot()), command: .new("start here"))
        await h.waitForSent("send") { $0 == .send(text: "start here", imagePaths: []) }
        let sent = h.connection.sent
        #expect(sent.firstIndex(of: .newChat)! < sent.firstIndex(of: .attach(lastBlocks: 20))!)
        _ = await h.finish()
    }

    @Test func openByNumberOrPrefix() async {
        let chats = [RemoteChat(id: chatA, title: "Alpha plan", updatedAt: Date(), state: .idle, isCurrent: true),
                     RemoteChat(id: chatB, title: "Beta plan", updatedAt: Date(), state: .idle, isCurrent: false)]
        func pick(_ target: String) -> UUID? { try? TerminalSession.resolve(target, in: chats).get().id }
        #expect(pick("2") == chatB)
        #expect(pick("alpha") == chatA)
        #expect(pick("b") == chatB)
        #expect(pick("3") == nil)
        #expect(pick("zzz") == nil)
        #expect(pick("") == nil)
        let h = Harness(server(snapshot(), chats: chats), command: .open("beta"))
        await h.waitForSent("open") { $0 == .open(chatID: chatB) }
        _ = await h.finish()
    }

    @Test func versionMismatchPrintsTheFixedLine() async {
        let h = Harness(FakeConnection { _ in [.reply(.refused(TerminalSession.versionMismatch))] })
        #expect(await h.task.value == 1)
        #expect(h.output.errors == TerminalSession.versionMismatch + "\n")
    }

    @Test func quitDoesNotAttach() async {
        let h = Harness(server(snapshot()), command: .quit)
        #expect(await h.task.value == 0)
        #expect(h.connection.sent.contains(.quit))
        #expect(!h.connection.sent.contains(.attach(lastBlocks: 20)))
    }

    // MARK: Fix round 1

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    @Test func switchingDoesNotReplayTheOldChatsEvents() async {
        let attaches = Counter()
        let other = RemoteChat(id: chatB, title: "Second chat", updatedAt: Date(), state: .idle, isCurrent: false)
        let connection = server(snapshot(), chats: [other]) { request in
            switch request {
            case .attach:
                return attaches.next() == 1
                    ? [.reply(.snapshot(snapshot(flags: RemoteFlags(generating: true))))]
                    : [.reply(.snapshot(snapshot(chat: chatB, title: "Second chat")))]
            case .open:
                return [.event(.blockAppended(RemoteBlock(block: .notice(id: "n9", kind: .info, text: "OLD-CHAT-LINE")))),
                        .event(.blockChanged(shellBlock("t9", status: .stopped, result: "OLD-RESULT"))),
                        .event(.flagsChanged(RemoteFlags())), .reply(.ok)]
            default: return nil
            }
        }
        let h = Harness(connection)
        await h.waitForOutput("Chat one")
        h.input.type("/open 1")
        await h.waitForOutput("Switch? [y/N]")
        h.input.type("y")
        await h.waitForOutput("Second chat · Model")
        h.input.type("ping")
        await h.waitForSent("ping") { $0 == .send(text: "ping", imagePaths: []) }
        #expect(!h.output.text.contains("OLD-CHAT-LINE"))
        #expect(!h.output.text.contains("OLD-RESULT"))
        _ = await h.finish()
    }

    @Test func aRefusedSendDropsThePendingImages() async {
        let h = Harness(server(snapshot()) { request in
            if case .send(_, let paths) = request, !paths.isEmpty { return [.reply(.refused("Couldn't attach /x.png: not an image file"))] }
            return nil
        })
        await h.waitForOutput("> ")
        h.input.type("/attach /x.png")
        h.input.type("look")
        await h.waitForOutput("Couldn't attach /x.png")
        h.input.type("again")
        await h.waitForSent("clean send") { $0 == .send(text: "again", imagePaths: []) }
        _ = await h.finish()
    }

    @Test func aToolRunningAtAttachPrintsItsHeaderOnce() async {
        let h = Harness(server(snapshot([shellBlock("t1", status: .running)], flags: RemoteFlags(generating: true))))
        await h.waitForOutput("▸ run_shell")
        h.connection.emit(.blockChanged(shellBlock("t1", status: .done, result: "all-done")))
        await h.waitForOutput("all-done")
        #expect(h.output.text.components(separatedBy: "▸ run_shell").count == 2)
        _ = await h.finish()
    }

    @Test func echoSuppressionMatchesWhatTheServerStores() async {
        let h = Harness(server(snapshot()))
        await h.waitForOutput("> ")
        h.input.type("padded text  ")
        h.input.type("//literal slash")
        await h.waitForSent("both sent") { $0 == .send(text: "//literal slash", imagePaths: []) }
        h.connection.emit(.blockAppended(user("u2", "padded text")))
        h.connection.emit(.blockAppended(user("u3", "/literal slash")))
        h.connection.emit(.blockAppended(user("u4", "marker")))
        await h.waitForOutput("> marker")
        #expect(!h.output.text.contains("> padded text"))
        #expect(!h.output.text.contains("> /literal slash"))
        _ = await h.finish()
    }

    @Test func secondInterruptWhileNoReplyComesLeaves() async {
        let h = Harness(server(snapshot()) { request in
            if case .send = request { return [] }  // the app never answers
            return nil
        })
        await h.waitForOutput("> ")
        h.input.type("hello")
        await h.waitForSent("send") { $0 == .send(text: "hello", imagePaths: []) }
        h.session.interrupt()
        h.session.interrupt()
        #expect(await h.task.value == 0)
    }

    @Test func quitPrintsTheServersLineOrTheDefault() async {
        let said = Harness(server(snapshot()) { $0 == .quit ? [.reply(.line("Bye from Bismuth."))] : nil }, command: .quit)
        #expect(await said.task.value == 0)
        #expect(said.output.text == "Bye from Bismuth.\n")
        let plain = Harness(server(snapshot()), command: .quit)
        #expect(await plain.task.value == 0)
        #expect(plain.output.text == "Bismuth is quitting.\n")
    }

    @Test func showNPrintsTheWholeResult() async {
        let long = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let clipped = RemoteBlock(block: shellBlock("t1", status: .done, result: "line 1\nline 2").block, resultClipped: true)
        let h = Harness(server(snapshot([clipped])) { request in
            if case .fullBlock = request { return [.reply(.blocks([shellBlock("t1", status: .done, result: long)], hasMoreBefore: false))] }
            return nil
        })
        await h.waitForOutput("/show 1 for the rest")
        h.input.type("/show 1")
        await h.waitForOutput("line 30")
        #expect(h.connection.sent.contains(.fullBlock(blockID: "t1")))
        h.input.type("/show 7")
        await h.waitForOutput("There is no step 7.")
        _ = await h.finish()
    }

    @Test func moreFetchesEarlierBlocks() async {
        let h = Harness(server(snapshot([user("u2", "recent")], hasMoreBefore: true)) { request in
            if case .olderBlocks = request { return [.reply(.blocks([user("u1", "older question")], hasMoreBefore: false))] }
            return nil
        })
        await h.waitForOutput("/more for earlier")
        h.input.type("/more")
        await h.waitForOutput("older question")
        #expect(h.connection.sent.contains(.olderBlocks(before: "u2", count: 20)))
        h.input.type("/more")
        await h.waitForOutput("There is nothing earlier.")
        _ = await h.finish()
    }

    @Test func hiddenThinkingShowsAWordCountWhenItSettles() async {
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true))))
        await h.waitForOutput("Chat one")
        h.connection.emit(.blockAppended(RemoteBlock(block: .thinking(id: "th", text: ""))))
        h.connection.emit(.textAppended(blockID: "th", text: "one two "))
        h.connection.emit(.textAppended(blockID: "th", text: "three"))
        h.connection.emit(.blockAppended(RemoteBlock(block: .assistant(id: "a1", text: "", modelName: "m"))))
        await h.waitForOutput("Thinking… 3 words")
        #expect(!h.output.text.contains("one two"))
        _ = await h.finish()
    }

    @Test func newAsksBeforeStoppingARunningChat() async {
        let current = RemoteChat(id: chatA, title: "Chat one", updatedAt: Date(), state: .generating, isCurrent: true)
        let h = Harness(server(snapshot(flags: RemoteFlags(generating: true)), chats: [current]))
        await h.waitForOutput("Chat one")
        h.input.type("/new")
        await h.waitForOutput("Chat 1 is still running; switching stops it. Switch? [y/N]")
        h.input.type("n")
        h.input.type("hi")
        await h.waitForSent("hi") { $0 == .send(text: "hi", imagePaths: []) }
        #expect(!h.connection.sent.contains(.newChat))
        h.input.type("/new fresh start")
        await h.waitFor("second prompt") { h.output.text.components(separatedBy: "Switch? [y/N]").count == 3 }
        h.input.type("y")
        await h.waitForSent("new chat") { $0 == .newChat }
        await h.waitForSent("message") { $0 == .send(text: "fresh start", imagePaths: []) }
        _ = await h.finish()
    }
}

/// A one-shot's run that does not end as it should, as the app's answer to the first `chats` tells it.
@MainActor
@Suite struct OneShotEndingTests {
    private func run(_ outs: [FakeConnection.Out], generating: Bool = true) async -> (code: Int32, output: FakeOutput) {
        let flags = RemoteFlags(generating: generating)
        // `new` asks for the list before it sends; the answers under test are the ones after.
        let sent = Flag(false)
        let conn = server(snapshot([], flags: flags)) { request in
            switch request {
            case .send:
                sent.value = true
                return nil
            case .chats: return sent.value ? outs : nil
            default: return nil
            }
        }
        let h = Harness(conn, command: .new("hello"), finishRunAtEnd: true)
        h.input.end()
        return (await h.task.value, h.output)
    }

    private var working: FakeConnection.Out {
        .reply(.chats([RemoteChat(id: chatA, title: "Chat one", updatedAt: Date(), state: .generating, isCurrent: true)]))
    }

    private var tail: FakeConnection.Out {
        .event(.blockAppended(RemoteBlock(block: .assistant(id: "a1", text: "the last words", modelName: "Model"))))
    }

    @Test func whatArrivedBeforeTheConnectionWentIsPrinted() async {
        let (code, output) = await run([working, tail, .drop])
        #expect(code == 1)
        #expect(output.text.contains("the last words"))
        #expect(output.errors == "The reply was cut off.\n")
    }

    @Test func aConnectionLostAfterTheReplyEndedSaysSo() async {
        let (code, output) = await run([working, tail, .event(.flagsChanged(RemoteFlags())), .drop])
        #expect(code == 1)
        #expect(output.errors == "The connection to Bismuth was lost.\n")
    }

    @Test func aSwitchBeforeTheFirstFlagsCutsTheReplyOff() async {
        let (code, output) = await run([.event(.chatSwitched(chatID: chatB, title: "Other")), working], generating: false)
        #expect(code == 1)
        #expect(output.errors == "The reply was cut off.\n")
    }

    @Test func fallingBehindCutsTheReplyOff() async {
        let (code, output) = await run([.event(.fellBehind), working])
        #expect(code == 1)
        #expect(output.errors == "The reply was cut off.\n")
    }
}
