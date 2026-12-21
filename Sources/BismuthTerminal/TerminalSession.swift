import BismuthCore
import Foundation

/// The interactive terminal: attaches to the app's open chat, prints it as it streams, and turns typed lines into
/// requests. Input, output and the connection are injected, so tests run it without a terminal or a socket.
///
/// Everything runs on the main actor in one loop. Input lines, server messages and interrupts arrive on one queue; a
/// request waits for its reply while setting everything else aside, to be handled in arrival order afterwards.
@MainActor
public final class TerminalSession {
    public typealias Reconnect = @Sendable () async throws -> any RemoteConnection

    public nonisolated static let versionMismatch =
        "This bismuth command is from a different Bismuth version; reinstall it from Settings."
    public nonisolated static let closedMessage = "Bismuth closed the connection."
    nonisolated static let snapshotBlocks = 20

    struct Disconnected: Error {}
    struct Exit: Error { let code: Int32 }

    enum Item: Sendable {
        case server(ServerMessage, Int)
        case closed(Int)
        case input(String)
        case inputEnded
        case interrupt
    }

    /// Owns the stream's iterator, which cannot be advanced through a main-actor property.
    final class ItemQueue: @unchecked Sendable {
        private var iterator: AsyncStream<Item>.Iterator
        init(_ stream: AsyncStream<Item>) { iterator = stream.makeAsyncIterator() }
        func next() async -> Item? { await iterator.next() }
    }

    enum Action { case none, reattach, reconnect }

    struct Streaming {
        var id: String
        var visible: Bool
        var dim: Bool
        /// Print "Thinking… N words" when the block settles (hidden thinking that began during this session).
        var summarize: Bool
    }

    // Injected.
    var connection: any RemoteConnection
    let reconnect: Reconnect?
    /// Piped input: at its end, after a send, the session stays until the run is over (a one-shot `bismuth new "msg"`).
    let finishRunAtEnd: Bool
    let input: any LineInput
    let output: any TextOutput
    let width: () -> Int
    let style: Style
    let command: Command
    /// Whether a person can answer a question: stdin is a terminal. Without one, a command that would stop a running chat
    /// or delete one refuses, unless `assumeYes` (`--yes`).
    let interactive: Bool
    let assumeYes: Bool

    // The queue everything arrives on.
    private let continuation: AsyncStream<Item>.Continuation
    private let queue: ItemQueue
    private var readers: [Task<Void, Never>] = []
    private var generation = 0
    private var nextRequestID = 1
    var backlog: [Item] = []
    var sawFellBehind = false
    var action = Action.none

    // What is on screen.
    var chatID: UUID?
    var title = ""
    var mirror = RemoteMirror()
    var flags = RemoteFlags()
    /// The snapshot's model name: the status line's fallback when the flags carry none.
    var modelName: String?
    var pendingApproval: String?
    var streaming: Streaming?
    var column = 0
    var promptShown = false
    /// Set once a message is accepted, until the reply starts or something else prints: no prompt in between.
    var holdPrompt = false
    var sentSomething = false
    var lastSendRefused = false
    /// An error notice arrived after the first send: a one-shot run that ended in one exits 1.
    var sawErrorNotice = false
    var showThinking = false
    /// The tool blocks seen so far, in order, to tell a call that waits for an earlier one from one that runs.
    var toolOrder: [String] = []
    var toolRecords: [String: ToolBlockRecord] = [:]
    var toolPrinted: [String: Bool] = [:]  // block id to "its result is printed" (false: only the header is)
    var stepNumbers: [String: Int] = [:]
    var stepBlocks: [Int: String] = [:]
    var oldestBlockID: String?
    var hasMoreBefore = false
    var sentEchoes: [String] = []
    var pendingImages: [String] = []
    /// The chat's queued messages, in order.
    var queuedItems: [RemoteQueueItem] = []
    /// The image paths this terminal sent with each queued message, by item id.
    var ownImages: [String: [String]] = [:]
    var stopRequested = false
    var serverCommands: [RemoteCommandInfo] = []
    /// The rows of the model list last printed, which `/model N` picks from.
    var lastModels: [RemoteModelRow]?

