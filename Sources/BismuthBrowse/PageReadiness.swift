import Foundation
import WebKit

/// Decides when a page is ready: the navigation finished, then a quiet window passed with no new network activity
/// and no node added to or removed from the page. An injected observer script reports the activity.
public enum PageReadiness {
    /// How long to wait. Tests shorten both.
    public struct Config: Sendable, Equatable {
        /// How long the page must stay quiet after it finishes loading.
        public var quietWindow: Duration
        /// How long to wait for the whole load before giving up.
        public var timeout: Duration

        public init(quietWindow: Duration, timeout: Duration) {
            self.quietWindow = quietWindow
            self.timeout = timeout
        }

        /// 500 ms of quiet, and a 15 s timeout.
        public static let standard = Config(quietWindow: .milliseconds(500), timeout: .seconds(15))
    }

    static let messageName = "bismuthReadiness"

    /// The observer script, loaded once from the module's resources.
    static let scriptSource: String = {
        guard let url = Bundle.module.url(forResource: "readiness", withExtension: "js", subdirectory: "Scripts"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()
}

/// Tracks when the page last did something. The observer script's messages feed it.
@MainActor
final class ReadinessMonitor {
    private let clock = ContinuousClock()
    private(set) var lastActivity: ContinuousClock.Instant

    init() { lastActivity = clock.now }

    /// Notes that the page did something (a navigation step, a resource, a DOM change).
    func noteActivity() { lastActivity = clock.now }

    /// How long the page has been quiet.
    func quietFor() -> Duration { clock.now - lastActivity }

    /// Adds the observer script and its message handler to `controller`. The handler holds the readiness weakly, and
    /// `remove(from:)` takes it out again so the content controller does not keep anything alive.
    func install(in controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: PageReadiness.scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(WeakHandler(self), name: PageReadiness.messageName)
    }

    func remove(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: PageReadiness.messageName)
        controller.removeAllUserScripts()
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: ReadinessMonitor?
        init(_ target: ReadinessMonitor) { self.target = target }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated { target?.noteActivity() }
        }
    }
}
