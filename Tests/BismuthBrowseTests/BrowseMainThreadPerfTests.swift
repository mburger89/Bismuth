import AppKit
import BismuthCore
import Foundation
import Testing
import WebKit
@testable import BismuthBrowse

/// Records how late a 120 Hz timer on the main actor fires. A late tick means the main thread was busy at that moment.
@MainActor
private final class GapTicker {
    static let period = Duration.nanoseconds(8_333_333)
    struct Tick { var at: ContinuousClock.Instant; var lateMs: Double }

    private(set) var ticks: [Tick] = []
    private var task: Task<Void, Never>?
    private var phases: [(name: String, start: ContinuousClock.Instant, end: ContinuousClock.Instant?)] = []

    func start() {
        ticks.reserveCapacity(60_000)
        task = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            var due = clock.now + GapTicker.period
            while !Task.isCancelled {
                try? await clock.sleep(until: due)
                let now = clock.now
                let late = now - due
                self?.ticks.append(Tick(at: now, lateMs: Double(late.components.attoseconds) / 1e15 + Double(late.components.seconds) * 1000))
                due = max(due + GapTicker.period, now)
            }
        }
    }

    func stop() { task?.cancel() }

    /// Runs `body` as the named phase.
    func phase<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        phases.append((name, ContinuousClock.now, nil))
        defer { phases[phases.count - 1].end = ContinuousClock.now }
        return try await body()
    }

    struct Result { var name: String; var seconds: Double; var ticks: Int; var maxLateMs: Double; var over: Int }

    func results() -> [Result] {
        phases.map { phase in
            let end = phase.end ?? ContinuousClock.now
            let inside = ticks.filter { $0.at >= phase.start && $0.at <= end }
            let span = end - phase.start
            return Result(name: phase.name, seconds: Double(span.components.seconds) + Double(span.components.attoseconds) / 1e18,
                          ticks: inside.count, maxLateMs: inside.map(\.lateMs).max() ?? 0, over: inside.filter { $0.lateMs > 8.3 }.count)
        }
    }
}

