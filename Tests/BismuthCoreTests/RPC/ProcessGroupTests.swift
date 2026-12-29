// Copied from Alloy Tests/AlloyRPCTests/ProcessGroupTests.swift at ff5563e
@testable import BismuthCore
import Foundation
import Testing

@Suite struct ProcessGroupTests {
    private func launch(_ script: String, group: Bool) throws -> ServerProcess {
        try ServerProcess(executable: "/bin/sh", arguments: ["-c", script],
                          environment: ["PATH": "/usr/bin:/bin"],
                          currentDirectory: URL(fileURLWithPath: NSTemporaryDirectory()), processGroup: group)
    }

    /// A stop from a cancelled task (a start cut off by a disable) still sleeps between checks instead of spinning.
    @Test func exitWaitSleepsWhenCancelled() async {
        let checks = CallCounter()
        let waited = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let started = ContinuousClock.now
            _ = await ServerProcess.poll(upTo: .milliseconds(300)) { checks.increment(); return false }
            return ContinuousClock.now - started
        }
        let elapsed = await waited.value
        #expect(elapsed >= .milliseconds(250))
        #expect(checks.value < 100, "\(checks.value) checks in 300 ms: the wait spins")
    }

    @Test func groupLeaderHasItsOwnGroup() async throws {
        let p = try launch("sleep 600", group: true)
        defer { kill(p.processIdentifier, SIGKILL) }
        #expect(getpgid(p.processIdentifier) == p.processIdentifier)
        #expect(p.processGroupID == p.processIdentifier)
        await p.stop(grace: .seconds(2))
    }

    /// Foundation's `Process` already puts a child in a group of its own on macOS, so the observable difference of the
    /// default path is that `ServerProcess` reports no group and signals only the pid.
    @Test func defaultSpawnReportsNoGroup() async throws {
        let p = try launch("sleep 600", group: false)
        defer { kill(p.processIdentifier, SIGKILL) }
        #expect(p.processGroupID == nil)
        #expect(p.isRunning)
        await p.stop(grace: .seconds(2))
    }

    @Test func stopKillsTheWholeGroup() async throws {
        let p = try launch("sleep 600 & echo $!; wait", group: true)
        defer { kill(p.processIdentifier, SIGKILL) }
        var text = ""
        for await chunk in p.incoming {
            text += String(decoding: chunk, as: UTF8.self)
            if text.contains("\n") { break }
        }
        let child = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(child, 0) == 0)
        await p.stop(grace: .seconds(2))
        let gone = await waitUntil(.seconds(3)) { kill(child, 0) == -1 && errno == ESRCH }
        if !gone { kill(child, SIGKILL) }
        #expect(gone)
    }

    /// What this process ignores or blocks must not reach a child: it would outlive a stop's whole grace. Both launches,
    /// and each signal that matters. The dispositions are process-wide, so they are put back as soon as the child is there.
    @Test(arguments: [true, false])
    func aChildStartsWithDefaultSignals(group: Bool) async throws {
        for number in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE] {
            var blocked = sigset_t(), before = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, number)
            let child: ServerProcess
            do {
                let disposition = signal(number, SIG_IGN)
                // The mask is this thread's, and there is no suspension until it is back.
                pthread_sigmask(SIG_BLOCK, &blocked, &before)
                defer {
                    pthread_sigmask(SIG_SETMASK, &before, nil)
                    signal(number, disposition)
                }
                child = try ServerProcess(executable: "/bin/sleep", arguments: ["600"], environment: [:],
                                          currentDirectory: URL(fileURLWithPath: NSTemporaryDirectory()), processGroup: group)
            }
            defer { kill(child.processIdentifier, SIGKILL) }
            kill(child.processIdentifier, number)
            let ended = await waitUntil(.seconds(10)) { !child.isRunning }
            #expect(ended, "signal \(number)")
        }
    }

    @Test func ignoringSigtermIsKilledAfterGrace() async throws {
        let p = try launch("trap '' TERM; sleep 600", group: true)
        defer { kill(-p.processIdentifier, SIGKILL) }
        // Let the shell install its trap before the first signal.
        try await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock()
        let start = clock.now
        await p.stop(grace: .seconds(2))
        let took = clock.now - start
        #expect(took >= .seconds(2))
        #expect(took < .seconds(4))
        #expect(!p.isRunning)
    }
}
