import Foundation
import Observation

/// The one first-in, first-out line for the engine, which runs one generate at a time. Chats and (later) API requests wait
/// here. Waiters are resumed by continuation, never by polling.
@MainActor @Observable
final class EngineTurnLine {
    struct Holder: Equatable, Sendable {
        let id: UUID
        let label: String
        let isChat: Bool
    }

    private(set) var current: Holder?
    private(set) var waiting: [Holder] = []
    @ObservationIgnored private var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// One token per queued take. A late cancel hop carries its take's token, so it cannot remove a later take of the same id.
    @ObservationIgnored private var tokens: [UUID: UUID] = [:]

    /// Waiting requests that are not chats.
    var waitingAPICount: Int { waiting.filter { !$0.isChat }.count }

    /// True once the holder has the turn; false when it was withdrawn first. `atFront` goes ahead of everyone waiting.
    func take(_ holder: Holder, atFront: Bool = false) async -> Bool {
        if current?.id == holder.id { return true }
        if Task.isCancelled { return false }
        if current == nil, waiting.isEmpty {
            current = holder
            return true
        }
        guard !waiting.contains(where: { $0.id == holder.id }) else { return false }
        if atFront { waiting.insert(holder, at: 0) } else { waiting.append(holder) }
        let id = holder.id
        let token = UUID()
        tokens[id] = token
        // A cancelled task waiting here leaves the line and gets false.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuations[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.withdrawWaiter(id, token: token) }
        }
    }

    /// Removes a waiter (its `take` returns false), or releases the turn when it holds it. Does nothing for an unknown id.
    func withdraw(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index)
            tokens[id] = nil
            continuations.removeValue(forKey: id)?.resume(returning: false)
        } else {
            release(id)
        }
    }

    /// Removes a still-queued waiter of that take. Never releases: a turn granted before the cancel arrived stays granted.
    private func withdrawWaiter(_ id: UUID, token: UUID) {
        guard tokens[id] == token, let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index)
        tokens[id] = nil
        continuations.removeValue(forKey: id)?.resume(returning: false)
    }

    /// Gives the turn up and hands it to the next waiter. Does nothing when the id does not hold it.
    func release(_ id: UUID) {
        guard current?.id == id else { return }
        current = nil
        guard !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        current = next
        tokens[next.id] = nil
        continuations.removeValue(forKey: next.id)?.resume(returning: true)
    }
}
