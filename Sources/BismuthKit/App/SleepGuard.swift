import Foundation
import IOKit.pwr_mgt

/// Takes and drops a "do not idle-sleep" power assertion.
protocol SleepAssertionBackend {
    func acquire(reason: String) -> UInt32?
    func release(_ id: UInt32)
}

/// The real assertion: prevents idle system sleep (the display may still sleep).
struct IOKitSleepBackend: SleepAssertionBackend {
    func acquire(reason: String) -> UInt32? {
        var id = IOPMAssertionID(0)
        let status = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
        return status == kIOReturnSuccess ? id : nil
    }

    func release(_ id: UInt32) { IOPMAssertionRelease(IOPMAssertionID(id)) }
}

/// Keeps the Mac awake while any chat runs a model, so a chat carried on from a phone is not cut off by idle sleep.
/// One assertion serves every chat. When every running chat has only been waiting for tool approval for `approvalCap`,
/// the assertion is dropped; any run moving again takes it back.
@MainActor
final class SleepGuard {
    static let reason = "Bismuth is running a model"

    private let backend: SleepAssertionBackend
    private let approvalCap: Duration
    private let clock: any Clock<Duration>
    private var runs = 0
    private var waits = 0
    private var capped = false
    private var assertion: UInt32?
    private var capTimer: Task<Void, Never>?

    init(backend: SleepAssertionBackend = IOKitSleepBackend(), approvalCap: Duration = .seconds(7200),
         clock: any Clock<Duration> = ContinuousClock()) {
        self.backend = backend
        self.approvalCap = approvalCap
        self.clock = clock
    }

    var isHeld: Bool { assertion != nil }

    func runStarted() { runs += 1; update(moved: true) }
    func runEnded() { runs = max(0, runs - 1); waits = min(waits, runs); update(moved: true) }
    func approvalWaitStarted() { waits += 1; update(moved: false) }
    func approvalWaitEnded() { waits = max(0, waits - 1); update(moved: true) }

    /// `moved`: something other than a new wait happened, so the cap starts over.
    private func update(moved: Bool) {
        let allWaiting = runs > 0 && waits >= runs
        if moved || !allWaiting { capped = false }
        if allWaiting, !capped {
            if capTimer == nil || moved { startCapTimer() }
        } else {
            capTimer?.cancel()
            capTimer = nil
        }
        let wanted = runs > 0 && !capped
        if wanted, assertion == nil {
            assertion = backend.acquire(reason: Self.reason)
        } else if !wanted, let id = assertion {
            backend.release(id)
            assertion = nil
        }
    }

    private func startCapTimer() {
        capTimer?.cancel()
        let cap = approvalCap, clock = clock
        capTimer = Task { [weak self] in
            do { try await clock.sleep(for: cap) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.capExpired()
        }
    }

    private func capExpired() {
        capTimer = nil
        guard runs > 0, waits >= runs else { return }
        capped = true
        update(moved: false)
    }
}
