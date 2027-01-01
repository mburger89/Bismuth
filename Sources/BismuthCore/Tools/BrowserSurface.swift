import Foundation

/// How a navigation ended.
public enum LoadOutcome: Equatable, Sendable {
    /// The page finished loading and then went quiet.
    case loaded
    /// The page never went quiet within the timeout.
    case timedOut
    /// The load failed, with a short reason.
    case failed(String)
    /// The URL was not opened, with the reason to show.
    case refused(String)
}

/// The browser the web tools drive. It has no WebKit in it, so a live pane or a test can stand in for the hidden one.
@MainActor
public protocol BrowserSurface: AnyObject {
    /// Opens `url` and waits until the page is ready. `approvedLocal`: the person let this call open a local address.
    func load(_ url: URL, approvedLocal: Bool) async -> LoadOutcome
    /// Goes back one page and waits until it is ready.
    func goBack() async -> LoadOutcome
    /// Runs a script in the current page and returns its result.
    func evaluate(_ script: String) async throws -> JSONValue
    /// A JPEG (quality 0.6) of the page, scaled to `width` pixels wide.
    func snapshot(width: Int) async -> Data?
    var currentURL: URL? { get }
    var title: String? { get }
    /// Stops any load in progress.
    func stop()
}

public extension BrowserSurface {
    func load(_ url: URL) async -> LoadOutcome { await load(url, approvedLocal: false) }
}
