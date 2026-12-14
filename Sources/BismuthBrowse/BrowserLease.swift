import Foundation

/// Proof that its holder has the browser. Hand it back to `BrowserLease.release`.
public struct LeaseToken: Sendable, Equatable {
    public let id = UUID()
    public let chatID: UUID
}

/// Lets one chat at a time use the shared browser. Callers are served first come, first served, and a caller that is
/// cancelled while it waits leaves the queue and is never handed the lease.
public actor BrowserLease {
    private struct Waiter {
        let id: UUID
        let chatID: UUID
        let continuation: CheckedContinuation<LeaseToken, Error>
    }

    private var holder: LeaseToken?
    private var waiters: [Waiter] = []

    public init() {}

    /// Takes the lease, waiting for it if another caller holds it. `onWait` is called at most once, and only when the
    /// caller has to queue.
    public func acquire(chatID: UUID, onWait: @Sendable () -> Void) async throws -> LeaseToken {
        try Task.checkCancellation()
        if holder == nil {
            let token = LeaseToken(chatID: chatID)
            holder = token
            return token
        }
        onWait()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, chatID: chatID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Gives the lease back; the longest waiting caller gets it next.
    public func release(_ token: LeaseToken) {
        guard holder == token else { return }
        if waiters.isEmpty {
            holder = nil
            return
        }
        let next = waiters.removeFirst()
        let nextToken = LeaseToken(chatID: next.chatID)
        holder = nextToken
        next.continuation.resume(returning: nextToken)
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}
