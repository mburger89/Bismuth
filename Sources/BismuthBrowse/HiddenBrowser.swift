import AppKit
import BismuthCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// A `WKWebView` that browses without being shown. It lives in a borderless, almost transparent window with a single
/// corner pixel on screen, so WebKit sees a visible page and does not throttle its timers or animation frames.
/// Nothing is created until the first call, and everything is dropped again after `idleTimeout` without use.
///
/// The owner must call `release()` when it is done with the browser. There is no `deinit`: a main-actor class cannot
/// touch its window and view from a plain deinit, and `isolated deinit` needs a newer runtime than the macOS 14 floor.
/// `release()` is safe to call more than once.
@MainActor
public final class HiddenBrowser: NSObject, BrowserSurface {
    /// A desktop Safari user agent, so sites serve their normal pages.
    public static let safariLikeUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    /// How many hidden views exist right now (0 or 1 per browser). Read by the no-cost test.
    public private(set) static var liveInstances = 0

    private static let viewSize = CGSize(width: 1280, height: 900)
    private static let cornerOrigin = CGPoint(x: -1279, y: -899)

    /// Called after the browser drops its view, whether by `release()` or by the idle timeout.
    public var onRelease: (@MainActor () -> Void)?

    private let dataStoreID: UUID
    private let userAgent: String
    private let config: PageReadiness.Config
    private let idleTimeout: Duration

    private(set) var webView: WKWebView?
    private var window: NSPanel?
    /// The hidden window, for tests that pin how it is set up.
    var windowForTesting: NSWindow? { window }
    private var monitor: ReadinessMonitor?
    private var idleTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    /// The navigation whose callbacks count. Callbacks for any other (superseded) navigation are ignored.
    private var currentNavigation: WKNavigation?

    /// The load in progress: it ends when `finish` is called once.
    private var pending: CheckedContinuation<LoadOutcome, Never>?
    private var watchTasks: [Task<Void, Never>] = []
    /// Set when the policy refuses something during the load, so the failure that follows reports the real reason.
    private var refusal: LoadOutcome?
    /// Whether the current navigation has committed. One that stops loading without committing was same-document.
    private var committed = false
    private var quietWatching = false
    private var urlObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?

    public init(
        dataStoreID: UUID,
        userAgent: String = HiddenBrowser.safariLikeUA,
        readiness: PageReadiness.Config = .standard,
        idleTimeout: Duration = .seconds(300)
    ) {
        self.dataStoreID = dataStoreID
        self.userAgent = userAgent
        self.config = readiness
        self.idleTimeout = idleTimeout
    }

