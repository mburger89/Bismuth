import AppKit
import Foundation
import Testing
@testable import BismuthBrowse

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
    /// that loop handles, and until then it throttles the page like a hidden tab. `prepare` sets up an application.
    static func prepare() {
        guard !prepared else { return }
        prepared = true
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.regular)
    }

    /// Runs the application's own event loop for a moment, then stops it. (Taking events off its queue by hand
    /// ends the process's main loop, so the loop is run the way AppKit expects.)
    static func runApplicationBriefly() {
        let app = NSApplication.shared
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                app.stop(nil)
                if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    app.postEvent(wake, atStart: true)
                }
            }
        }
        app.run()
    }

    /// Creates the view, then lets the application handle the window's events so WebKit treats the page as visible.
    static func showToWebKit(_ browser: HiddenBrowser, _ server: LocalPageServer) async throws {
        _ = await browser.load(server.url("/hello.html"))
        runApplicationBriefly()
    }

    /// Runs `body` with a real hidden browser and a local page server. A fresh data store per run is removed afterwards.
    static func withBrowser(
        readiness: PageReadiness.Config = fastReadiness,
        _ body: (HiddenBrowser, LocalPageServer) async throws -> Void
    ) async throws {
        prepare()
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
