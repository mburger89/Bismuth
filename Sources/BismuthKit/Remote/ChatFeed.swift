import BismuthCore
import Foundation

/// The connections that receive one feed's events, and the sequence number each started after (a batch drained before a
/// client attached is already in that client's snapshot). Read by the encoder task, changed on the main actor.
final class FeedSubscribers: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Int: (connection: Connection, after: Int)] = [:]

    func add(_ id: Int, _ connection: Connection, after: Int) { lock.withLock { entries[id] = (connection, after) } }
    func remove(_ id: Int) { lock.withLock { _ = entries.removeValue(forKey: id) } }
    func snapshot() -> [(id: Int, connection: Connection, after: Int)] {
        lock.withLock { entries.map { (id: $0.key, connection: $0.value.connection, after: $0.value.after) } }
    }
}

/// Turns a journal's changes into the events the terminal applies. Runs on the encoder task, so its state is local.
struct FeedTranslator {
    /// Tool blocks already announced as waiting for approval, so a later update of the same block does not announce again.
    private var announced: Set<String> = []

    mutating func events(from changes: [LogChange], steered: Set<String> = []) -> [RemoteEvent] {
        func remote(_ block: ChatBlock) -> RemoteBlock {
            var out = RemoteBlock.clipped(StoredBlock(block))
            if steered.contains(block.id) { out.steered = true }
            return out
        }
        var out: [RemoteEvent] = []
        // Consecutive text for one block becomes one event, built without re-copying the text per piece.
        var pending: (id: String, text: String)?
        func flush() {
            if let pending { out.append(.textAppended(blockID: pending.id, text: pending.text)) }
            pending = nil
        }
        for change in changes {
            if case .text(let id, let appended) = change {
                if pending?.id == id { pending?.text += appended } else { flush(); pending = (id, appended) }
                continue
            }
            flush()
            switch change {
            case .appended(let block):
                out.append(.blockAppended(remote(block)))
                announce(block, into: &out)
            case .updated(let block):
                out.append(.blockChanged(remote(block)))
                announce(block, into: &out)
            case .truncated(let after):
                announced = []
                out.append(.blocksTruncated(after: after))
            case .removed(let id):
                announced.remove(id)
                out.append(.blockRemoved(id))
            case .text:
                break
            }
        }
        flush()
        return out
    }

    private mutating func announce(_ block: ChatBlock, into out: inout [RemoteEvent]) {
        guard case .tool(let id, let record) = block else { return }
        if record.status == .awaitingApproval {
            if announced.insert(id).inserted {
                out.append(.approvalNeeded(blockID: id, tool: record.call.name, arguments: Self.oneLine(record.call.arguments)))
            }
        } else {
            announced.remove(id)
        }
    }

