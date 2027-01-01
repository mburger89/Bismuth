import AppKit
import BismuthBrowse
import BismuthCore
import Foundation
import Network

/// `bismuth-bench browse`: the web tools on real sites (time per tool, WebKit memory) and the throttling check, both inside
/// a real application process (an AppKit run loop with a window in front), as the app has.
@MainActor
enum BrowseBench {
    struct Options {
        var sites: [String] = []
        var throttle = false
        var run = "stage2"
        var note = ""
        var out = "Bench/results/perf-history.jsonl"
    }

    /// The real sites. Stable public pages; nothing personal is sent beyond the browser's Safari-like user agent.
    static let siteTable: [(key: String, label: String, url: String?)] = [
        ("ddg", "DuckDuckGo search", nil),
        ("wikipedia", "Wikipedia", "https://en.wikipedia.org/wiki/Swift_(programming_language)"),
        ("swift-docs", "Swift docs", "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/thebasics/"),
        ("news", "News article", "https://www.theguardian.com/world/2013/jun/06/us-tech-giants-nsa-data"),
        ("js-heavy", "JS-heavy page", "https://github.com/apple/swift-evolution"),
    ]

    private static let delegate = KeepAlive()
    private final class KeepAlive: NSObject, NSApplicationDelegate {
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    }

    /// Parses the arguments, starts the application and never returns.
    static func start(_ arguments: [String]) -> Never {
        var options = Options()
        var index = 2
        func fail(_ message: String) -> Never {
            FileHandle.standardError.write(Data("error: \(message)\n\(BenchOptions.usage)\n".utf8))
            exit(2)
        }
        while index < arguments.count {
            let flag = arguments[index]
            func value() -> String {
                index += 1
                guard index < arguments.count else { fail("\(flag) needs a value") }
                return arguments[index]
            }
            switch flag {
            case "--sites":
                let list = value()
                options.sites = list == "all" ? siteTable.map(\.key) : list.split(separator: ",").map(String.init)
                for key in options.sites where !siteTable.contains(where: { $0.key == key }) { fail("unknown site \(key)") }
            case "--throttle": options.throttle = true
            case "--run": options.run = value()
            case "--note": options.note = value()
            case "--out": options.out = value()
            default: fail("unknown argument \(flag)")
            }
            index += 1
        }
        guard !options.sites.isEmpty || options.throttle else { fail("browse needs --sites and/or --throttle") }
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                if options.throttle { try await throttleCheck(options) }
                if !options.sites.isEmpty { try await sitesRun(options) }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
        exit(0)
    }

    // MARK: Real sites

    private static func sitesRun(_ options: Options) async throws {
        let load = BenchRunner.currentLoad()
        let dataStore = UUID()
        let session = BrowseSession(dataStoreID: dataStore)
        let tools = BrowseTools.all(session: session, engine: { .duckDuckGo })
        let context = ToolContext(chatID: UUID(), resultBudgetTokens: toolResultBudgetTokens(contextLength: 8192),
                                  scopes: .defaults(home: FileManager.default.homeDirectoryForCurrentUser),
                                  home: FileManager.default.homeDirectoryForCurrentUser,
                                  workDirectory: FileManager.default.temporaryDirectory)
        func tool(_ name: String) -> (any BismuthTool)? { tools.first { $0.spec.name == name } }

        let before = ProcessTable.webKitProcesses()
        let beforeMB = before.keys.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        print("webkit processes before: \(before.count), \(Int(beforeMB)) MB")

        var metrics: [(String, BenchStats)] = []
        var notes: [String] = []
        func time(_ key: String, _ name: String, _ arguments: [String: JSONValue]) async -> ToolOutput? {
            let start = ContinuousClock.now
            let output = try? await tool(name)?.run(ToolCall(id: UUID().uuidString, name: name, arguments: arguments), context: context)
            let ms = Double((ContinuousClock.now - start).components.seconds) * 1000
                + Double((ContinuousClock.now - start).components.attoseconds) / 1e15
            metrics.append(("\(key)_\(name)Ms", BenchStats(median: ms, min: ms, max: ms)))
            let state = output.map { $0.blockedReason.map { "blocked: \($0)" } ?? ($0.isError ? "error" : "ok") } ?? "threw"
            print(String(format: "%@ %@: %.0f ms (%@, %d chars)", key, name, ms, state, output?.text.count ?? 0))
            notes.append("\(key).\(name)=\(state)")
            return output
        }
        for key in options.sites {
            guard let site = siteTable.first(where: { $0.key == key }) else { continue }
            if key == "ddg" {
                _ = await time(key, "web_search", ["query": .string("swift programming language")])
                _ = await time(key, "web_read", [:])
                _ = await time(key, "web_open", ["url": .string(SearchEngine.duckDuckGo.resultsURL(query: "swift concurrency").absoluteString)])
            } else if let url = site.url {
                _ = await time(key, "web_open", ["url": .string(url)])
                _ = await time(key, "web_read", [:])
            }
        }
        // Let WebKit settle, then measure the processes that appeared while the browser was in use.
        try await Task.sleep(for: .seconds(2))
        let during = ProcessTable.webKitProcesses()
        let fresh = during.filter { before[$0.key] == nil }
        let upMB = fresh.keys.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        let duringAllMB = during.keys.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        print("webkit while up: \(fresh.count) new processes (\(fresh.values.sorted().joined(separator: ", "))), \(Int(upMB)) MB; all WebKit \(Int(duringAllMB)) MB")

        session.release()
        try? await HiddenBrowser.clearData(dataStoreID: dataStore)
        try await Task.sleep(for: .seconds(5))
        let after = ProcessTable.webKitProcesses()
        let freshAfter = after.filter { before[$0.key] == nil }
        let afterMB = freshAfter.keys.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        let afterAllMB = after.keys.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        print("webkit after release: \(freshAfter.count) new processes, \(Int(afterMB)) MB; all WebKit \(Int(afterAllMB)) MB (before \(Int(beforeMB)))")
        let one: (Double) -> BenchStats = { BenchStats(median: $0, min: $0, max: $0) }
        metrics += [("webkitNewProcessesUp", one(Double(fresh.count))), ("webkitNewUpMB", one(upMB)), ("webkitAllUpMB", one(duringAllMB)),
                    ("webkitNewProcessesAfterRelease", one(Double(freshAfter.count))), ("webkitNewAfterReleaseMB", one(afterMB)),
                    ("webkitAllAfterReleaseMB", one(afterAllMB)), ("webkitAllBeforeMB", one(beforeMB))]
        try BenchRunner.appendHistory(
            out: options.out, scenario: "browse-real-sites", run: options.run, load: load, metrics: metrics,
            note: "webkit attribution=new com.apple.WebKit.* pids since before the first tool (Bismuth's own, by pid diff; ppid is launchd, "
                + "no public responsible-pid API) cross-checked with the all-WebKit delta; " + notes.joined(separator: " ") + " " + options.note)
    }

