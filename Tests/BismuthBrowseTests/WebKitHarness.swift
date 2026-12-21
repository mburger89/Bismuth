import AppKit
import Foundation
import Testing
@testable import BismuthBrowse

extension Trait where Self == ConditionTrait {
    /// macOS slows every page's timers and animation frames down while the screen is locked or asleep.
    static var needsAwakeScreen: Self {
        .enabled("the screen is locked or asleep") {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return CGDisplayIsAsleep(CGMainDisplayID()) == 0 && session?["CGSSessionScreenIsLocked"] as? Bool != true
        }
    }
}

/// Stops the test process quitting when the last window closes.
private final class KeepAlive: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Every suite that opens a hidden browser lives under this one serialized suite: they share the process's
/// `HiddenBrowser.liveInstances` count and the one application object.
@Suite(.serialized) enum WebKitSuites {}

@MainActor
extension WebKitSuites {
    /// The fast readiness settings most tests use.
    static let fastReadiness = PageReadiness.Config(quietWindow: .milliseconds(150), timeout: .seconds(10))

    private static let delegate = KeepAlive()
    private static var prepared = false

    /// A command-line test has no application run loop. WebKit only learns that a window is visible from the events
    /// that loop handles, and until then it throttles the page like a hidden tab. An event that arrives while no such loop
    /// runs also ends the process's main loop, and the test process then exits with success halfway. So `prepare` starts the
    /// application's own loop once and leaves it running, as in a real app.
    static func prepare() async throws {
        let app = NSApplication.shared
        if !prepared {
            prepared = true
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            // From a run loop block, not a main queue block: inside one of those the main queue would stand still.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { NSApplication.shared.run() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        for _ in 0..<500 where !app.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(app.isRunning)
    }

    /// Creates the view, then lets the application handle the window's events so WebKit treats the page as visible.
    static func showToWebKit(_ browser: HiddenBrowser, _ server: LocalPageServer) async throws {
        _ = await browser.load(server.url("/hello.html"))
        try await Task.sleep(for: .milliseconds(200))
    }

    /// Runs `body` with a real hidden browser and a local page server. A fresh data store per run is removed afterwards.
    static func withBrowser(
        readiness: PageReadiness.Config = fastReadiness,
        _ body: (HiddenBrowser, LocalPageServer) async throws -> Void
    ) async throws {
        try await prepare()
        let server = try await LocalPageServer()
        let id = UUID()
        let browser = HiddenBrowser(dataStoreID: id, readiness: readiness)
        browser.allowLocalNetworkForTests = true
        do { try await showToWebKit(browser, server); try await body(browser, server) } catch {
            browser.release(); server.stop(); try? await HiddenBrowser.clearData(dataStoreID: id); throw error
        }
        browser.release()
        server.stop()
        try await HiddenBrowser.clearData(dataStoreID: id)
    }
}