    /// Removes the website data stored under `dataStoreID`. Release the browser first.
    /// A store that was never opened has nothing to clear (and asking WebKit to remove it crashes), so it is skipped.
    public static func clearData(dataStoreID: UUID) async throws {
        // WebKit's own main run loop is set up when the first WebKit object is made; asking for stores before that
        // crashes. A configuration is enough to set it up, and it makes no store or process.
        _ = WKWebViewConfiguration()
        guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(dataStoreID) else { return }
        // A released view lets go of its data store a moment later, so a store that is still in use is retried.
        var attempts = 0
        while true {
            do { return try await WKWebsiteDataStore.remove(forIdentifier: dataStoreID) } catch {
                attempts += 1
                if attempts >= 30 { throw error }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // MARK: BrowserSurface

    public var currentURL: URL? { webView?.url }
    public var title: String? { webView?.title }

    /// The one host and port that may be local now: of the page the user approved, or the one `goBack` returns to. Any
    /// other local address is refused (ruling R21).
    private var approvedOrigin: String?
    /// What the lookups of this load said, by host.
    private var lookedUp: [String: Bool] = [:]
    /// Counts loads, so a lookup that ends after its load was replaced changes nothing.
    private var loadNumber = 0
    static let localRefusedMessage = "Local network addresses are not opened without asking."

    /// Lets the loopback host (127.0.0.1, localhost) through the local-network guard, for the tests' local server. Only
    /// tests set it; the app never does.
    var allowLocalNetworkForTests = false
    /// Tests put their own name lookup here.
    var resolver: NetworkTarget.Resolver?

    private func startLoad(approving url: URL?) {
        approvedOrigin = url.flatMap(NetworkTarget.origin(of:))
        lookedUp = [:]
        loadNumber += 1
    }

    /// `resolve` also looks a name up; without it only written addresses count.
    private func isRefusedLocal(_ url: URL, resolve: Bool) async -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if let approvedOrigin, NetworkTarget.origin(of: url) == approvedOrigin { return false }
        if allowLocalNetworkForTests && (host == "127.0.0.1" || host == "localhost") { return false }
        if NetworkTarget.isLocalLiteral(url) { return true }
        guard resolve else { return false }
        if let known = lookedUp[host] { return known }
        let number = loadNumber
        let local = await NetworkTarget.isLocal(url, resolver: resolver)
        if number == loadNumber { lookedUp[host] = local }
        return local
    }

    public func load(_ url: URL, approvedLocal: Bool) async -> LoadOutcome {
        guard Self.isWebURL(url) else { return .refused(Self.refusedMessage) }
        startLoad(approving: approvedLocal ? url : nil)
        let view = makeViewIfNeeded()
        return await navigate { view.load(URLRequest(url: url)) }
    }

    public func goBack() async -> LoadOutcome {
        guard let view = webView, view.canGoBack else { return .failed(Self.noPreviousPage) }
        // The page behind passed this check when it was first opened.
        startLoad(approving: view.backForwardList.backItem?.url)
        return await navigate { view.goBack() }
    }

    /// The failure `goBack` reports when there is nothing to go back to.
    nonisolated static let noPreviousPage = "There is no previous page."

    /// Runs `script` in an isolated content world: it sees the page's DOM but has its own globals and prototypes, so
    /// the page can neither see nor tamper with the scripts' state. (The readiness observer stays in the page world
    /// on purpose, because it has to watch the page's own timers and requests.)
    public func evaluate(_ script: String) async throws -> JSONValue {
        try await run(script, world: Self.scriptWorld)
    }

    /// Runs `script` in the page's own world, as the page's scripts see things. For tests that read page globals.
    func evaluateInPage(_ script: String) async throws -> JSONValue {
        try await run(script, world: .page)
    }

    private static let scriptWorld = WKContentWorld.world(name: "bismuth")

    private func run(_ script: String, world: WKContentWorld) async throws -> JSONValue {
        let view = makeViewIfNeeded()
        scheduleIdleRelease()
        let result = try await view.evaluateJavaScript(script, in: nil, contentWorld: world)
        return Self.jsonValue(result)
    }

    public func snapshot(width: Int) async -> Data? {
        guard let view = webView else { return nil }
        scheduleIdleRelease()
        let snapshotConfig = WKSnapshotConfiguration()
        // The width is in points; asking for width / scale captures about `width` pixels directly.
        let scale = window?.backingScaleFactor ?? NSScreen.screens.first?.backingScaleFactor ?? 2
        snapshotConfig.snapshotWidth = NSNumber(value: Double(width) / Double(scale))
        guard let image = try? await view.takeSnapshot(configuration: snapshotConfig),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let box = ImageBox(cgImage)
        // Scaling and JPEG encoding run off the main actor.
        return await Task.detached(priority: .utility) { Self.encodeJPEG(box.image, width: width) }.value
    }

    public func stop() {
        webView?.stopLoading()
        currentNavigation = nil
        finish(.failed("Stopped."))
    }

    /// Closes the window and drops the view. The next call creates it again.
    public func release() {
        idleTask?.cancel()
        idleTask = nil
        finish(.failed("The browser was released."))
        currentNavigation = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        guard let view = webView else { return }
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        urlObservation = nil
        loadingObservation = nil
        monitor?.remove(from: view.configuration.userContentController)
        view.removeFromSuperview()
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
        monitor = nil
        webView = nil
        Self.liveInstances -= 1
        onRelease?()
    }

    // MARK: Navigation

    private static let refusedMessage = "Only http and https pages are opened."

    private static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// Starts a navigation and suspends until the page is ready, timed out, or failed.
    private func navigate(_ start: () -> WKNavigation?) async -> LoadOutcome {
        finish(.failed("Another page was opened."))
        webView?.stopLoading()
        currentNavigation = nil
        refusal = nil
        committed = false
        quietWatching = false
        monitor?.noteActivity()
        scheduleIdleRelease()
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<LoadOutcome, Never>) in
            pending = continuation
            currentNavigation = start()
            watchTasks.append(Task { [weak self, timeout = config.timeout] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                self.webView?.stopLoading()
                self.finish(.timedOut)
            })
        }
        scheduleIdleRelease()
        return outcome
    }

