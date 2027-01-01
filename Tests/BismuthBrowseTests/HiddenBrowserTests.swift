import AppKit
import BismuthCore
import Foundation
import ImageIO
import Testing
import WebKit
@testable import BismuthBrowse

extension WebKitSuites {
    /// Runs against real WebKit and a local server. A fresh data store per test is removed afterwards.
    @MainActor @Suite(.serialized)
    struct HiddenBrowserTests {
        private let fast = WebKitSuites.fastReadiness
        private func prepare() async throws { try await WebKitSuites.prepare() }
        private func withBrowser(readiness: PageReadiness.Config? = nil, _ body: (HiddenBrowser, LocalPageServer) async throws -> Void) async throws {
            try await WebKitSuites.withBrowser(readiness: readiness ?? fast, body)
        }

        @Test func loadsLocalPage() async throws {
            try await withBrowser { browser, server in
                let outcome = await browser.load(server.url("/hello.html"))
                #expect(outcome == .loaded)
                #expect(browser.title == "Hello Bismuth")
                #expect(browser.currentURL == server.url("/hello.html"))
            }
        }

        /// This only proves the fix when run alone in a fresh process (other tests start WebKit first, which hides the
        /// crash): `swift test --filter clearDataOnNeverOpenedStoreIsSafe`.
        @Test func clearDataOnNeverOpenedStoreIsSafe() async throws {
            try await prepare()
            try await HiddenBrowser.clearData(dataStoreID: UUID())
        }

        @Test func followsRedirectToFinalURL() async throws {
            try await withBrowser { browser, server in
                let outcome = await browser.load(server.url("/redirect?to=/page2.html"))
                #expect(outcome == .loaded)
                #expect(browser.currentURL == server.url("/page2.html"))
                #expect(browser.title == "Second Page")
            }
        }

        @Test func refusesFileScheme() async throws {
            try await withBrowser { browser, _ in
                let outcome = await browser.load(URL(fileURLWithPath: "/etc/hosts"))
                #expect(outcome == .refused("Only http and https pages are opened."))
            }
        }

        @Test func refusesRedirectToCustomScheme() async throws {
            try await withBrowser { browser, server in
                let outcome = await browser.load(server.url("/redirect?to=bismuth-test://x"))
                #expect(outcome == .refused("Only http and https pages are opened."))
            }
        }

        @Test func redirectToLocalRefused() async throws {
            try await withBrowser { browser, server in
                let outcome = await browser.load(server.url("/redirect?to=http://192.168.1.1/"))
                #expect(outcome == .refused("Local network addresses are not opened without asking."))
            }
        }

        @Test func redirectToANameThatResolvesLocallyIsRefused() async throws {
            try await withBrowser { browser, server in
                browser.resolver = { $0 == "box.test" }
                let outcome = await browser.load(server.url("/redirect?to=http://box.test:\(server.port)/page2.html"))
                #expect(outcome == .refused("Local network addresses are not opened without asking."))
            }
        }

        @Test func openingANameThatResolvesLocallyIsRefusedAfterASlowLookup() async throws {
            try await withBrowser { browser, server in
                // Longer than the quiet window: the load must not count as ready while the lookup runs.
                browser.resolver = { _ in
                    Thread.sleep(forTimeInterval: 0.6)
                    return true
                }
                let url = try #require(URL(string: "http://box.test:\(server.port)/page2.html"))
                #expect(await browser.load(url) == .refused("Local network addresses are not opened without asking."))
                #expect(browser.currentURL == server.url("/hello.html"))
            }
        }

        @Test func approvalCoversOneHostAndPortUntilTheNextLoad() async throws {
            try await withBrowser { browser, server in
                browser.allowLocalNetworkForTests = false
                let other = try await LocalPageServer()
                defer { other.stop() }
                let refused = LoadOutcome.refused("Local network addresses are not opened without asking.")
                let same = server.url("/redirect?to=\(server.url("/page2.html").absoluteString)")
                #expect(await browser.load(same, approvedLocal: true) == .loaded)
                let away = server.url("/redirect?to=\(other.url("/page2.html").absoluteString)")
                #expect(await browser.load(away, approvedLocal: true) == refused)
                #expect(await browser.load(server.url("/hello.html")) == refused)
            }
        }

        @Test func backReturnsToAnApprovedLocalPage() async throws {
            try await withBrowser { browser, server in
                browser.allowLocalNetworkForTests = false
                let other = try await LocalPageServer()
                defer { other.stop() }
                #expect(await browser.load(server.url("/article.html"), approvedLocal: true) == .loaded)
                #expect(await browser.load(other.url("/page2.html"), approvedLocal: true) == .loaded)
                #expect(await browser.goBack() == .loaded)
                #expect(browser.currentURL == server.url("/article.html"))
            }
        }

