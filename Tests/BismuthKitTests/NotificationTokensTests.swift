@testable import BismuthKit
import Foundation
import os
import Testing

@MainActor
struct NotificationTokensTests {
    @Test func observersGoWithTheirOwner() {
        let center = NotificationCenter()
        let name = Notification.Name("NotificationTokensTests")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var tokens: NotificationTokens? = NotificationTokens(center: center)
        tokens?.observe(name) { _ in calls.withLock { $0 += 1 } }
        // Posted on the main thread to a main-queue observer: the block has run when `post` returns.
        center.post(name: name, object: nil)
        #expect(calls.withLock { $0 } == 1)
        tokens = nil
        center.post(name: name, object: nil)
        #expect(calls.withLock { $0 } == 1)
    }
}
