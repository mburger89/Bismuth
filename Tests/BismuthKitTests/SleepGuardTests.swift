import Foundation
import Testing
@testable import BismuthKit

/// Counts assertions instead of touching IOKit.
final class FakeSleepBackend: SleepAssertionBackend, @unchecked Sendable {
    private(set) var acquired = 0
    private(set) var released = 0
    private(set) var reasons: [String] = []
    var held: Int { acquired - released }
    func acquire(reason: String) -> UInt32? { acquired += 1; reasons.append(reason); return UInt32(acquired) }
    func release(_ id: UInt32) { released += 1 }
}

/// A clock the test moves by hand.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [(deadline: Instant, continuation: CheckedContinuation<Void, Error>, id: Int)] = []
    private var nextID = 0
    var minimumResolution: Duration { .nanoseconds(1) }
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    var now: Instant { lock.withLock { current } }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = lock.withLock { nextID += 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let ready: Bool = lock.withLock {
                    if deadline <= current { return true }
                    sleepers.append((deadline, c, id))
                    return false
                }
                if ready { c.resume() }
            }
        } onCancel: {
            let hit = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: i).continuation
            }
            hit?.resume(throwing: CancellationError())
        }
    }
    func advance(by d: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            current = current.advanced(by: d)
            let fired = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return fired.map(\.continuation)
        }
        due.forEach { $0.resume() }
    }
}

@MainActor
struct SleepGuardTests {
    private func make() -> (SleepGuard, FakeSleepBackend, ManualClock) {
        let backend = FakeSleepBackend(), clock = ManualClock()
        return (SleepGuard(backend: backend, approvalCap: .seconds(7200), clock: clock), backend, clock)
    }

    /// Lets the cap timer task reach (or leave) its sleep.
    private func settle(_ clock: ManualClock, sleepers: Int) async {
        for _ in 0..<200 where clock.sleeperCount != sleepers { await Task.yield() }
    }

    @Test func heldDuringRun() {
        let (guardian, backend, _) = make()
        #expect(!guardian.isHeld)
        guardian.runStarted()
        #expect(guardian.isHeld)
        #expect(backend.reasons == ["Bismuth is running a model"])
    }

    @Test func releasedAfterRunEnds() {
        let (guardian, backend, _) = make()
        guardian.runStarted()
        guardian.runEnded()
        #expect(!guardian.isHeld)
        #expect(backend.held == 0)
    }

    @Test func releasedOnStop() {
        // Stop ends the run through the same runEnded call; a stop while waiting also ends the wait first.
        let (guardian, backend, _) = make()
        guardian.runStarted()
        guardian.approvalWaitStarted()
        guardian.approvalWaitEnded()
        guardian.runEnded()
        #expect(!guardian.isHeld)
        #expect(backend.held == 0)
    }

    @Test func oneAssertionForTwoRuns() {
        let (guardian, backend, _) = make()
        guardian.runStarted()
        guardian.runStarted()
        #expect(backend.acquired == 1)
        guardian.runEnded()
        #expect(guardian.isHeld)
        guardian.runEnded()
        #expect(!guardian.isHeld)
        #expect(backend.acquired == 1 && backend.released == 1)
    }

    @Test func approvalWaitHeldUntilCap() async {
        let (guardian, backend, clock) = make()
        guardian.runStarted()
        guardian.approvalWaitStarted()
        await settle(clock, sleepers: 1)
        clock.advance(by: .seconds(7140))
        await Task.yield()
        #expect(guardian.isHeld)
        clock.advance(by: .seconds(60))
        for _ in 0..<200 where guardian.isHeld { await Task.yield() }
        #expect(!guardian.isHeld)
        guardian.approvalWaitEnded()
        #expect(guardian.isHeld)
        #expect(backend.acquired == 2)
        guardian.runEnded()
        #expect(backend.held == 0)
    }

    @Test func aRunStillMovingKeepsTheCapFromApplying() async {
        let (guardian, _, clock) = make()
        guardian.runStarted()
        guardian.runStarted()
        guardian.approvalWaitStarted()
        await Task.yield()
        #expect(clock.sleeperCount == 0)
        clock.advance(by: .seconds(8000))
        await Task.yield()
        #expect(guardian.isHeld)
    }

    @Test func aNewRunAfterTheCapTakesTheAssertionBack() async {
        let (guardian, _, clock) = make()
        guardian.runStarted()
        guardian.approvalWaitStarted()
        await settle(clock, sleepers: 1)
        clock.advance(by: .seconds(7200))
        for _ in 0..<200 where guardian.isHeld { await Task.yield() }
        #expect(!guardian.isHeld)
        guardian.runStarted()
        #expect(guardian.isHeld)
    }
}