    public init(connection: any RemoteConnection, input: any LineInput, output: any TextOutput, width: @escaping () -> Int,
                style: Style, command: Command = .attachCurrent, interactive: Bool = true, assumeYes: Bool = false,
                finishRunAtEnd: Bool = false, reconnect: Reconnect? = nil) {
        self.interactive = interactive
        self.assumeYes = assumeYes
        self.finishRunAtEnd = finishRunAtEnd
        self.connection = connection
        self.input = input
        self.output = output
        self.width = width
        self.style = style
        self.command = command
        self.reconnect = reconnect
        let (stream, continuation) = AsyncStream<Item>.makeStream()
        self.continuation = continuation
        self.queue = ItemQueue(stream)
    }

    /// Ctrl-C: stops a running reply, or leaves when idle. Safe to call from any thread.
    public nonisolated func interrupt() { continuation.yield(.interrupt) }

    // MARK: - Running

    /// Runs until the user leaves or the connection ends; returns the exit code.
    public func run() async -> Int32 {
        let lines = input.lines
        let queue = continuation
        readers.append(Task.detached {
            for await line in lines { queue.yield(.input(line)) }
            queue.yield(.inputEnded)
        })
        startReader()
        defer {
            for reader in readers { reader.cancel() }
            connection.close()
            continuation.finish()
        }
        var handshakeNeeded = true
        var commandPending = true
        var firstMessage: String?
        while true {
            do {
                if handshakeNeeded {
                    try await handshake()
                    handshakeNeeded = false
                }
                if commandPending {
                    commandPending = false
                    if let code = try await runCommand(&firstMessage) { return code }
                }
                try await attach()
                if let message = firstMessage {
                    firstMessage = nil
                    try await send(message)
                    if lastSendRefused { return await leave(1) }
                }
                return try await interact()
            } catch let exit as Exit {
                return exit.code
            } catch is Disconnected {
                if sawFellBehind, reconnect != nil {
                    sawFellBehind = false
                    backlog.removeAll()
                    action = .none
                    if await replaceConnection() {
                        handshakeNeeded = true
                        continue
                    }
                }
                finishLine()
                output.writeError(Self.closedMessage + "\n")
                return 1
            } catch {
                output.writeError("Something went wrong talking to Bismuth.\n")
                return 1
            }
        }
    }

    private func startReader() {
        let connection = self.connection
        let queue = continuation
        let current = generation
        readers.append(Task.detached {
            do {
                for try await message in connection.messages { queue.yield(.server(message, current)) }
            } catch {}
            queue.yield(.closed(current))
        })
    }

    private func replaceConnection() async -> Bool {
        guard let reconnect else { return false }
        connection.close()
        generation += 1
        do { connection = try await reconnect() } catch { return false }
        startReader()
        return true
    }

    private func handshake() async throws {
        switch try await request(.hello(version: RemoteProtocol.version)) {
        case .hello(let version, _, let commands) where version == RemoteProtocol.version:
            serverCommands = commands
            return
        case .refused(let message):
            output.writeError(Wrap.sanitizedLine(message) + "\n")
            throw Exit(code: 1)
        default:
            output.writeError(Self.versionMismatch + "\n")
            throw Exit(code: 1)
        }
    }

    /// The commands that do their work and leave (`chats`, `models`, `quit`) return an exit code; `open` and `new`
    /// switch the chat and fall through to the attach.
    private func runCommand(_ firstMessage: inout String?) async throws -> Int32? {
        switch command {
        case .attachCurrent:
            return nil
        case .chats(let json):
            guard let chats = try await chatList() else { return 1 }
            if json { writeJSON(chats) } else { rawLines(ListRenderer.chats(chats, width: width(), style: style, now: Date())) }
            return 0
        case .models(let json):
            switch try await request(.models) {
            case .models(let models):
                if json { writeJSON(models.rows) } else { rawLines(ListRenderer.models(models, width: width(), style: style)) }
                return 0
            case .refused(let message):
                output.writeError(message + "\n")
                return 1
            default:
                output.writeError("Bismuth gave an answer this command does not understand.\n")
                return 1
            }
        case .quit:
            switch try? await request(.quit) {
            case .line(let text)?: output.write(Wrap.sanitizedLine(text) + "\n")
            case .refused(let text)?:
                output.writeError(Wrap.sanitizedLine(text) + "\n")
                return 1
            default: output.write("Bismuth is quitting.\n")
            }
            return 0
        case .open(let target):
            guard try await mayLeaveRunningChat(opening: target), try await openChat(target) else { return 1 }
            return nil
        case .new(let message):
            guard try await mayLeaveRunningChat(opening: nil), try await newChat() else { return 1 }
            firstMessage = message
            return nil
        case .delete(let target):
            return try await deleteChat(target, fromShell: true) ? 0 : 1
        }
    }

