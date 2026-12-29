import Foundation

/// Who keeps a chat's live session open: the window, or one phone connection.
public enum SessionHolder: Hashable, Sendable {
    case window
    case connection(Int)
}

/// How a chat shows in a list.
enum ChatRowState: Equatable, Sendable {
    case idle
    case running
    /// Running, but another chat or an API client has the engine; the name of it when known.
    case waiting(for: String?)
    case awaitingApproval

    init(_ id: UUID, running: Set<UUID>, awaitingApproval: Set<UUID>) {
        self = awaitingApproval.contains(id) ? .awaitingApproval : (running.contains(id) ? .running : .idle)
    }
}

/// The live `ChatSession`s, one per chat, and who holds each open. A chat open in two places is one session. The app drops a
/// session once nobody holds it and it is not generating.
@MainActor
final class SessionRegistry {
    private var live: [UUID: ChatSession] = [:]
    private var holders: [UUID: Set<SessionHolder>] = [:]

    var sessions: [ChatSession] { Array(live.values) }
    var ids: Set<UUID> { Set(live.keys) }

    func session(_ id: UUID) -> ChatSession? { live[id] }

    func isHeld(_ id: UUID) -> Bool { !(holders[id]?.isEmpty ?? true) }

    /// Adds `session` (or keeps the one already live under its id) for `holder`.
    func add(_ session: ChatSession, heldBy holder: SessionHolder) {
        live[session.id] = live[session.id] ?? session
        holders[session.id, default: []].insert(holder)
    }

    func hold(_ id: UUID, by holder: SessionHolder) -> ChatSession? {
        guard let session = live[id] else { return nil }
        holders[id, default: []].insert(holder)
        return session
    }

    /// Takes `holder` off the chat. Returns the session when it was live.
    func release(_ id: UUID, by holder: SessionHolder) -> ChatSession? {
        holders[id]?.remove(holder)
        if holders[id]?.isEmpty == true { holders[id] = nil }
        return live[id]
    }

    /// Chats `holder` holds, each now released.
    func releaseAll(heldBy holder: SessionHolder) -> [UUID] {
        let held = holders.filter { $0.value.contains(holder) }.map(\.key)
        for id in held { _ = release(id, by: holder) }
        return held
    }

    func remove(_ id: UUID) {
        live[id] = nil
        holders[id] = nil
    }
}
