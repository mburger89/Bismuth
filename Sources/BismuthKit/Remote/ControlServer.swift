import BismuthCore
import Foundation
import Observation

/// The app side of the terminal client: answers requests on the private socket and streams the open chat's changes to
/// the clients attached to it. With no client attached nothing here runs: the journal is off and no observation is armed.
@MainActor
public final class ControlServer {
    /// The line a refused `hello` carries; the CLI prints it as is.
    public static let versionMismatch = "This bismuth command is from a different Bismuth version; reinstall it from Settings."
    static let stillRunning = "A reply is still running \u{2014} /stop first."

    /// Written by a connection that drops a slow client: one `fellBehind` event, no newline.
    private nonisolated static let overflowLine: Data = {
        let line = (try? ServerMessage.event(.fellBehind).encodedLine()) ?? Data()
        return Data(line.dropLast())
    }()

    /// One connected terminal.
    private final class Client {
        let id: Int
        let connection: Connection
        var greeted = false
        /// Sent `attach` and not `detach`: it gets the app-wide events, and `chatSwitched` when the open chat changes.
        var attached = false
        var feed: ChatFeed?

        init(connection: Connection) {
            id = connection.id
            self.connection = connection
        }
    }

    private let app: AppModel
    private let server: SocketServer
    private let onQuit: @MainActor () -> Void
    private var clients: [Int: Client] = [:]
    private var feeds: [UUID: ChatFeed] = [:]
    private var started = false
    /// The ordered path to the terminals for everything but request replies; made by `start()`.
    private var pump: EventPump?

    // What the clients were last told, to send an event only when the value changed.
    private var observing = false
    /// Makes a registration left over from an earlier attach harmless when a new one is armed.
    private var observationGeneration = 0
    private var trackedChatID: UUID?
    private var lastFlags = RemoteFlags()
    private var lastCard = TaskCard()
    private var lastLoad: String?
    private var lastChatsRevision = 0
    private var lastSaveFailed: Set<UUID> = []

    public init(app: AppModel, path: URL, maxBuffered: Int = 8 << 20, onQuit: @escaping @MainActor () -> Void = { exit(0) }) {
        self.app = app
        self.onQuit = onQuit
        server = SocketServer(path: path, maxBuffered: maxBuffered)
    }

    /// Throws `SocketServer.StartError.alreadyServed` when another Bismuth serves this data directory.
    public func start() throws {
        try server.start { [weak self] connection in self?.accept(connection) }
        pump = EventPump { [weak self] clientID in
            Task { @MainActor in self?.slowClientGone(clientID) }
        }
        started = true
    }

    public func stop() {
        guard started else { return }
        started = false
        server.stop()
        for feed in feeds.values { feed.shutDown() }
        feeds = [:]
        for client in clients.values { client.feed = nil; client.attached = false }
        clients = [:]
        pump?.finish()
        pump = nil
    }

    /// Whether app state is being watched (tests).
    var isObserving: Bool { observing }

    /// Clients attached to a chat (tests).
    var attachedCount: Int { clients.values.filter { $0.attached }.count }

    // MARK: - Connections

    /// Runs on the server's queue: wires the connection to a stream that one main-actor task reads in order.
    private nonisolated func accept(_ connection: Connection) {
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        connection.overflowLine = Self.overflowLine
        connection.onLine = { continuation.yield($0) }
        connection.onClose = { continuation.finish() }
        Task { @MainActor [weak self] in
            guard let self else { connection.close(); return }
            let client = Client(connection: connection)
            clients[client.id] = client
            for await line in lines { await handle(line, from: client) }
            disconnect(client)
        }
    }

    private func disconnect(_ client: Client) {
        detach(client)
        client.attached = false
        clients[client.id] = nil
        updateObservation()
    }

    // MARK: - Requests