/// How long the main thread stays busy while the browser works. Gated on BISMUTH_PERF=1; prints `PERF gap ...` lines.
/// A 120 Hz ticker runs on the main actor; each action is a named phase, and a tick later than 8.3 ms (one lost 120 Hz frame)
/// is attributed to the phase it fell in. A bare `WKWebView` loading the same page is the control: gaps that appear there
/// too are WebKit's own main-thread work, not Bismuth's.
extension WebKitSuites {
    @MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    struct BrowseMainThreadPerfTests {
        private static let neverQuietReadiness = PageReadiness.Config(quietWindow: .milliseconds(500), timeout: .seconds(3))

        private func context() -> ToolContext {
            let home = FileManager.default.homeDirectoryForCurrentUser
            var context = ToolContext(chatID: UUID(), resultBudgetTokens: toolResultBudgetTokens(contextLength: 8192),
                                      scopes: .defaults(home: home), home: home, workDirectory: FileManager.default.temporaryDirectory)
            // The pages are on this Mac.
            context.approvedLocal = true
            return context
        }

        private func run(_ tools: [any BismuthTool], _ name: String, _ arguments: [String: JSONValue], _ context: ToolContext) async throws -> ToolOutput {
            let tool = try #require(tools.first { $0.spec.name == name })
            return try await tool.run(ToolCall(id: UUID().uuidString, name: name, arguments: arguments), context: context)
        }

        @Test func mainThreadGapsWhileBrowsing() async throws {
            try await WebKitSuites.prepare()
            let server = try await LocalPageServer()
            defer { server.stop() }
            let ticker = GapTicker()
            ticker.start()
            defer { ticker.stop() }

            // Baseline: nothing running.
            await ticker.phase("idle baseline 3 s") { try? await Task.sleep(for: .seconds(3)) }

            // Control, run first so it also pays WebKit's one-time start-up: a bare WKWebView doing only the load, with no Bismuth code around it.
            let bare = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: WKWebViewConfiguration())
            let window = NSWindow(contentRect: bare.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = bare
            window.alphaValue = 0.01
            window.orderFrontRegardless()
            await ticker.phase("control bare WKWebView create + load long.html (cold WebKit)") {
                bare.load(URLRequest(url: server.url("/long.html")))
                for _ in 0..<400 where bare.isLoading || bare.url == nil { try? await Task.sleep(for: .milliseconds(10)) }
                try? await Task.sleep(for: .milliseconds(300))
            }
            window.contentView = nil
            window.orderOut(nil)

            // The tools, as the model calls them, on one shared session with a 3 s page timeout.
            let id = UUID()
            let session = BrowseSession(dataStoreID: id, readiness: Self.neverQuietReadiness)
            let tools = BrowseTools.all(session: session, engine: { .duckDuckGo })
            let context = context()
            // The first call creates the browser; it is its own phase so the later ones are steady-state.
            _ = try await ticker.phase("tool web_open hello.html (creates the browser)") {
                try await run(tools, "web_open", ["url": .string(server.url("/hello.html").absoluteString)], context)
            }
            await ticker.phase("harness run loop (excluded)") { try? await Task.sleep(for: .milliseconds(250)) }
            _ = try await ticker.phase("tool web_open /never-quiet (3 s timeout)") {
                try await run(tools, "web_open", ["url": .string(server.url("/never-quiet").absoluteString)], context)
            }
            _ = try await ticker.phase("tool web_open long.html") {
                try await run(tools, "web_open", ["url": .string(server.url("/long.html").absoluteString)], context)
            }
            _ = try await ticker.phase("tool web_read long.html (extract, split, snapshot)") {
                try await run(tools, "web_read", [:], context)
            }
            _ = try await ticker.phase("tool web_read search-local.html via web_search") {
                try await run(tools, "web_search", ["query": .string("swift")], context)
            }
            session.release()
            try await HiddenBrowser.clearData(dataStoreID: id)

            // The same work in pieces, to say which piece a gap belongs to.
            let pieceID = UUID()
            let browser = HiddenBrowser(dataStoreID: pieceID, readiness: WebKitSuites.fastReadiness)
            browser.allowLocalNetworkForTests = true
            _ = await ticker.phase("piece browser.load hello.html (creates the browser, WebKit warm)") { await browser.load(server.url("/hello.html")) }
            await ticker.phase("harness run loop (excluded)") { try? await Task.sleep(for: .milliseconds(250)) }
            _ = await ticker.phase("piece browser.load long.html") { await browser.load(server.url("/long.html")) }
            let content = try await ticker.phase("piece PageScripts.readPage (script + result conversion)") { try await PageScripts.readPage(on: browser) }
            let parts = await ticker.phase("piece PageText.parts (detached)") {
                await Task.detached { PageText.parts(content, budgetTokens: 1_000) }.value
            }
            let snapshot = await ticker.phase("piece browser.snapshot(800)") { await browser.snapshot(width: 800) }
            browser.release()
            try await HiddenBrowser.clearData(dataStoreID: pieceID)

            // Control again with WebKit warm, to set against the browser's own creation above.
            let warm = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: WKWebViewConfiguration())
            let warmWindow = NSWindow(contentRect: warm.frame, styleMask: .borderless, backing: .buffered, defer: false)
            warmWindow.isReleasedWhenClosed = false
            await ticker.phase("control bare WKWebView create + load hello.html (WebKit warm)") {
                warmWindow.contentView = warm
                warmWindow.alphaValue = 0.01
                warmWindow.orderFrontRegardless()
                warm.load(URLRequest(url: server.url("/hello.html")))
                for _ in 0..<200 where warm.isLoading || warm.url == nil { try? await Task.sleep(for: .milliseconds(10)) }
            }
            warmWindow.contentView = nil
            warmWindow.orderOut(nil)

            // The same WebKit calls `HiddenBrowser` makes when it creates its view (data store, readiness script, view, window), with none of
            // its other code: the time that remains in the browser's own creation above is Bismuth's.
            let replicaID = UUID()
            let replicaWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 900), styleMask: .borderless, backing: .buffered, defer: false)
            replicaWindow.isReleasedWhenClosed = false
            var replica: WKWebView?
            await ticker.phase("control WebKit calls of the browser's creation, no Bismuth code (WebKit warm)") {
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: replicaID)
                configuration.mediaTypesRequiringUserActionForPlayback = .all
                configuration.preferences.inactiveSchedulingPolicy = .none
                ReadinessMonitor().install(in: configuration.userContentController)
                let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: configuration)
                replicaWindow.contentView = view
                replicaWindow.alphaValue = 0.01
                replicaWindow.orderFrontRegardless()
                replica = view
                try? await Task.sleep(for: .milliseconds(50))
            }
            replicaWindow.contentView = nil
            replicaWindow.orderOut(nil)
            replica = nil
            try? await HiddenBrowser.clearData(dataStoreID: replicaID)

            ticker.stop()
            let results = ticker.results()
            for r in results {
                print(String(format: "PERF gap | %@ | %.2f s | %d ticks | max late %.2f ms | ticks over 8.3 ms: %d", r.name, r.seconds, r.ticks, r.maxLateMs, r.over))
            }
            print("PERF gap parts=\(parts.count) snapshotBytes=\(snapshot?.count ?? 0)")

            // The bar: no gap over 8.3 ms falls in Bismuth's own code. Every steady-state action must stay under it. The first
            // navigation of a new view is the one place a gap appears; it is WebKit's (a bare WKWebView shows the same, within noise),
            // and the WebKit calls the browser makes to build its view, run with none of its code, must stay under the bar.
            let baseline = try #require(results.first)
            #expect(baseline.maxLateMs <= 8.3, "the ticker alone is already late; the machine is too busy to judge")
            for name in ["tool web_open /never-quiet (3 s timeout)", "tool web_open long.html", "tool web_read long.html (extract, split, snapshot)",
                         "tool web_read search-local.html via web_search", "piece browser.load long.html",
                         "piece PageScripts.readPage (script + result conversion)", "piece PageText.parts (detached)", "piece browser.snapshot(800)"] {
                let r = try #require(results.first { $0.name == name })
                #expect(r.over == 0, "\(name): \(r.over) ticks over 8.3 ms, worst \(r.maxLateMs) ms")
            }
            let bareWarm = try #require(results.first { $0.name.hasPrefix("control bare WKWebView create + load hello.html") })
            let replicaPhase = try #require(results.first { $0.name.hasPrefix("control WebKit calls") })
            #expect(replicaPhase.over == 0, "building the view's WebKit objects: worst \(replicaPhase.maxLateMs) ms")
            for name in ["tool web_open hello.html (creates the browser)", "piece browser.load hello.html (creates the browser, WebKit warm)"] {
                let r = try #require(results.first { $0.name == name })
                #expect(r.maxLateMs <= bareWarm.maxLateMs + 15, "\(name): worst \(r.maxLateMs) ms against a bare WKWebView's \(bareWarm.maxLateMs) ms")
            }
        }
    }
}