        @Test(.needsAwakeScreen) func neverQuietTimesOut() async throws {
            try await withBrowser(readiness: .init(quietWindow: .milliseconds(300), timeout: .seconds(2))) { browser, server in
                let clock = ContinuousClock()
                let start = clock.now
                let outcome = await browser.load(server.url("/never-quiet"))
                let elapsed = clock.now - start
                #expect(outcome == .timedOut)
                #expect(elapsed > .milliseconds(1800) && elapsed < .milliseconds(3500))
            }
        }

        @Test(.needsAwakeScreen) func timersAndAnimationFramesRunWhileHidden() async throws {
            try await withBrowser(readiness: .init(quietWindow: .milliseconds(150), timeout: .seconds(10))) { browser, server in
                _ = await browser.load(server.url("/timers.html"))
                // The page counts for one second from its own start; wait for it to say it is done.
                for _ in 0..<100 {
                    if try await browser.evaluateInPage("window.done_") == .bool(true) { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let frames = try await browser.evaluateInPage("window.frames_")
                let timeouts = try await browser.evaluateInPage("window.timeouts_")
                guard case .number(let f) = frames, case .number(let t) = timeouts else { Issue.record("no counts"); return }
                #expect(f >= 30, "animation frames: \(f)")
                #expect(t >= 100, "timeouts: \(t)")
            }
        }

        @Test func snapshotIs800Wide() async throws {
            try await withBrowser { browser, server in
                _ = await browser.load(server.url("/hello.html"))
                let data = try #require(await browser.snapshot(width: 800))
                let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
                let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                #expect(properties[kCGImagePropertyPixelWidth] as? Int == 800)
                #expect(properties[kCGImagePropertyPixelHeight] as? Int ?? 0 > 0)
            }
        }

        @Test func goBackReturnsToPrevious() async throws {
            try await withBrowser { browser, server in
                _ = await browser.load(server.url("/hello.html"))
                _ = await browser.load(server.url("/page2.html"))
                #expect(browser.title == "Second Page")
                let outcome = await browser.goBack()
                #expect(outcome == .loaded)
                #expect(browser.currentURL == server.url("/hello.html"))
            }
        }

        @Test func backToSameDocumentEntryIsFast() async throws {
            try await withBrowser { browser, server in
                _ = await browser.load(server.url("/article.html"))
                _ = try await browser.evaluateInPage("location.hash = 'notes'")
                try await Task.sleep(for: .milliseconds(200))
                #expect(browser.currentURL == server.url("/article.html#notes"))
                let started = ContinuousClock.now
                let outcome = await browser.goBack()
                #expect(outcome == .loaded)
                #expect(ContinuousClock.now - started < .seconds(2))
                #expect(browser.currentURL == server.url("/article.html"))
            }
        }

        @Test func goBackWithoutHistoryFails() async throws {
            try await withBrowser { browser, _ in
                #expect(await browser.goBack() == .failed("There is no previous page."))
            }
        }

        @Test func hiddenWindowIsAnInertNonActivatingPanel() async throws {
            try await withBrowser { browser, server in
                _ = await browser.load(server.url("/hello.html"))
                let window = try #require(browser.windowForTesting)
                #expect(window is NSPanel)
                #expect(window.styleMask.contains(.nonactivatingPanel))
                #expect(window.styleMask.contains(.borderless))
                #expect(window.level == .normal)
                #expect(window.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle])
                #expect(window.alphaValue == 0.01)
                #expect(window.ignoresMouseEvents)
                #expect(!window.canBecomeKey && !window.canBecomeMain)
                #expect(!(window as? NSPanel)!.hidesOnDeactivate)
                #expect(window.isExcludedFromWindowsMenu)
            }
        }

        @Test func releaseDropsView() async throws {
            try await prepare()
            let server = try await LocalPageServer()
            let id = UUID()
            let browser = HiddenBrowser(dataStoreID: id, readiness: fast)
            browser.allowLocalNetworkForTests = true
            _ = await browser.load(server.url("/hello.html"))
            weak var view = browser.webView
            #expect(view != nil)
            browser.release()
            for _ in 0..<40 where view != nil { try await Task.sleep(for: .milliseconds(50)) }
            #expect(view == nil)
            server.stop()
            try await HiddenBrowser.clearData(dataStoreID: id)
        }

        @Test func idleReleaseDropsViewAndNextCallRecreatesIt() async throws {
            try await prepare()
            let server = try await LocalPageServer()
            let id = UUID()
            let browser = HiddenBrowser(dataStoreID: id, readiness: fast, idleTimeout: .milliseconds(400))
            browser.allowLocalNetworkForTests = true
            let before = HiddenBrowser.liveInstances
            #expect(await browser.load(server.url("/hello.html")) == .loaded)
            #expect(HiddenBrowser.liveInstances == before + 1)
            try await Task.sleep(for: .milliseconds(900))
            #expect(HiddenBrowser.liveInstances == before)
            #expect(await browser.load(server.url("/page2.html")) == .loaded)
            #expect(HiddenBrowser.liveInstances == before + 1)
            browser.release()
            server.stop()
            try await HiddenBrowser.clearData(dataStoreID: id)
        }

        @Test func instanceCounterCounts() async throws {
            try await prepare()
            let server = try await LocalPageServer()
            let id = UUID()
            let browser = HiddenBrowser(dataStoreID: id, readiness: fast)
            browser.allowLocalNetworkForTests = true
            let before = HiddenBrowser.liveInstances
            #expect(before == 0)
            _ = await browser.load(server.url("/hello.html"))
            #expect(HiddenBrowser.liveInstances == 1)
            browser.release()
            #expect(HiddenBrowser.liveInstances == 0)
            server.stop()
            try await HiddenBrowser.clearData(dataStoreID: id)
        }

        @Test func supersedingLoadSucceeds() async throws {
            try await withBrowser(readiness: .init(quietWindow: .milliseconds(150), timeout: .seconds(10))) { browser, server in
                let first = Task { await browser.load(server.url("/never-quiet")) }
                try await Task.sleep(for: .milliseconds(100))
                let second = await browser.load(server.url("/page2.html"))
                #expect(second == .loaded)
                #expect(browser.title == "Second Page")
                #expect(await first.value == .failed("Another page was opened."))
            }
        }

        @Test func stopMidLoadResolves() async throws {
            try await withBrowser { browser, server in
                let load = Task { await browser.load(server.url("/never-quiet")) }
                try await Task.sleep(for: .milliseconds(150))
                let clock = ContinuousClock()
                let start = clock.now
                browser.stop()
                #expect(await load.value == .failed("Stopped."))
                #expect(clock.now - start < .seconds(1))
                // The browser still works afterwards.
                #expect(await browser.load(server.url("/hello.html")) == .loaded)
            }
        }

        @Test func releaseIsIdempotent() async throws {
            try await prepare()
            let server = try await LocalPageServer()
            let id = UUID()
            let browser = HiddenBrowser(dataStoreID: id, readiness: fast)
            browser.allowLocalNetworkForTests = true
            _ = await browser.load(server.url("/hello.html"))
            #expect(HiddenBrowser.liveInstances == 1)
            browser.release()
            browser.release()
            #expect(HiddenBrowser.liveInstances == 0)
            server.stop()
            try await HiddenBrowser.clearData(dataStoreID: id)
        }

        /// The window frame must cover exactly one pixel of the visible area and nothing of other displays.
        private func check(_ screens: [CGRect], visible: CGRect, sourceLocation: SourceLocation = #_sourceLocation) {
            let size = CGSize(width: 1280, height: 900)
            let frame = HiddenBrowser.windowFrame(screens: screens, visibleFrame: visible, size: size)
            let hit = frame.intersection(visible)
            #expect(hit.width == 1 && hit.height == 1, "covers \(hit)", sourceLocation: sourceLocation)
            #expect(frame.size == size, sourceLocation: sourceLocation)
            for other in screens.dropFirst() {
                let overlap = frame.intersection(other)
                #expect(overlap.isNull || overlap.width * overlap.height == 0, "overlaps \(other)", sourceLocation: sourceLocation)
            }
        }

        @Test func placementWithNoDock() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            check([primary], visible: CGRect(x: 0, y: 0, width: 1920, height: 1055))
        }

        @Test func placementDockOnLeft() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let visible = CGRect(x: 80, y: 0, width: 1840, height: 1055)
            check([primary], visible: visible)
            // The covered pixel is on the visible side of the Dock.
            let frame = HiddenBrowser.windowFrame(screens: [primary], visibleFrame: visible, size: CGSize(width: 1280, height: 900))
            #expect(frame.intersection(visible).minX >= 80)
        }

        @Test func placementDockAtBottom() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let visible = CGRect(x: 0, y: 90, width: 1920, height: 965)
            check([primary], visible: visible)
            let frame = HiddenBrowser.windowFrame(screens: [primary], visibleFrame: visible, size: CGSize(width: 1280, height: 900))
            #expect(frame.intersection(visible).minY >= 90)
        }

        @Test func placementSecondDisplayLeft() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            check([primary, CGRect(x: -1920, y: 0, width: 1920, height: 1080)], visible: CGRect(x: 0, y: 90, width: 1920, height: 965))
        }

        @Test func placementSecondDisplayBelow() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            check([primary, CGRect(x: 0, y: -1080, width: 1920, height: 1080)], visible: CGRect(x: 0, y: 0, width: 1920, height: 1055))
        }

        @Test func placementDisplaysLeftAndBelow() {
            let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let others = [CGRect(x: -1920, y: 0, width: 1920, height: 1080), CGRect(x: 0, y: -1080, width: 1920, height: 1080)]
            check([primary] + others, visible: CGRect(x: 80, y: 90, width: 1840, height: 965))
        }
    }
}