    private func handle(_ line: Data, from client: Client) async {
        guard started else { return }
        guard let message = try? RemoteProtocol.makeDecoder().decode(ClientMessage.self, from: line) else {
            finish(client, id: 0, .refused("Couldn't read that request."))
            return
        }
        let id = message.id
        if case .hello(let version) = message.request {
            guard version == RemoteProtocol.version else {
                finish(client, id: id, .refused(Self.versionMismatch))
                return
            }
            client.greeted = true
            let commands = SlashCommandRegistry.standard.commands.map {
                RemoteCommandInfo(name: $0.name, help: $0.help, takesArgument: $0.takesArgument)
            }
            reply(client, id, .hello(version: RemoteProtocol.version, appVersion: Self.appVersion, commands: commands))
            return
        }
        guard client.greeted else {
            finish(client, id: id, .refused("Say hello first."))
            return
        }
        switch message.request {
        case .hello: break
        case .chats: reply(client, id, .chats(chatRows(await app.allChats())))
        case .models: reply(client, id, .models(modelRows()))
        case .open(let chatID):
            await app.open(chatID)
            reply(client, id, app.current?.id == chatID ? .ok : .refused("No such chat."))
        case .newChat:
            app.newChat()
            reply(client, id, .ok)
        case .delete(let chatID):
            guard await app.allChats().contains(where: { $0.id == chatID }) else {
                reply(client, id, .refused("No such chat."))
                return
            }
            await app.delete(chatID)
            reply(client, id, .ok)
        case .attach(let lastBlocks):
            await ensureCurrent()
            if let snapshot = attach(client, lastBlocks: lastBlocks) {
                reply(client, id, .snapshot(snapshot))
            } else {
                reply(client, id, .refused("No chat is open."))
            }
        case .detach:
            detach(client)
            client.attached = false
            updateObservation()
            reply(client, id, .ok)
        case .olderBlocks(let before, let count): reply(client, id, olderBlocks(client, before: before, count: count))
        case .fullBlock(let blockID): reply(client, id, fullBlock(client, blockID: blockID))
        case .quit:
            finish(client, id: id, .ok)
            await app.shutdown()
            onQuit()
        case .send(let text, let imagePaths): reply(client, id, await send(text, imagePaths: imagePaths))
        case .stop:
            session(of: client)?.stop()
            reply(client, id, .ok)
        case .rerun:
            guard let session = session(of: client) else { reply(client, id, .refused("No chat is open.")); return }
            guard !session.isGenerating else { reply(client, id, .refused(Self.stillRunning)); return }
            session.rerunLast()
            reply(client, id, .ok)
        case .edit(let blockID, let text):
            guard let session = session(of: client) else { reply(client, id, .refused("No chat is open.")); return }
            guard !session.isGenerating else { reply(client, id, .refused(Self.stillRunning)); return }
            session.edit(blockID, newText: text)
            reply(client, id, .ok)
        case .approve(let blockID, let always): reply(client, id, answerApproval(client, blockID) { $0.approve(blockID, always: always) })
        case .deny(let blockID): reply(client, id, answerApproval(client, blockID) { $0.deny(blockID) })
        case .editCard(let edit):
            session(of: client)?.updateCard { Self.apply(edit, to: &$0) }
            reply(client, id, .ok)
        case .clearTask:
            session(of: client)?.clearTask()
            reply(client, id, .ok)
        case .undoClearTask:
            if let session = session(of: client), session.canUndoClearTask {
                session.undoClearTask()
                reply(client, id, .ok)
            } else {
                reply(client, id, .line("Nothing to undo."))
            }
        case .thinking(let on):
            session(of: client)?.thinking = on
            reply(client, id, .ok)
        case .model(let name): reply(client, id, runCommand("model", argument: name, in: session(of: client)))
        }
    }

    // MARK: - Actions

    /// The chat a request acts on: the one the client follows, else the window's.
    private func session(of client: Client) -> ChatSession? { client.feed?.session ?? app.current }

    /// Sends a draft the way the composer does: a known command runs, anything else (`//` included) goes to the model.
    private func send(_ draft: String, imagePaths: [String]) async -> RemoteReply {
        guard let session = app.current else { return .refused("No chat is open.") }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = text
        switch SlashParse.parse(text, registry: .standard) {
        case .command(let name, let argument):
            return runCommand(name, argument: argument, in: session)
        case .message(let parsed):
            message = parsed
        }
        guard !session.isGenerating else { return .refused(Self.stillRunning) }
        guard !message.isEmpty || !imagePaths.isEmpty else { return .refused("Nothing to send.") }
        var images: [ImageAttachment] = []
        if !imagePaths.isEmpty {
            guard let target = session.attachmentTarget else { return .refused("Couldn't attach images to this chat.") }
            guard imagePaths.count <= ComposerModel.imagesPerMessage else { return .refused(ImageIntakeError.tooMany.userMessage) }
            for path in imagePaths {
                switch await intake(path, target: target) {
                case .success(let image): images.append(image)
                case .failure(let reason):
                    for image in images { ComposerModel.discard(image, target: target) }
                    return .refused("Couldn't attach \(path): \(reason)")
                }
            }
        }
        guard app.current === session else {
            if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
            return .refused("The chat changed; send again.")
        }
        guard !session.isGenerating else { return .refused(Self.stillRunning) }
        if let refusal = session.send(message, images: images) {
            if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
            return .refused(refusal)
        }
        return .ok
    }

