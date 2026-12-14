// Minimal helper copied from Alloy Sources/AlloyLSPTestSupport/FakeServer.swift at ff5563e
import Foundation

/// Polls `condition` every 20 ms until it holds or `timeout` passes; returns its last answer. The condition runs on the
/// caller's actor, so a main-actor test can read main-actor state in it.
func waitUntil(_ timeout: Duration = .seconds(10), isolation: isolated (any Actor)? = #isolation,
                      _ condition: () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