    /// Ends the load in progress, once.
    private func finish(_ outcome: LoadOutcome) {
        for task in watchTasks { task.cancel() }
        watchTasks.removeAll()
        guard let continuation = pending else { return }
        pending = nil
        continuation.resume(returning: outcome)
    }

    /// After the navigation finishes, polls until the page has been quiet for the quiet window.
    private func waitForQuiet() {
        quietWatching = true
        let quiet = config.quietWindow
        watchTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let monitor = self.monitor else { return }
                if monitor.quietFor() >= quiet { self.finish(.loaded); return }
                try? await Task.sleep(for: .milliseconds(25))
            }
        })
    }

    private func scheduleIdleRelease() {
        idleTask?.cancel()
        guard webView != nil else { idleTask = nil; return }
        idleTask = Task { [weak self, idleTimeout] in
            try? await Task.sleep(for: idleTimeout)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    // MARK: View

    private func makeViewIfNeeded() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: dataStoreID)
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // The page is never shown, but it must keep running as if it were.
        configuration.preferences.inactiveSchedulingPolicy = .none
        let monitor = ReadinessMonitor()
        monitor.install(in: configuration.userContentController)

        let frame = CGRect(origin: .zero, size: Self.viewSize)
        let view = WKWebView(frame: frame, configuration: configuration)
        view.customUserAgent = userAgent
        view.navigationDelegate = self
        view.uiDelegate = self

        let window = HiddenWindow(contentRect: CGRect(origin: .zero, size: Self.viewSize),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        // A panel, not a plain window: a plain window is not placed in another window's native full-screen Space (it
        // stays `isOnActiveSpace == false` and is occluded), and WebKit then throttles the page to 0 frames/s and 1
        // tick/s. A non-activating panel with `.fullScreenAuxiliary` joins that Space, so the page keeps running.
        // The level stays `.normal`: raising it measured no different. `hidesOnDeactivate` would hide the panel
        // whenever Bismuth is not the active app.
        // Nearly transparent, and only one corner pixel on a screen. WebKit counts a window as visible once any part
        // of it is on screen, and throttles pages in windows that are not. A far off-screen window is throttled.
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.window = window
        placeWindow()
        window.orderFrontRegardless()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.placeWindow() } }

        // A same-document navigation never commits or finishes, so loading state is the only sign that it is done.
        urlObservation = view.observe(\.url) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sameDocumentCheck() }
        }
        loadingObservation = view.observe(\.isLoading) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sameDocumentCheck() }
        }

        self.webView = view
        self.monitor = monitor
        Self.liveInstances += 1
        return view
    }

    /// A navigation that stops loading without ever committing stayed inside the document (an anchor, or a
    /// `pushState` entry), which reports no `didFinish`; the page is as ready as it will be once it is quiet.
    private func sameDocumentCheck() {
        guard pending != nil, currentNavigation != nil, !committed, !quietWatching,
              let view = webView, !view.isLoading else { return }
        monitor?.noteActivity()
        waitForQuiet()
    }

    // MARK: Window placement

    /// A window that never takes focus, so showing it cannot disturb the user's windows.
    private final class HiddenWindow: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private func placeWindow() {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let frame = Self.windowFrame(screens: screens.map(\.frame), visibleFrame: primary.visibleFrame, size: Self.viewSize)
        window?.setFrame(frame, display: false)
    }

    /// Where to put the hidden window: a frame of `size` whose corner covers exactly one pixel of `visibleFrame` (the
    /// primary screen's frame without the Dock and menu bar), so the pixel is not under the Dock. `screens[0]` is the
    /// primary display. Each of the four corners is tried and the one that overlaps the other displays least wins, so
    /// the window reaches into another display only when every corner would.
    nonisolated static func windowFrame(screens: [CGRect], visibleFrame: CGRect, size: CGSize) -> CGRect {
        let others = screens.dropFirst()
        let corners: [CGRect] = [
            // Window's top-right pixel on the visible area's bottom-left pixel, then the other three corners.
            CGRect(x: visibleFrame.minX + 1 - size.width, y: visibleFrame.minY + 1 - size.height, width: size.width, height: size.height),
            CGRect(x: visibleFrame.maxX - 1, y: visibleFrame.minY + 1 - size.height, width: size.width, height: size.height),
            CGRect(x: visibleFrame.minX + 1 - size.width, y: visibleFrame.maxY - 1, width: size.width, height: size.height),
            CGRect(x: visibleFrame.maxX - 1, y: visibleFrame.maxY - 1, width: size.width, height: size.height),
        ]
        func overlap(_ rect: CGRect) -> CGFloat {
            others.reduce(0) { total, other in
                let hit = rect.intersection(other)
                return total + (hit.isNull ? 0 : hit.width * hit.height)
            }
        }
        return corners.min { overlap($0) < overlap($1) } ?? corners[0]
    }

    // MARK: Conversion

    private static func jsonValue(_ value: Any?) -> JSONValue {
        switch value {
        case nil, is NSNull: return .null
        case let string as String: return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let array as [Any?]: return .array(array.map(jsonValue))
        case let object as [String: Any?]: return .object(object.mapValues(jsonValue))
        default: return .null
        }
    }

    /// Wraps a `CGImage` to cross to the encoding task; CoreGraphics images are immutable.
    private struct ImageBox: @unchecked Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// Scales to `width` pixels wide and encodes JPEG at quality 0.6.
    nonisolated private static func encodeJPEG(_ image: CGImage, width: Int) -> Data? {
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension HiddenBrowser: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        guard let url = navigationAction.request.url else { return .cancel }
        if Self.isWebURL(url) {
            let number = loadNumber
            if await isRefusedLocal(url, resolve: isMainFrame) {
                if isMainFrame, number == loadNumber {
                    refusal = .refused(Self.localRefusedMessage)
                    // WebKit reports no failure for a load whose first request is cancelled, so it ends here.
                    if !committed { finish(.refused(Self.localRefusedMessage)) }
                }
                return .cancel
            }
            return .allow
        }
        if isMainFrame {
            refusal = .refused(Self.refusedMessage)
            return .cancel
        }
        // Frames inside a page may use the local schemes that carry their own content.
        return ["about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard navigationResponse.isForMainFrame else { return .allow }
        let attachment = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        if attachment || !navigationResponse.canShowMIMEType {
            refusal = .failed("Downloads are not opened.")
            return .cancel
        }
        return .allow
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        if navigation === currentNavigation { committed = true; monitor?.noteActivity() }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        guard navigation === currentNavigation else { return }
        monitor?.noteActivity()
        waitForQuiet()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        failed(navigation, error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        failed(navigation, error)
    }

    /// Ends the load when the current navigation fails. A cancelled navigation that nothing refused is a superseded
    /// one, so it is ignored.
    private func failed(_ navigation: WKNavigation?, _ error: Error) {
        guard navigation === currentNavigation else { return }
        if refusal == nil, (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return }
        finish(refusal ?? .failed(error.localizedDescription))
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failed("The page crashed."))
    }
}

extension HiddenBrowser: WKUIDelegate {
    /// Pop-ups open in the same view. A pop-up opened during a load takes over that load.
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, Self.isWebURL(url) {
            let navigation = webView.load(navigationAction.request)
            if pending != nil { currentNavigation = navigation; refusal = nil; monitor?.noteActivity() }
        }
        return nil
    }
}
