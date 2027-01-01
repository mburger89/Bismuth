import BismuthCore
import Foundation
import Observation
import SystemConfiguration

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

    /// What a connection turned out to be, by its first line.
    enum ClientKind: Equatable {
        case terminal
        case phone(deviceID: UUID)
    }

    /// One connected terminal or phone.
    private final class Client {
        /// Assigned by the server: the Unix socket and the TCP listener each count their connections from 1.
        let id: Int
        let connection: Connection
        /// Accepted from the network listener, so it must be a phone.
        let viaNetwork: Bool
        var kind = ClientKind.terminal
        /// The protocol version this connection speaks: the terminal's must match exactly, a phone's is negotiated.
        var version = RemoteProtocol.version
        var greeted = false
        /// Told no and being closed: what else it sent is dropped, not read.
        var refused = false
        /// Sent `attach` and not `detach`: it gets the app-wide events, and `chatSwitched` when the open chat changes.
        var attached = false
        var feed: ChatFeed?
        /// A phone's own open chat (held by `.connection(id)`); a terminal follows the window's instead.
        var chat: ChatSession?
        /// The phone's last `foreground(Bool)`.
        var foreground = false
        /// Its phone was unpaired: lines already received are not run.
        var revoked = false

        init(id: Int, connection: Connection, viaNetwork: Bool) {
            self.id = id
            self.connection = connection
            self.viaNetwork = viaNetwork
        }

        var isPhone: Bool { if case .phone = kind { true } else { false } }
        var deviceID: UUID? { if case .phone(let id) = kind { id } else { nil } }
        var holder: SessionHolder { isPhone ? .connection(id) : .window }
        /// Who takes a queued message to edit it: every connection, the terminal too, so a take is a confirmed hand-off.
        var queueHolder: SessionHolder { .connection(id) }
        /// Knows the queue (protocol v3): the terminal, or a phone that negotiated 3 or more.
        var hasQueue: Bool { version >= 3 }
        /// Knows tool pictures (protocol v4).
        var hasToolPictures: Bool { version >= 4 }
    }

    private let app: AppModel
    private let server: SocketServer
    private let onQuit: @MainActor () -> Void
    private let phones: PairedPhones?
    private let pairing: PairingCodes?
    private var listeners: [TCPListener] = []
    private var nextClientID = 0
    private var clients: [Int: Client] = [:]
    private var feeds: [UUID: ChatFeed] = [:]
    private var started = false
    /// Tests change the chat here, after a send's pictures came in and before it checks the chat again.
    var beforeSendGuard: (@MainActor () async -> Void)?
    /// The same for a phone's model pick.
    var beforePickGuard: (@MainActor () async -> Void)?
    /// The ordered path to the terminals for everything but request replies; made by `start()`.
    private var pump: EventPump?

    // What the clients were last told, to send an event only when the value changed.
    private var observing = false
    /// Makes a registration left over from an earlier attach harmless when a new one is armed.
    private var observationGeneration = 0
    private var trackedChatID: UUID?
    private var lastFlags = RemoteFlags()
    private var lastQueue: [RemoteQueueItem] = []
    private var lastCard = TaskCard()
    private var lastLoad: String?
    private var lastChatsRevision = 0
    private var lastSaveFailed: Set<UUID> = []
    private var lastRunning: Set<UUID> = []
    private var lastAwaiting: Set<UUID> = []

    public init(app: AppModel, path: URL, phones: PairedPhones? = nil, pairing: PairingCodes? = nil,
                maxBuffered: Int = 8 << 20, onQuit: @escaping @MainActor () -> Void = { exit(0) }) {
        self.app = app
        self.onQuit = onQuit
        self.phones = phones
        self.pairing = pairing
        server = SocketServer(path: path, maxBuffered: maxBuffered)
        phones?.observeRemoval { [weak self] id in self?.closeConnections(of: id) }
    }

    /// Throws `SocketServer.StartError.alreadyServed` when another Bismuth serves this data directory.
    public func start() throws {
        try server.start { [weak self] connection in self?.accept(connection, viaNetwork: false) }
        pump = EventPump { [weak self] clientID in
            Task { @MainActor in self?.slowClientGone(clientID) }
        }
        started = true
        app.phoneProbe = self
    }

    public func stop() {
        guard started else { return }
        started = false
        if app.phoneProbe === self { app.phoneProbe = nil }
        server.stop()
        for listener in listeners { listener.stop() }
        listeners = []
        for feed in feeds.values { feed.shutDown() }
        feeds = [:]
        for client in clients.values {
            client.feed = nil
            client.attached = false
            app.releaseTaken(by: client.queueHolder)
            if client.isPhone { app.releaseAll(heldBy: client.holder) }
        }
        clients = [:]
        pump?.finish()
        pump = nil
    }

    /// Also accepts connections from the phone listener (Task 3). Every connection from it is a phone.
    public func attachListener(_ listener: TCPListener) throws {
        try listener.start { [weak self] connection in self?.accept(connection, viaNetwork: true) }
        // A rebind hands over a new listener; the ones that were stopped must not pile up.
        listeners.removeAll { $0 !== listener && $0.boundAddresses.isEmpty }
        listeners.append(listener)
    }

    var attachedListenerCount: Int { listeners.count }

    /// Closes every connection of one paired phone (it was unpaired).
    public func closeConnections(of deviceID: UUID) {
        for client in clients.values where client.deviceID == deviceID {
            client.revoked = true
            client.connection.close()
        }
    }

    /// Phones with the app in the foreground (device to the chat it has open there, nil when it shows only the list), for
    /// the push decision. A device with several connections counts when any of them is foreground.
    var foregroundPhones: [UUID: UUID?] {
        var result: [UUID: UUID?] = [:]
        for client in clients.values where client.foreground {
            guard let device = client.deviceID else { continue }
            let chat = client.feed != nil ? client.chat?.id : nil
            if case .some(.some) = result[device] { continue }
            result.updateValue(chat, forKey: device)
        }
        return result
    }

    /// Whether a connection (by the id a session holder carries) is a phone, not the terminal.
    func isPhoneConnection(_ id: Int) -> Bool { clients[id]?.isPhone ?? false }

    /// Whether app state is being watched (tests).
    var isObserving: Bool { observing }

    /// Clients attached to a chat (tests).
    var attachedCount: Int { clients.values.filter { $0.attached }.count }

    // MARK: - Connections

    /// Runs on the server's queue: wires the connection to a stream that one main-actor task reads in order.
    private nonisolated func accept(_ connection: Connection, viaNetwork: Bool) {
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        connection.overflowLine = Self.overflowLine
        connection.onLine = { continuation.yield($0) }
        connection.onClose = { continuation.finish() }
        Task { @MainActor [weak self] in
            guard let self else { connection.close(); return }
            nextClientID += 1
            let client = Client(id: nextClientID, connection: connection, viaNetwork: viaNetwork)
            clients[client.id] = client
            for await line in lines { await handle(line, from: client) }
            disconnect(client)
        }
    }

    private func disconnect(_ client: Client) {
        detach(client)
        client.attached = false
        client.chat = nil
        clients[client.id] = nil
        // Whatever it took to edit goes back in the queue before its chats are released.
        app.releaseTaken(by: client.queueHolder)
        if client.isPhone { app.releaseAll(heldBy: client.holder) }
        updateObservation()
    }

    // MARK: - Requests

    private func handle(_ line: Data, from client: Client) async {
        guard started else { return }
        // The same for a network connection that closed before it greeted.
        if client.refused || client.viaNetwork && !client.greeted && client.connection.isClosed { return }
        guard let message = try? RemoteProtocol.makeDecoder().decode(ClientMessage.self, from: line) else {
            finish(client, id: 0, .refused("Couldn't read that request."))
            return
        }
        let id = message.id
        guard !client.revoked else {
            client.connection.close()
            return
        }
        switch message.request {
        case .pair, .helloPhone:
            if client.greeted {
                reply(client, id, .refused(client.isPhone ? "Already connected." : "Not supported yet."))
            } else {
                phoneHandshake(client, id: id, message.request)
            }
            return
        case .hello(let version):
            if client.isPhone {
                reply(client, id, .refused("Not supported."))
                return
            }
            guard !client.viaNetwork else {
                finish(client, id: id, .refused(Self.pairFirst))
                return
            }
            guard version == RemoteProtocol.version else {
                finish(client, id: id, .refused(Self.versionMismatch))
                return
            }
            client.greeted = true
            client.connection.greeted()
            reply(client, id, .hello(version: RemoteProtocol.version, appVersion: Self.appVersion, commands: Self.commandInfos))
            return
        default:
            break
        }
        guard client.greeted else {
            finish(client, id: id, .refused(client.viaNetwork || message.request.isPhoneOnly ? Self.pairFirst : "Say hello first."))
            return
        }
        let phone = client.isPhone
        switch message.request {
        case .hello, .pair, .helloPhone: break
        case .chats:
            // A terminal waiting for a reply to end learns how its last save went. Nothing suspends between this and the
            // states read for the answer.
            let chats = if !phone, let chat = app.current { await app.allChats(afterSaving: chat) } else { await app.allChats() }
            if !phone {
                // A quit cut this reply off: no answer, so the terminal sees the connection go instead.
                if client.attached, app.current?.lastStopOrigin == .shutdown { return }
                if observing { publishChanges() }  // and gets the flags first
            }
            reply(client, id, .chats(chatRows(chats, currentID: phone ? ownChat(client)?.id : app.current?.id)))
        case .models: reply(client, id, .models(modelRows()))
        case .open(let chatID):
            if phone {
                reply(client, id, await phoneOpen(client, chatID))
            } else {
                await app.open(chatID)
                reply(client, id, app.current?.id == chatID ? .ok : .refused("No such chat."))
            }
        case .newChat:
            if phone { phoneNewChat(client) } else { app.newChat() }
            reply(client, id, .ok)
        case .delete(let chatID):
            guard await app.allChats().contains(where: { $0.id == chatID }) else {
                reply(client, id, .refused("No such chat."))
                return
            }
            await app.delete(chatID)
            reply(client, id, .ok)
        case .attach(let lastBlocks):
            if !phone { await ensureCurrent() }
            if let snapshot = attach(client, to: phone ? ownChat(client) : app.current, lastBlocks: lastBlocks) {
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
        case .quit where phone:
            reply(client, id, .refused("Not supported."))
        case .quit:
            let unsaved = await app.saveFailedChatsAgain()
            guard unsaved == 0 else {
                reply(client, id, .refused(AppModel.quitWarning(unsaved)))
                return
            }
            finish(client, id: id, .ok)
            // A quit that still asks in the window has its answer: everything is saved now.
            app.answerQuit(true)
            await app.shutdown()
            onQuit()
        case .send(let text, let imagePaths): reply(client, id, await send(text, imagePaths: imagePaths, from: client))
        case .stop:
            session(of: client)?.stop()
            reply(client, id, .ok)
        case .rerun:
            guard let session = session(of: client) else { reply(client, id, .refused("No chat is open.")); return }
            guard !session.isGenerating else { reply(client, id, .refused(Self.stillRunning)); return }
            session.rerunLast(by: client.holder)
            reply(client, id, .ok)
        case .continueReply:
            guard let session = session(of: client) else { reply(client, id, .refused("No chat is open.")); return }
            guard session.pausedNoticeID != nil else { reply(client, id, .line("Nothing to continue.")); return }
            session.continueReply()
            reply(client, id, .ok)
        case .edit(let blockID, let text):
            guard let session = session(of: client) else { reply(client, id, .refused("No chat is open.")); return }
            guard !session.isGenerating else { reply(client, id, .refused(Self.stillRunning)); return }
            session.edit(blockID, newText: text, by: client.holder)
            reply(client, id, .ok)
        case .approve(let blockID, let always): reply(client, id, answerApproval(client, blockID) { $0.approve(blockID, always: always) })
        case .deny(let blockID): reply(client, id, answerApproval(client, blockID) { $0.deny(blockID) })
        case .editCard, .clearTask, .undoClearTask, .thinking:
            reply(client, id, changeRequest(client, message.request))
        case .model(let name):
            // An agent chat's pick is refused below, so there is nothing to ask about first.
            if phone, ownChat(client)?.agent == nil, case let count = await runningRepliesStopped(by: name), count > 0 {
                reply(client, id, .wouldStop(count: count))
            } else {
                reply(client, id, runCommand("model", argument: name, in: session(of: client), for: client))
            }
        case .toolPicture(let blockID): reply(client, id, await toolPicture(client, blockID))
        case .setPictureHidden(let blockID, let hidden): reply(client, id, setPictureHidden(client, blockID, hidden))
        case .steerQueued, .deleteQueued, .takeQueued, .confirmTaken:
            reply(client, id, queueRequest(client, message.request))
        case .registerPush, .foreground, .sendImages, .stopChat, .switchModel, .forgetThisPhone:
            guard phone else {
                reply(client, id, .refused("Not supported yet."))
                return
            }
            reply(client, id, await phoneRequest(client, message.request))
        }
    }

    // MARK: - Phones

    static let pairFirst = "Pair or say hello first."
    static let phoneAccessOff = "Phone access is off."
    static let notPaired = "This phone isn't paired."

    private static let commandInfos = SlashCommandRegistry.standard.commands.map {
        RemoteCommandInfo(name: $0.name, help: $0.help, takesArgument: $0.takesArgument)
    }

    private static let macName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"

    /// `pair` and `helloPhone`: the only ways in for a phone. Any refusal closes the connection.
    private func phoneHandshake(_ client: Client, id: Int, _ request: RemoteRequest) {
        switch request {
        case .pair(let code, let device, let minVersion, let maxVersion):
            guard let phones, let pairing else {
                finish(client, id: id, .refused(Self.phoneAccessOff))
                return
            }
            guard minVersion <= maxVersion else {
                finish(client, id: id, .refused("Couldn't read that request."))
                return
            }
            // The version is settled before the code is spent, so a phone that must update can pair again afterwards.
            let negotiated = RemoteProtocol.negotiate(phone: minVersion...maxVersion, mac: RemoteProtocol.phoneVersions)
            if case .failure(let gap) = negotiated {
                finish(client, id: id, .versionMismatch(updatePhone: gap == .updatePhone))
                return
            }
            if case .success(let version) = negotiated { client.version = version }
            guard pairing.redeem(code) else {
                finish(client, id: id, .refused("That pairing code isn't valid."))
                return
            }
            do {
                let (phone, key) = try phones.add(device)
                becomePhone(client, deviceID: phone.id)
                reply(client, id, .paired(deviceID: phone.id, key: key, macName: Self.macName))
            } catch {
                finish(client, id: id, .refused("Couldn't pair this phone."))
            }
        case .helloPhone(let deviceID, let key, let minVersion, let maxVersion):
            guard let phones else {
                finish(client, id: id, .refused(Self.phoneAccessOff))
                return
            }
            guard phones.verify(deviceID: deviceID, key: key) else {
                finish(client, id: id, .refused(Self.notPaired))
                return
            }
            guard minVersion <= maxVersion else {
                finish(client, id: id, .refused("Couldn't read that request."))
                return
            }
            switch RemoteProtocol.negotiate(phone: minVersion...maxVersion, mac: RemoteProtocol.phoneVersions) {
            case .failure(let gap): finish(client, id: id, .versionMismatch(updatePhone: gap == .updatePhone))
            case .success(let version):
                client.version = version
                becomePhone(client, deviceID: deviceID)
                reply(client, id, .helloPhone(version: version, appVersion: Self.appVersion, macName: Self.macName,
                                              commands: Self.commandInfos))
            }
        default:
            break
        }
    }

    private func becomePhone(_ client: Client, deviceID: UUID) {
        client.kind = .phone(deviceID: deviceID)
        client.greeted = true
        client.connection.greeted()
        // A phone gets the chat list's changes from the start, attached to a chat or not.
        beginObservation()
    }

    /// The phone's own chat, or nil when it has none or it was deleted (then the phone no longer follows it).
    private func ownChat(_ client: Client) -> ChatSession? {
        guard let chat = client.chat else { return nil }
        guard app.sessionFor(chat.id) === chat else {
            detach(client)
            client.attached = false
            client.chat = nil
            updateObservation()
            return nil
        }
        return chat
    }

    /// Opens a saved chat for this phone only; the window stays where it is.
    private func phoneOpen(_ client: Client, _ chatID: UUID) async -> RemoteReply {
        let holder = client.holder
        guard let session = await app.holdSession(chatID, by: holder) else { return .refused("No such chat.") }
        // The phone may have gone, or the chat been deleted, while it loaded.
        guard started, clients[client.id] === client, app.sessionFor(chatID) === session else {
            app.release(chatID, by: holder)
            return .refused("No such chat.")
        }
        if client.chat === session { return .ok }
        let previous = client.chat
        detach(client)
        client.attached = false
        client.chat = session
        updateObservation()
        if let previous { app.release(previous.id, by: holder) }
        return .ok
    }

    /// A new chat for this phone only (an empty one it already has is reused).
    /// With `announce` the phone is told it moved (`chatSwitched`), for a `/new` typed in its composer.
    private func phoneNewChat(_ client: Client, announce: Bool = false) {
        // A phone's new chat is a local one, so an empty agent chat is not reused.
        if let chat = ownChat(client), chat.log.blocks.isEmpty, !chat.isGenerating, chat.agent == nil,
           !chat.holdsUnsentInput { return }
        let previous = client.chat
        detach(client)
        client.attached = false
        let fresh = app.newSession(by: client.holder)
        client.chat = fresh
        updateObservation()
        if let previous { app.release(previous.id, by: client.holder) }
        if announce { post(.chatSwitched(chatID: fresh.id, title: fresh.shownTitle), to: [client]) }
    }

    private func phoneRequest(_ client: Client, _ request: RemoteRequest) async -> RemoteReply {
        switch request {
        case .registerPush(let token, let environment, let topic):
            if let device = client.deviceID { phones?.updatePush(deviceID: device, token: token, environment: environment, topic: topic) }
            return .ok
        case .foreground(let on):
            client.foreground = on
            return .ok
        case .sendImages(let text, let images):
            return await send(text, imagePaths: [], uploads: images, from: client)
        case .stopChat(let chatID):
            app.stopReply(in: chatID)
            return .ok
        case .switchModel(let name, let stopRunning):
            return await switchModel(name, stopRunning: stopRunning, from: client)
        case .forgetThisPhone:
            guard let device = client.deviceID else { return .refused("Not supported.") }
            // After this reply has been queued: removing the phone closes its connections.
            Task { @MainActor [weak self] in
                do { try self?.phones?.remove(device) } catch {
                    BismuthLog.logger(.storage).error("a phone that asked to be forgotten could not be removed")
                }
            }
            return .ok
        default:
            return .refused("Not supported.")
        }
    }

    /// "This stops 2 running replies. Switch from the model picker." (a typed `/model` cannot ask).
    static func stopsRunning(_ count: Int) -> String {
        "This stops \(count) running \(count == 1 ? "reply" : "replies"). Switch from the model picker."
    }

    /// How many running replies picking `query` would stop: 0 when none of a local model runs, the name matches no model, or
    /// that model is already loaded as it would be. A pick says nothing to an agent's reply.
    func runningRepliesStopped(by query: String) async -> Int {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, case .model(let model) = RemoteCommandHost.resolveModel(name, in: app) else { return 0 }
        let running = app.liveSessions.filter { $0.isGenerating && $0.agent == nil }.count
        guard running > 0, !(await app.isCurrentlyLoaded(model)) else { return 0 }
        return running
    }

    /// A model pick from a phone. It stops every running reply, so with some running it asks first.
    private func switchModel(_ name: String, stopRunning: Bool, from client: Client) async -> RemoteReply {
        if let line = ownChat(client)?.localModelRefusal { return .refused(line) }
        let model: ModelEntry
        switch RemoteCommandHost.resolveModel(name, in: app) {
        case .model(let found): model = found
        case .line(let text), .refused(let text): return .refused(text)
        }
        if !stopRunning {
            let count = await runningRepliesStopped(by: name)
            if count > 0 { return .wouldStop(count: count) }
        }
        await beforePickGuard?()
        // The window can have given this chat to an agent while the count was read.
        if let line = ownChat(client)?.localModelRefusal { return .refused(line) }
        Task { await app.select(model: model) }
        return .ok
    }

    // MARK: - Actions

    /// The chat a request acts on: the one the client follows, else the window's.
    private func session(of client: Client) -> ChatSession? {
        client.isPhone ? ownChat(client) : client.feed?.session ?? app.current
    }

    /// Sends a draft the way the composer does: a known command runs, anything else (`//` included) goes to the model.
    private func send(_ draft: String, imagePaths: [String], uploads: [ImageUpload] = [],
                      from client: Client) async -> RemoteReply {
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        // Whose chat it was when this was sent: an empty one can change that in place while pictures come in.
        let side = session.agent?.kind
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = text
        switch SlashParse.parse(text, registry: .standard) {
        case .command(let name, let argument):
            if client.isPhone, name == "model", session.agent == nil, let argument,
               case let count = await runningRepliesStopped(by: argument), count > 0 {
                return .refused(Self.stopsRunning(count))
            }
            return runCommand(name, argument: argument, in: session, for: client)
        case .message(let parsed):
            message = parsed
        }
        // A v3 client may send into a running reply: it is queued.
        guard client.hasQueue || !session.isGenerating else { return .refused(Self.stillRunning) }
        guard !message.isEmpty || !imagePaths.isEmpty || !uploads.isEmpty else { return .refused("Nothing to send.") }
        guard !client.isPhone || imagePaths.isEmpty else { return .refused("Photos aren't supported yet.") }
        var images: [ImageAttachment] = []
        if !uploads.isEmpty {
            guard let target = session.attachmentTarget else { return .refused("Couldn't attach images to this chat.") }
            guard uploads.count <= ComposerModel.imagesPerMessage else { return .refused(ImageIntakeError.tooMany.userMessage) }
            for upload in uploads {
                switch await ComposerModel.intake(upload.data, typeHint: upload.typeHint, name: nil, target: target) {
                case .success(var image):
                    let file = target.store.url(chatID: target.chatID, file: image.file)
                    await Self.boundedRead(into: &image) { await TextRecognizer.recognize(file) }
                    images.append(image)
                case .failure(let reason):
                    for image in images { ComposerModel.discard(image, target: target) }
                    return .refused(reason.userMessage)
                }
            }
        }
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
        await beforeSendGuard?()
        guard self.session(of: client) === session, session.agent?.kind == side else {
            if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
            return .refused("The chat changed; send again.")
        }
        if client.hasQueue {
            switch session.submit(message, images: images, by: client.holder) {
            case .sent: return .ok
            case .queued(let itemID): return .queued(itemID: itemID)
            case .refused(let refusal):
                if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
                return .refused(refusal)
            }
        }
        guard !session.isGenerating else {
            if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
            return .refused(Self.stillRunning)
        }
        if let refusal = session.send(message, images: images, by: client.holder) {
            if let target = session.attachmentTarget { for image in images { ComposerModel.discard(image, target: target) } }
            return .refused(refusal)
        }
        return .ok
    }

    /// The task card's requests and `/thinking`: an agent chat has neither.
    /// A phone gets it as a refusal: the released app shows only those, and turns its thinking switch over on anything else.
    private func changeRequest(_ client: Client, _ request: RemoteRequest) -> RemoteReply {
        let session = session(of: client)
        if let line = session?.unavailableLine { return client.isPhone ? .refused(line) : .line(line) }
        switch request {
        case .editCard(let edit): session?.updateCard { Self.apply(edit, to: &$0) }
        case .clearTask: session?.clearTask()
        case .undoClearTask:
            guard let session, session.canUndoClearTask else { return .line("Nothing to undo.") }
            session.undoClearTask()
        case .thinking(let on): session?.thinking = on
        default: return .refused("Not supported.")
        }
        return .ok
    }

    /// `steerQueued`, `deleteQueued`, `takeQueued` and `confirmTaken`: the queue requests of a v3 client.
    private func queueRequest(_ client: Client, _ request: RemoteRequest) -> RemoteReply {
        guard client.hasQueue else { return .refused("Not supported.") }
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        switch request {
        case .steerQueued(let itemID):
            switch session.steerQueued(itemID, by: client.holder) {
            case .steering, .gone: return .ok
            case .sentQueue: return .line("Nothing is running; sending the queue.")
            case .refused(let line): return .refused(line)
            }
        case .deleteQueued(let itemID):
            session.deleteQueued(itemID)
            return .ok
        case .takeQueued(let itemID):
            let label = client.isPhone ? "iPhone" : "Terminal"
            guard let taken = session.takeQueued(itemID, by: client.queueHolder, label: label) else { return .ok }
            return .takenMessage(itemID: taken.id, text: taken.text, imageCount: taken.images.count)
        case .confirmTaken(let itemID):
            session.confirmTaken(itemID, by: client.queueHolder)
            return .ok
        default:
            return .refused("Not supported.")
        }
    }

    private func queueItems(of session: ChatSession) -> [RemoteQueueItem] {
        session.queue.items.map { item in
            switch item.state {
            case .queued: RemoteQueueItem(id: item.id, text: item.text, imageCount: item.images.count, state: .queued)
            case .steering: RemoteQueueItem(id: item.id, text: item.text, imageCount: item.images.count, state: .steering)
            case .taken(_, let label):
                RemoteQueueItem(id: item.id, text: item.text, imageCount: item.images.count, state: .taken, takenBy: label)
            }
        }
    }

    private func remoteBlock(_ block: ChatBlock, in session: ChatSession, clipped: Bool = true) -> RemoteBlock {
        var remote = clipped ? RemoteBlock.clipped(StoredBlock(block)) : RemoteBlock(block: StoredBlock(block))
        if session.log.steeredUserIDs.contains(block.id) { remote.steered = true }
        return remote
    }

    /// Runs a registry command through the terminal's host and turns what it did into the reply.
    private func runCommand(_ name: String, argument: String?, in session: ChatSession?, for client: Client) -> RemoteReply {
        guard let session else { return .refused("No chat is open.") }
        guard let command = SlashCommandRegistry.standard.command(named: name) else { return .refused("No such command.") }
        let host = RemoteCommandHost(session: session, newChat: client.isPhone ? { [weak self, weak client] in
            if let self, let client { self.phoneNewChat(client, announce: true) }
        } : nil)
        if let line = command.run(argument, host) { return .line(line) }
        switch host.pending {
        case .card(let card)?: return .card(card)
        case .models?: return .models(modelRows())
        case nil:
            if let refusal = host.refusal { return .refused(refusal) }
            return .ok
        }
    }

    /// A picture or video file as an attachment, or why not. Only those, by absolute path. The app reads the file itself, so
    /// nothing but the path crosses the wire.
    private func intake(_ path: String, target: AttachmentTarget) async -> Result<ImageAttachment, AttachError> {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return .failure(AttachError("use an absolute path")) }
        let url = URL(fileURLWithPath: expanded)
        guard ComposerModel.isAttachableFile(url) else {
            return .failure(AttachError("not an image or video file"))
        }
        switch await ComposerModel.intake(file: url, target: target, readsText: false) {
        case .failure(let error): return .failure(AttachError(error.userMessage))
        case .success(var image):
            // Text is read for at most 3 s, for a video from its frames as for a picture.
            if let clip = image.clip {
                let chatID = target.chatID, store = target.store
                await Self.boundedRead(into: &image) { try? await VideoIntake.readText(clip, chatID: chatID, store: store) }
            } else {
                let file = target.store.url(chatID: target.chatID, file: image.file)
                await Self.boundedRead(into: &image) { await TextRecognizer.recognize(file) }
            }
            return .success(image)
        }
    }

    private struct AttachError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Keeps the result of `read` on `image`, waiting at most 3 s like the composer; a read not done by then is
    /// cancelled and leaves the image as not read.
    private static func boundedRead(into image: inout ImageAttachment, _ read: @escaping @Sendable () async -> String?) async {
        let box = RecognitionBox()
        let reading = Task { box.finish(await read()) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !box.isDone, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        // Taken before the cancel: a cancelled read gives nil, which is not a failed one.
        let result = box.result
        reading.cancel()
        if let result { image.keepText(result) }
    }

    private final class RecognitionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String??
        var isDone: Bool { lock.withLock { value != nil } }
        var result: String?? { lock.withLock { value } }
        func finish(_ text: String?) { lock.withLock { value = .some(text) } }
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

    static var appVersion: String {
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
        client.refused = true
        guard let line = try? ServerMessage.reply(id: id, body).encodedLine() else { client.connection.close(); return }
        client.connection.sendFinal(Data(line.dropLast()))
    }

    /// With no chat open, the most recent one opens, or a new one when there are none.
    private func ensureCurrent() async {
        guard app.current == nil else { return }
        if let latest = await app.allChats().max(by: { $0.updatedAt < $1.updatedAt }) { await app.open(latest.id) }
        if app.current == nil { app.newChat() }
    }

    private func chatRows(_ chats: [ChatSummary], currentID: UUID?) -> [RemoteChat] {
        let limit = app.permissionSettings.maxToolSteps
        return chats.map { summary in
            var state = RemoteChatState.idle
            if let session = app.sessionFor(summary.id) {
                if session.isCompacting {
                    state = .compacting
                } else if !session.approvals.isEmpty || session.pausedNoticeID != nil {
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
        // An agent chat's status names the agent and has no figures; the local model's thinking is not its either.
        let status = session.status
        return RemoteFlags(generating: session.isGenerating, stopping: session.isStopping, compacting: session.isCompacting,
                           thinking: session.agent == nil && session.thinking,
                           compactionProgress: session.isCompacting ? Self.quantized(session.compactionProgress ?? 0) : nil,
                           modelName: status.modelName, contextPercent: status.contextPercent,
                           tokensPerSecond: status.tokensPerSecond, pausedNoticeID: session.pausedNoticeID)
    }

    /// Progress rounded down to a multiple of 0.05, so the phones hear of it in 5% steps.
    static func quantized(_ progress: Double) -> Double {
        (progress * 20 + 1e-9).rounded(.down) / 20
    }

    private func attach(_ client: Client, to session: ChatSession?, lastBlocks: Int) -> RemoteSnapshot? {
        guard let session, pump != nil else { return nil }
        detach(client)
        client.attached = true
        // The journal goes on in this turn, before the blocks are read, so nothing falls between snapshot and stream.
        let feed = feeds[session.id] ?? makeFeed(for: session)
        if client.isPhone, !clients.values.contains(where: { $0.isPhone && $0.feed === feed }) {
            feed.phoneFlags = flags(of: session)
            feed.phoneQueue = queueItems(of: session)
            feed.phoneCard = session.cardState.current
        }
        feed.add(clientID: client.id, connection: client.connection)
        client.feed = feed
        beginObservation()
        // The registration made earlier does not watch this chat's flags.
        if client.isPhone { rearm() }
        let blocks = session.log.blocks
        let count = max(0, min(lastBlocks, blocks.count))
        let tail = blocks.suffix(count).map { remoteBlock($0, in: session) }
        return RemoteSnapshot(chatID: session.id, title: session.shownTitle, modelName: session.status.modelName,
                              card: session.cardState.current, blocks: tail, hasMoreBefore: blocks.count > count,
                              flags: flags(of: session), permissionLevel: session.permissionLevel ?? app.permissionSettings.level,
                              loadLine: loadLine, sandboxOff: app.permissionSettings.scopes.sandbox ? nil : true,
                              queue: client.hasQueue ? queueItems(of: session) : nil)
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
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        let blocks = session.log.blocks
        guard let index = blocks.firstIndex(where: { $0.id == before }) else { return .refused("No such block.") }
        let start = max(0, index - max(0, count))
        return .blocks(blocks[start..<index].map { remoteBlock($0, in: session) }, hasMoreBefore: start > 0)
    }

    /// The saved picture of a tool block, as a phone-sized JPEG. Only a v4 phone gets one.
    private func toolPicture(_ client: Client, _ blockID: String) async -> RemoteReply {
        guard client.isPhone, client.hasToolPictures else { return .refused("Not supported.") }
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        guard let file = pictureFile(session, blockID) else { return .refused(Self.pictureGone) }
        let url = app.snapshotStore.url(chatID: session.id, file: file)
        let jpeg = await Task.detached(priority: .userInitiated) { PhonePicture.jpeg(at: url) }.value
        guard let jpeg else { return .refused(Self.pictureGone) }
        return .picture(blockID: blockID, jpeg: jpeg)
    }

    /// Hides or shows a tool block's picture; followers learn of it from the journal's `blockChanged`.
    private func setPictureHidden(_ client: Client, _ blockID: String, _ hidden: Bool) -> RemoteReply {
        guard client.isPhone, client.hasToolPictures else { return .refused("Not supported.") }
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        guard pictureFile(session, blockID) != nil else { return .refused(Self.pictureGone) }
        session.setPictureHidden(blockID, hidden: hidden)
        return .ok
    }

    private func pictureFile(_ session: ChatSession, _ blockID: String) -> String? {
        guard let block = session.log.blocks.first(where: { $0.id == blockID }), case .tool(_, let record) = block else { return nil }
        return record.snapshotFile
    }

    static let pictureGone = "That picture is gone."

    private func fullBlock(_ client: Client, blockID: String) -> RemoteReply {
        guard let session = session(of: client) else { return .refused("No chat is open.") }
        guard let block = session.log.blocks.first(where: { $0.id == blockID }) else { return .refused("No such block.") }
        return .blocks([remoteBlock(block, in: session, clipped: false)], hasMoreBefore: false)
    }

    // MARK: - App-wide changes

    /// The terminals that sent `attach` (a phone's attach is its own).
    private var attachedClients: [Client] { clients.values.filter { $0.attached && !$0.isPhone } }
    /// The attached terminals that follow the open chat now (not waiting to attach again after a switch).
    private var followingClients: [Client] { clients.values.filter { $0.feed != nil && !$0.isPhone } }
    private var phoneClients: [Client] { clients.values.filter { $0.isPhone } }

    /// App state is watched while a terminal is attached or any phone is connected.
    private var isWatching: Bool { !attachedClients.isEmpty || clients.values.contains { $0.isPhone } }

    private func updateObservation() {
        if !isWatching { observing = false }
    }

    /// Watches again with the chats the phones follow now.
    private func rearm() {
        guard observing else { return }
        observationGeneration += 1
        arm()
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
        lastQueue = session.map(queueItems(of:)) ?? []
        lastCard = session?.cardState.current ?? TaskCard()
        lastLoad = loadLine
        lastChatsRevision = app.chatsRevision
        lastSaveFailed = app.saveFailedChatIDs
        lastRunning = app.runningChatIDs
        lastAwaiting = app.awaitingApprovalChatIDs
    }

    private func arm() {
        withObservationTracking {
            _ = app.current
            _ = app.chatsRevision
            _ = app.loadState
            _ = app.saveFailedChatIDs
            _ = app.runningChatIDs
            _ = app.awaitingApprovalChatIDs
            _ = app.currentModel
            for feed in phoneFeeds {
                _ = feed.session.agent
                _ = feed.session.isGenerating
                _ = feed.session.isStopping
                _ = feed.session.isCompacting
                _ = feed.session.compactionProgress
                _ = feed.session.thinking
                _ = feed.session.contextPercent
                _ = feed.session.replySpeed
                _ = feed.session.pausedNoticeID
                _ = feed.session.queue
                _ = feed.session.cardState
            }
            if let session = app.current {
                _ = session.agent
                _ = session.isGenerating
                _ = session.isStopping
                _ = session.isCompacting
                _ = session.compactionProgress
                _ = session.thinking
                _ = session.contextPercent
                _ = session.replySpeed
                _ = session.pausedNoticeID
                _ = session.queue
                _ = session.cardState
            }
        } onChange: { [weak self, generation = observationGeneration] in
            Task { @MainActor in self?.observedStateChanged(generation) }
        }
    }

    /// The registration fired (once): send what changed, then watch again while a client is still attached.
    private func observedStateChanged(_ generation: Int) {
        guard generation == observationGeneration else { return }
        guard observing, isWatching else {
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
            lastQueue = session.map(queueItems(of:)) ?? []
            lastCard = session?.cardState.current ?? TaskCard()
            // The clients' journals follow the window's chat only when they attach again (the snapshot comes with it).
            if let session {
                let event = RemoteEvent.chatSwitched(chatID: session.id, title: session.shownTitle)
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
            let queue = queueItems(of: session)
            if queue != lastQueue {
                lastQueue = queue
                post(.queueChanged(queue), to: followingClients)
            }
            let card = session.cardState.current
            if card != lastCard {
                lastCard = card
                post(.cardChanged(card), to: followingClients)
            }
        }
        let phones = phoneClients
        // A phone whose chat was deleted stops following it.
        for client in phones { _ = ownChat(client) }
        let load = loadLine
        if load != lastLoad {
            lastLoad = load
            post(.loadChanged(load), to: attachedClients + phones)
        }
        // The revision counts saves, deletes and renames whatever the sidebar's search shows.
        let listChanged = app.chatsRevision != lastChatsRevision || app.saveFailedChatIDs != lastSaveFailed
        let runStateChanged = app.runningChatIDs != lastRunning || app.awaitingApprovalChatIDs != lastAwaiting
        lastChatsRevision = app.chatsRevision
        lastSaveFailed = app.saveFailedChatIDs
        lastRunning = app.runningChatIDs
        lastAwaiting = app.awaitingApprovalChatIDs
        if listChanged { post(.chatListChanged, to: attachedClients) }
        if listChanged || runStateChanged { post(.chatListChanged, to: phones) }
        publishPhoneFeedChanges(phones)
    }

    /// The feeds the phones follow, each once.
    private var phoneFeeds: [ChatFeed] {
        var seen: [ChatFeed] = []
        for client in clients.values where client.isPhone {
            if let feed = client.feed, !seen.contains(where: { $0 === feed }) { seen.append(feed) }
        }
        return seen
    }

    /// Flag and card changes of the chats the phones follow, to the phones following each.
    private func publishPhoneFeedChanges(_ phones: [Client]) {
        for feed in phoneFeeds {
            let followers = phones.filter { $0.feed === feed }
            let flags = flags(of: feed.session)
            if flags != feed.phoneFlags {
                feed.phoneFlags = flags
                post(.flagsChanged(flags), to: followers)
            }
            let queue = queueItems(of: feed.session)
            if queue != feed.phoneQueue {
                feed.phoneQueue = queue
                post(.queueChanged(queue), to: followers.filter(\.hasQueue))
            }
            let card = feed.session.cardState.current
            if card != feed.phoneCard {
                feed.phoneCard = card
                post(.cardChanged(card), to: followers)
            }
        }
    }
}

private extension RemoteRequest {
    /// Requests only a phone sends (after `pair` or `helloPhone`).
    var isPhoneOnly: Bool {
        switch self {
        case .pair, .helloPhone, .toolPicture, .setPictureHidden, .registerPush, .foreground, .sendImages, .stopChat, .switchModel, .forgetThisPhone: true
        default: false
        }
    }
}