    // MARK: - Queue and requests

    /// The next item from the queue, setting aside anything from a connection that has been replaced.
    private func streamItem() async throws -> Item {
        while true {
            guard let item = await queue.next() else { throw Disconnected() }
            switch item {
            case .server(let message, let from):
                guard from == generation else { continue }
                if case .event(.fellBehind) = message { sawFellBehind = true }
                return item
            case .closed(let from):
                guard from == generation else { continue }
                throw Disconnected()
            default:
                return item
            }
        }
    }

    func request(_ request: RemoteRequest) async throws -> RemoteReply {
        let id = nextRequestID
        nextRequestID += 1
        do { try connection.send(ClientMessage(id: id, request: request)) } catch { throw Disconnected() }
        while true {
            let item = try await streamItem()
            if case .server(.reply(let replyID, let reply), _) = item, replyID == id { return reply }
            if case .interrupt = item, backlog.contains(where: { if case .interrupt = $0 { true } else { false } }) {
                // A second Ctrl-C while the app is not answering: leave.
                throw Exit(code: 0)
            }
            backlog.append(item)
        }
    }

    /// The next line typed, or nil at end of input. Everything else that arrives meanwhile waits in the backlog.
    func inputLine() async throws -> String? {
        // A line typed while a request was waiting is already in the backlog.
        if let index = backlog.firstIndex(where: {
            switch $0 {
            case .input, .inputEnded, .interrupt: true
            default: false
            }
        }) {
            switch backlog[index] {
            case .input(let line):
                backlog.remove(at: index)
                return line
            case .interrupt:
                backlog.remove(at: index)
                return nil
            default:
                return nil
            }
        }
        while true {
            let item = try await streamItem()
            switch item {
            case .input(let line): return line
            case .inputEnded:
                backlog.append(item)
                return nil
            case .interrupt: return nil
            default: backlog.append(item)
            }
        }
    }

    // MARK: - The loop

    private func interact() async throws -> Int32 {
        while true {
            refreshPrompt()
            let item = backlog.isEmpty ? try await streamItem() : backlog.removeFirst()
            switch item {
            case .server(.event(let event), _):
                handle(event)
            case .server, .closed:
                break
            case .input(let line):
                promptShown = false
                if let code = try await handleInput(line) { return await leave(code) }
            case .inputEnded:
                if finishRunAtEnd, sentSomething, !lastSendRefused { await waitForIdle() }
                let pausedAtEnd = finishRunAtEnd && flags.pausedNoticeID != nil
                return await leave(lastSendRefused || sawErrorNotice || pausedAtEnd ? 1 : 0)
            case .interrupt:
                if flags.generating, !stopRequested {
                    stopRequested = true
                    showReplyContent(try await request(.stop))
                } else {
                    return await leave(0)
                }
            }
            switch action {
            case .none: break
            case .reattach:
                action = .none
                try await attach()
            case .reconnect:
                action = .none
                throw Disconnected()
            }
        }
    }

    /// At end of input after an accepted send (a one-shot `bismuth new "msg"`): stays attached and prints the run as it
    /// goes, until the open chat is idle. Each `chats` reply comes through the ordered pump, so every event decided
    /// before it has been handled by then. Ctrl-C leaves at once.
    private func waitForIdle() async {
        while true {
            guard let reply = try? await request(.chats), case .chats(let rows) = reply else { return }
            while !backlog.isEmpty {
                switch backlog.removeFirst() {
                case .server(.event(let event), _): handle(event)
                case .interrupt: return
                default: break
                }
            }
            if flags.pausedNoticeID != nil { return }  // paused for repeating itself: the run waits for a person
            if (rows.first(where: \.isCurrent)?.state ?? .idle) == .idle || action != .none { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func leave(_ code: Int32) async -> Int32 {
        finishLine()
        let id = nextRequestID
        _ = try? connection.send(ClientMessage(id: id, request: .detach))
        return code
    }

    func attach() async throws {
        switch try await request(.attach(lastBlocks: Self.snapshotBlocks)) {
        case .snapshot(let snapshot):
            show(snapshot)
        case .refused(let message):
            output.writeError(Wrap.sanitizedLine(message) + "\n")
            throw Exit(code: 1)
        default:
            output.writeError("Bismuth gave an answer the attach does not understand.\n")
            throw Exit(code: 1)
        }
    }
}