    // MARK: Throttling

    private static let timersPage = """
    <!doctype html><html><head><title>Ticks</title></head><body><script>
    var r = 0, t = 0, d = document.documentElement;
    function raf() { r++; d.dataset.raf = r; requestAnimationFrame(raf); }
    requestAnimationFrame(raf);
    setInterval(function () { t++; d.dataset.ticks = t; }, 10);
    </script></body></html>
    """

    private static func counters(_ browser: HiddenBrowser) async -> (raf: Double, ticks: Double)? {
        guard let text = try? await browser.evaluate("(document.documentElement.dataset.raf || 0) + ',' + (document.documentElement.dataset.ticks || 0)").stringValue else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    private static func throttleCheck(_ options: Options) async throws {
        let load = BenchRunner.currentLoad()
        let server = try await TinyServer(body: timersPage)
        defer { server.stop() }
        let id = UUID()
        // The page never settles, so the load ends at its short timeout.
        let browser = HiddenBrowser(dataStoreID: id, readiness: PageReadiness.Config(quietWindow: .milliseconds(300), timeout: .seconds(1)))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 600), styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Bismuth bench"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try await Task.sleep(for: .milliseconds(500))
        _ = await browser.load(server.url, approvedLocal: true)
        try await Task.sleep(for: .milliseconds(500))
        let hz = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)

        var metrics: [(String, BenchStats)] = []
        var notes: [String] = ["displays=\(NSScreen.screens.count) maxHz=\(Int(hz))"]
        func measure(_ label: String, seconds: Double) async {
            guard let a = await counters(browser) else { print("\(label): counters unreadable"); return }
            try? await Task.sleep(for: .seconds(seconds))
            guard let b = await counters(browser) else { return }
            let raf = (b.raf - a.raf) / seconds, ticks = (b.ticks - a.ticks) / seconds
            print(String(format: "%@: %.1f animation frames/s, %.1f 10 ms timer ticks/s (display max %.0f Hz; active=%@ key=%@)",
                         label, raf, ticks, hz, NSApp.isActive ? "yes" : "no", window.isKeyWindow ? "yes" : "no"))
            metrics.append(("\(label)RafPerSec", BenchStats(median: raf, min: raf, max: raf)))
            metrics.append(("\(label)TicksPerSec", BenchStats(median: ticks, min: ticks, max: ticks)))
        }
        await measure("windowInFront", seconds: 4)
        window.toggleFullScreen(nil)
        try await Task.sleep(for: .seconds(3))
        notes.append("fullscreen=\(window.styleMask.contains(.fullScreen))")
        await measure("fullScreen", seconds: 4)
        window.toggleFullScreen(nil)
        try await Task.sleep(for: .seconds(3))
        await measure("backToWindow", seconds: 4)

        browser.release()
        window.close()
        try? await HiddenBrowser.clearData(dataStoreID: id)
        try BenchRunner.appendHistory(out: options.out, scenario: "browse-throttle-check", run: options.run, load: load, metrics: metrics,
                                      note: "hidden browser in a real AppKit app process, own window key and in front; "
                                        + "an unthrottled page gets about the display rate of frames and about 95 ticks/s; " + notes.joined(separator: " ") + " " + options.note)
    }
}

/// One page on 127.0.0.1, for the throttling check.
final class TinyServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TinyServer")
    private let body: Data
    private(set) var port: UInt16 = 0
    var url: URL { URL(string: "http://127.0.0.1:\(port)/") ?? URL(fileURLWithPath: "/") }

    init(body: String) async throws {
        self.body = Data(body.utf8)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        let page = self.body
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
                var payload = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.count)\r\nConnection: close\r\n\r\n".utf8)
                payload.append(page)
                connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let once = NSLock()
            nonisolated(unsafe) var fired = false
            listener.stateUpdateHandler = { [listener] state in
                once.lock(); defer { once.unlock() }
                guard !fired else { return }
                switch state {
                case .ready: fired = true; continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): fired = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }
}