    /// Runs a registry command through the terminal's host and turns what it did into the reply.
    private func runCommand(_ name: String, argument: String?, in session: ChatSession?) -> RemoteReply {
        guard let session else { return .refused("No chat is open.") }
        guard let command = SlashCommandRegistry.standard.command(named: name) else { return .refused("No such command.") }
        let host = RemoteCommandHost(session: session)
        if let line = command.run(argument, host) { return .line(line) }
        switch host.pending {
        case .card(let card)?: return .card(card)
        case .models?: return .models(modelRows())
        case nil:
            if let refusal = host.refusal { return .refused(refusal) }
            return .ok
        }
    }

    /// An image file as an attachment, or why not. Only image files, by absolute path.
    private func intake(_ path: String, target: AttachmentTarget) async -> Result<ImageAttachment, AttachError> {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return .failure(AttachError("use an absolute path")) }
        let url = URL(fileURLWithPath: expanded)
        guard ComposerModel.isImageFile(url) else {
            return .failure(AttachError("not an image file"))
        }
        switch await ComposerModel.intake(file: url, target: target) {
        case .failure(let error): return .failure(AttachError(error.userMessage))
        case .success(var image):
            image.recognizedText = await Self.recognizedText(in: target.store.url(chatID: target.chatID, file: image.file))
            return .success(image)
        }
    }

    private struct AttachError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The text in an image, waiting at most 3 s like the composer; nil when it is not read by then.
    private static func recognizedText(in url: URL) async -> String? {
        let box = RecognitionBox()
        let reading = Task { box.finish(await TextRecognizer.recognize(url)) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !box.isDone, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        reading.cancel()
        return box.text
    }

    private final class RecognitionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        private var done = false
        var isDone: Bool { lock.withLock { done } }
        var text: String? { lock.withLock { value } }
        func finish(_ text: String) { lock.withLock { value = text; done = true } }
    }

    /// Answers an approval the first time only: the window or another terminal may have answered already.
    private func answerApproval(_ client: Client, _ blockID: String, _ answer: (ChatSession) -> Void) -> RemoteReply {
        guard let session = session(of: client), session.approvals[blockID] != nil else { return .line("Already answered.") }
        answer(session)
        return .ok
    }

    private static func apply(_ edit: CardEdit, to card: inout TaskCard) {
        func line(_ text: String) -> CardLine? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : CardLine(text: trimmed, by: .user)
        }
        switch edit {
        case .goal(let text): card.goal = line(text)
        case .now(let text): card.now = line(text)
        case .next(let text): card.next = line(text)
        case .plan(let items):
            let old = card.plan
            let texts = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            card.plan = texts.map { text in
                PlanItem(text: text, status: old.first { $0.text == text }?.status ?? .todo)
            }
        }
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Sent through the pump, behind every event already decided for this client, so a reply never overtakes one.
    private func reply(_ client: Client, _ id: Int, _ body: RemoteReply) {
        if let pump {
            if let feed = client.feed { feed.drain() }
            pump.yield(.reply(id: id, body, to: EventTarget(clientID: client.id, connection: client.connection)))
            return
        }
        guard let line = try? ServerMessage.reply(id: id, body).encodedLine() else { return }
        _ = client.connection.send(Data(line.dropLast()))
    }

    /// Answers and closes the connection.
    private func finish(_ client: Client, id: Int, _ body: RemoteReply) {
        guard let line = try? ServerMessage.reply(id: id, body).encodedLine() else { client.connection.close(); return }
        client.connection.sendFinal(Data(line.dropLast()))
    }

    /// With no chat open, the most recent one opens, or a new one when there are none.
    private func ensureCurrent() async {
        guard app.current == nil else { return }
        if let latest = await app.allChats().max(by: { $0.updatedAt < $1.updatedAt }) { await app.open(latest.id) }
        if app.current == nil { app.newChat() }
    }

    private func chatRows(_ chats: [ChatSummary]) -> [RemoteChat] {
        let limit = app.permissionSettings.maxToolSteps
        let currentID = app.current?.id
        return chats.map { summary in
            var state = RemoteChatState.idle
            if let session = app.sessionFor(summary.id) {
                if session.isCompacting {
                    state = .compacting
                } else if !session.approvals.isEmpty {
                    state = .awaitingApproval
                } else if session.isGenerating {
                    state = session.toolSteps >= 2 ? .runningStep(step: session.toolSteps, limit: limit) : .generating
                }
            }
            if state == .idle, app.saveFailedChatIDs.contains(summary.id) { state = .saveFailed }
            return RemoteChat(id: summary.id, title: summary.title, updatedAt: summary.updatedAt, state: state,
                              isCurrent: summary.id == currentID)
        }
    }

    private func modelRows() -> RemoteModels {
        let rows = app.models.map { model -> RemoteModelRow in
            let row = app.row(for: model)
            return RemoteModelRow(id: model.id, name: model.displayName, badge: row.badge?.rawValue,
                                  disabledReason: row.disabledReason, isLoaded: model.id == app.loadedModelID)
        }
        return RemoteModels(rows: rows, loadLine: loadLine)
    }

    private var loadLine: String? {
        switch app.loadState {
        case .idle: nil
        case .loading(let name): "Loading \(name)\u{2026}"
        case .failed(let message): message
        }
    }

    // MARK: - Snapshots and block fetches

    private func flags(of session: ChatSession) -> RemoteFlags {
        RemoteFlags(generating: session.isGenerating, stopping: session.isStopping, compacting: session.isCompacting,
                    thinking: session.thinking)
    }

    private func title(of session: ChatSession) -> String {
        let first = session.log.blocks.first { if case .user = $0 { true } else { false } }
        return ChatRecord.title(from: first.map { [StoredBlock($0)] } ?? [])
    }

    private func attach(_ client: Client, lastBlocks: Int) -> RemoteSnapshot? {
        guard let session = app.current, pump != nil else { return nil }
        detach(client)
        client.attached = true
        // The journal goes on in this turn, before the blocks are read, so nothing falls between snapshot and stream.
        let feed = feeds[session.id] ?? makeFeed(for: session)
        feed.add(clientID: client.id, connection: client.connection)
        client.feed = feed
        beginObservation()
        let blocks = session.log.blocks
        let count = max(0, min(lastBlocks, blocks.count))
        let tail = blocks.suffix(count).map { RemoteBlock.clipped(StoredBlock($0)) }
        return RemoteSnapshot(chatID: session.id, title: title(of: session), modelName: app.currentModel?.displayName,
                              card: session.cardState.current, blocks: tail, hasMoreBefore: blocks.count > count,
                              flags: flags(of: session), permissionLevel: session.permissionLevel ?? app.permissionSettings.level,
                              loadLine: loadLine, sandboxOff: app.permissionSettings.scopes.sandbox ? nil : true)
    }

    private func makeFeed(for session: ChatSession) -> ChatFeed {
        guard let pump else { preconditionFailure("attach on a stopped server") }
        let feed = ChatFeed(session: session, pump: pump)
        feeds[session.id] = feed
        return feed
    }

    /// The client's connection refused a line: it is closing (it was told `fellBehind`) and no longer a client.
    private func slowClientGone(_ clientID: Int) {
        guard let client = clients[clientID] else { return }
        detach(client)
        client.attached = false
        updateObservation()
    }

    /// Takes the client off its feed. The last client off a session's feed turns that session's journal off.
    private func detach(_ client: Client) {
        guard let feed = client.feed else { return }
        client.feed = nil
        feed.remove(clientID: client.id)
        if feed.isEmpty {
            feed.shutDown()
            if feeds[feed.session.id] === feed { feeds[feed.session.id] = nil }
        }
    }

    private func olderBlocks(_ client: Client, before: String, count: Int) -> RemoteReply {
        guard let session = client.feed?.session ?? app.current else { return .refused("No chat is open.") }
        let blocks = session.log.blocks
        guard let index = blocks.firstIndex(where: { $0.id == before }) else { return .refused("No such block.") }
        let start = max(0, index - max(0, count))
        return .blocks(blocks[start..<index].map { RemoteBlock.clipped(StoredBlock($0)) }, hasMoreBefore: start > 0)
    }

    private func fullBlock(_ client: Client, blockID: String) -> RemoteReply {
        guard let session = client.feed?.session ?? app.current else { return .refused("No chat is open.") }
        guard let block = session.log.blocks.first(where: { $0.id == blockID }) else { return .refused("No such block.") }
        return .blocks([RemoteBlock(block: StoredBlock(block))], hasMoreBefore: false)
    }

    // MARK: - App-wide changes

    private var attachedClients: [Client] { clients.values.filter { $0.attached } }
    /// The attached clients that follow the open chat now (not waiting to attach again after a switch).
    private var followingClients: [Client] { clients.values.filter { $0.feed != nil } }

    private func updateObservation() {
        if attachedClients.isEmpty { observing = false }
    }

    /// Starts watching the app's state while a client is attached. A pending registration is reused.
    private func beginObservation() {
        if !observing {
            observing = true
            observationGeneration += 1
            captureBaseline()
            arm()
        }
    }

    private func captureBaseline() {
        let session = app.current
        trackedChatID = session?.id
        lastFlags = session.map(flags(of:)) ?? RemoteFlags()
        lastCard = session?.cardState.current ?? TaskCard()
        lastLoad = loadLine
        lastChatsRevision = app.chatsRevision
        lastSaveFailed = app.saveFailedChatIDs
    }

    private func arm() {
        withObservationTracking {
            _ = app.current
            _ = app.chatsRevision
            _ = app.loadState
            _ = app.saveFailedChatIDs
            if let session = app.current {
                _ = session.isGenerating
                _ = session.isStopping
                _ = session.isCompacting
                _ = session.thinking
                _ = session.cardState
            }
        } onChange: { [weak self, generation = observationGeneration] in
            Task { @MainActor in self?.observedStateChanged(generation) }
        }
    }

    /// The registration fired (once): send what changed, then watch again while a client is still attached.
    private func observedStateChanged(_ generation: Int) {
        guard generation == observationGeneration else { return }
        guard observing, !attachedClients.isEmpty else {
            observing = false
            return
        }
        publishChanges()
        arm()
    }

    /// Sends `event` to `clients` through the pump, behind everything already journaled for the feeds they follow.
    private func post(_ event: RemoteEvent, to clients: [Client]) {
        guard let pump, !clients.isEmpty else { return }
        for feed in feeds.values where clients.contains(where: { $0.feed === feed }) { feed.drain() }
        pump.yield(.events([event], to: clients.map { EventTarget(clientID: $0.id, connection: $0.connection) }))
    }

    private func publishChanges() {
        let session = app.current
        if session?.id != trackedChatID {
            trackedChatID = session?.id
            lastFlags = session.map(flags(of:)) ?? RemoteFlags()
            lastCard = session?.cardState.current ?? TaskCard()
            // The clients' journals follow the window's chat only when they attach again (the snapshot comes with it).
            if let session {
                let event = RemoteEvent.chatSwitched(chatID: session.id, title: title(of: session))
                let switched = attachedClients
                post(event, to: switched)
                for client in switched { detach(client) }
            }
        } else if let session {
            let flags = flags(of: session)
            if flags != lastFlags {
                lastFlags = flags
                post(.flagsChanged(flags), to: followingClients)
            }
            let card = session.cardState.current
            if card != lastCard {
                lastCard = card
                post(.cardChanged(card), to: followingClients)
            }
        }
        let load = loadLine
        if load != lastLoad {
            lastLoad = load
            post(.loadChanged(load), to: attachedClients)
        }
        // The revision counts saves, deletes and renames whatever the sidebar's search shows.
        if app.chatsRevision != lastChatsRevision || app.saveFailedChatIDs != lastSaveFailed {
            lastChatsRevision = app.chatsRevision
            lastSaveFailed = app.saveFailedChatIDs
            post(.chatListChanged, to: attachedClients)
        }
    }
}