    /// A call's arguments as one string: the command for a shell call, else `name=value` pairs. Never cut: the
    /// user approves exactly this, so the terminal gets all of it and wraps it.
    static func oneLine(_ arguments: [String: JSONValue]) -> String {
        func text(_ value: JSONValue) -> String {
            switch value {
            case .string(let s): s
            case .number(let n): n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
            case .bool(let b): String(b)
            case .null: "null"
            case .array, .object:
                (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
        }
        let joined: String
        if arguments.count == 1, let only = arguments["command"] {
            joined = text(only)
        } else {
            joined = arguments.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" }.joined(separator: " ")
        }
        return joined
    }
}

/// Where one client's events go, named explicitly so the pump never reads main-actor state.
struct EventTarget: Sendable {
    var clientID: Int
    var connection: Connection
}

/// Everything that goes to the terminals after the main actor has decided it, in the order it was decided.
enum PumpItem: Sendable {
    /// A feed's drained journal for its subscribers whose `after` is below `sequence`.
    case changes(feed: Int, subscribers: FeedSubscribers, sequence: Int, [LogChange], steered: Set<String> = [])
    /// Events for named clients (flags, card, chat switch, load, chat list).
    case events([RemoteEvent], to: [EventTarget])
    /// A reply to one client's request, in line with the events so it never overtakes one decided before it.
    case reply(id: Int, RemoteReply, to: EventTarget)
    /// A feed has ended: its translator state goes.
    case forget(feed: Int)
}

/// The one ordered path to the terminals. A single task translates, encodes and writes the items in the order they were
/// yielded, so block events, flag events and `chatSwitched` reach a client in the order the main actor produced them.
/// Translating and encoding run off the main actor.
final class EventPump: @unchecked Sendable {
    private let continuation: AsyncStream<PumpItem>.Continuation
    private let task: Task<Void, Never>

    /// `onGone` is told (from the pump's task) about a client whose connection refused a line.
    init(onGone: @escaping @Sendable (Int) -> Void) {
        let (stream, continuation) = AsyncStream<PumpItem>.makeStream()
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            var translators: [Int: FeedTranslator] = [:]
            func lines(_ events: [RemoteEvent]) -> [Data] {
                events.compactMap { event in (try? ServerMessage.event(event).encodedLine()).map { Data($0.dropLast()) } }
            }
            for await item in stream {
                switch item {
                case .changes(let feed, let subscribers, let sequence, let changes, let steered):
                    let events = translators[feed, default: FeedTranslator()].events(from: changes, steered: steered)
                    let encoded = lines(events)
                    guard !encoded.isEmpty else { continue }
                    for target in subscribers.snapshot() where sequence > target.after {
                        for line in encoded where !target.connection.send(line) {
                            subscribers.remove(target.id)
                            onGone(target.id)
                            break
                        }
                    }
                case .events(let events, let targets):
                    let encoded = lines(events)
                    for target in targets {
                        for line in encoded where !target.connection.send(line) {
                            onGone(target.clientID)
                            break
                        }
                    }
                case .reply(let id, let body, let target):
                    guard let line = try? ServerMessage.reply(id: id, body).encodedLine() else { continue }
                    if !target.connection.send(Data(line.dropLast())) { onGone(target.clientID) }
                case .forget(let feed):
                    translators[feed] = nil
                }
            }
        }
    }

    func yield(_ item: PumpItem) { continuation.yield(item) }
    func finish() { continuation.finish() }
}

/// One open chat's connection to the terminals attached to it, shared by every client attached to that session.
/// Attaching turns the session's journal on; the last detach turns it off. A change schedules one drain per main-actor
/// turn; the drained changes go to the pump.
@MainActor
final class ChatFeed {
    private static var nextID = 0

    let session: ChatSession
    /// What the phones following this feed were last told, so `flagsChanged` and `cardChanged` go out only on a change.
    var phoneFlags: RemoteFlags?
    var phoneCard: TaskCard?
    var phoneQueue: [RemoteQueueItem]?
    private let id: Int
    private let subscribers = FeedSubscribers()
    private let pump: EventPump
    private var clientIDs: Set<Int> = []
    private var sequence = 0
    private var dirty = false
    private var drainScheduled = false
    private var draining = false

    init(session: ChatSession, pump: EventPump) {
        self.session = session
        self.pump = pump
        Self.nextID += 1
        id = Self.nextID
        session.log.journaling = true
        session.onLogChange = { [weak self] in self?.logChanged() }
    }

    var isEmpty: Bool { clientIDs.isEmpty }

    /// Starts sending this feed's events to `connection`. Call in the same main-actor turn that builds its snapshot: what
    /// is journaled so far is flushed to the other clients first, and this client gets only what comes after.
    func add(clientID: Int, connection: Connection) {
        drain()
        subscribers.add(clientID, connection, after: sequence)
        clientIDs.insert(clientID)
    }

    func remove(clientID: Int) {
        subscribers.remove(clientID)
        clientIDs.remove(clientID)
    }

    /// Turns the journal off (which clears it) and lets the pump forget this feed.
    func shutDown() {
        session.onLogChange = nil
        session.log.journaling = false
        pump.yield(.forget(feed: id))
        clientIDs = []
        dirty = false
    }

    /// Hands every journaled change to the pump now. Anything yielded after this is written after those changes.
    func drain() {
        guard dirty, session.log.journaling else { return }
        dirty = false
        // Draining writes the log, which calls `onLogChange` again; that call is not a change.
        draining = true
        let changes = session.log.drainChanges()
        draining = false
        guard !changes.isEmpty else { return }
        sequence += 1
        pump.yield(.changes(feed: id, subscribers: subscribers, sequence: sequence, changes, steered: session.log.steeredUserIDs))
    }

    private func logChanged() {
        guard !draining else { return }
        dirty = true
        guard !drainScheduled else { return }
        drainScheduled = true
        Task { @MainActor [weak self] in
            self?.drainScheduled = false
            self?.drain()
        }
    }
}
