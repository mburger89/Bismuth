import BismuthCore
import Foundation

/// Where a queued message stands.
public enum QueueState: Equatable, Sendable {
    case queued
    /// Chosen to steer the running reply; `order` counts up with each steer.
    case steering(order: Int)
    /// A send has taken it and will confirm or release it.
    case taken(by: SessionHolder, label: String)
}

/// What `submit` did with a message.
public enum SubmitOutcome: Equatable, Sendable {
    /// Sent now (alone, or with the queue before it).
    case sent
    /// Put in the queue behind the running reply, under this id.
    case queued(String)
    case refused(String)
}

/// What `steerQueued` did with a message.
public enum SteerOutcome: Equatable, Sendable {
    /// Marked to steer the running reply.
    case steering
    /// No reply was running, so the queue was sent.
    case sentQueue
    /// The message is not in the queue (any more).
    case gone
    case refused(String)
}

public struct QueuedMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    public var images: [ImageAttachment]
    public var state: QueueState
    /// Who queued it.
    public let holder: SessionHolder
}

/// The messages waiting behind a running reply. A plain value; the session owns it.
public struct MessageQueue: Equatable, Sendable {
    public private(set) var items: [QueuedMessage] = []
    private var idCounter = 0
    private var steerCounter = 0

    public init() {}

    public var isEmpty: Bool { items.isEmpty }

    public var hasSteering: Bool {
        items.contains { if case .steering = $0.state { true } else { false } }
    }

    private func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }

    private static func isSendable(_ item: QueuedMessage) -> Bool {
        if case .taken = item.state { false } else { true }
    }

    /// Adds a message at the end; returns its id ("q1", "q2", ... unless the caller gives one).
    @discardableResult
    public mutating func add(text: String, images: [ImageAttachment], holder: SessionHolder, id given: String? = nil) -> String {
        idCounter += 1
        let id = given ?? "q\(idCounter)"
        items.append(QueuedMessage(id: id, text: text, images: images, state: .queued, holder: holder))
        return id
    }

    /// Removes a message; nil when it is missing or taken (only the taker can confirm a taken one).
    public mutating func remove(_ id: String) -> QueuedMessage? {
        guard let i = index(of: id), Self.isSendable(items[i]) else { return nil }
        return items.remove(at: i)
    }

    /// Marks a queued message to steer the running reply; false unless it is queued.
    public mutating func markSteering(_ id: String) -> Bool {
        guard let i = index(of: id), items[i].state == .queued else { return false }
        steerCounter += 1
        items[i].state = .steering(order: steerCounter)
        return true
    }

    /// Puts a steering message back to waiting, where it stands; does nothing for any other.
    public mutating func unmarkSteering(_ id: String) {
        guard let i = index(of: id), case .steering = items[i].state else { return }
        items[i].state = .queued
    }

    private static func steerOrder(_ item: QueuedMessage) -> Int? {
        if case .steering(let order) = item.state { order } else { nil }
    }

    /// Removes the steering messages and returns them in steer order.
    public mutating func takeSteers() -> [QueuedMessage] {
        let ordered = items.compactMap { item in Self.steerOrder(item).map { (item: item, order: $0) } }
        let steers = ordered.sorted { $0.order < $1.order }.map(\.item)
        let remaining = items.filter { Self.steerOrder($0) == nil }
        items = remaining
        return steers
    }

    /// Puts the steering messages back as queued, at the front, in steer order.
    public mutating func returnSteersToFront() {
        var steers = takeSteers()
        for i in steers.indices { steers[i].state = .queued }
        items.insert(contentsOf: steers, at: 0)
    }

    /// Marks a queued or steering message as taken by a send; nil otherwise.
    public mutating func markTaken(_ id: String, by holder: SessionHolder, label: String) -> QueuedMessage? {
        guard let i = index(of: id), Self.isSendable(items[i]) else { return nil }
        items[i].state = .taken(by: holder, label: label)
        return items[i]
    }

    /// Removes a taken message once its send is done; only the taker can.
    public mutating func confirmTaken(_ id: String, by holder: SessionHolder) -> QueuedMessage? {
        guard let i = index(of: id), case .taken(let taker, _) = items[i].state, taker == holder else { return nil }
        return items.remove(at: i)
    }

    /// Puts everything the holder took back to queued, in the same place.
    public mutating func releaseTaken(by holder: SessionHolder) {
        for i in items.indices {
            if case .taken(let taker, _) = items[i].state, taker == holder { items[i].state = .queued }
        }
    }

    /// Removes and returns the messages to send next, from the front, skipping taken ones. The first sendable message always
    /// goes, even if it alone is over the limits; the next ones join only while the images stay within `maxImages` and `fits`.
    public mutating func nextBatch(maxImages: Int, fits: ([ImageAttachment]) -> Bool) -> [QueuedMessage] {
        var batch: [QueuedMessage] = []
        var images: [ImageAttachment] = []
        var taken: [String] = []
        for item in items where Self.isSendable(item) {
            let joined = images + item.images
            if !batch.isEmpty, joined.count > maxImages || !fits(joined) { break }
            batch.append(item)
            images = joined
            taken.append(item.id)
        }
        items.removeAll { taken.contains($0.id) }
        return batch
    }

    /// Puts a batch back at the front as queued, in its order.
    public mutating func restoreToFront(_ batch: [QueuedMessage]) {
        var restored = batch
        for i in restored.indices { restored[i].state = .queued }
        items.insert(contentsOf: restored, at: 0)
    }

    /// One message from several: non-empty texts joined by a blank line, images in order.
    public static func join(_ messages: [QueuedMessage]) -> (text: String, images: [ImageAttachment]) {
        (messages.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"), messages.flatMap(\.images))
    }
}
