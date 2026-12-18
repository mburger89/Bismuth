/// What closing the main window does. While the server is on, the app keeps running; otherwise everything shuts down.
public enum WindowClosePolicy {
    public enum Action: Equatable, Sendable {
        /// Stop the helper first, then close the window and end the app.
        case shutDown
        /// Close the window for real and keep the app (and its Dock icon) running.
        case closeWindowOnly

        /// The value of `App.terminatesAfterLastWindowClosed` to set before this close goes ahead. It is `false` only for the
        /// window-less stretch of a serving app, so every other path keeps MetalUI's default of ending with the last window.
        public var terminatesAfterLastWindowClosed: Bool { self == .shutDown }
    }

    /// While serving or while phone access is on the app keeps running without its window.
    public static func onClose(serving: Bool, phoneOn: Bool = false) -> Action { serving || phoneOn ? .closeWindowOnly : .shutDown }

    /// Serving (or phone access) stopped: open a window again if the user closed it meanwhile and the app is not on its way
    /// out. Nothing comes back while the other of the two still keeps the app running.
    /// (A headless or login launch never had a window and gets none.)
    public static func reopensOnServingStopped(closedWhileServing: Bool, shuttingDown: Bool, shutdownStarted: Bool,
                                               phoneOn: Bool = false, serving: Bool = false) -> Bool {
        closedWhileServing && !shuttingDown && !shutdownStarted && !phoneOn && !serving
    }

    /// A Dock click, a Finder open or `open -a`: open the main window if none is open and the app is not on its way out.
    public static func reopensOnDockClick(windowOpen: Bool, shutdownStarted: Bool) -> Bool {
        !windowOpen && !shutdownStarted
    }
}

/// Who may end the app and when, so a second quit (or a quit after a window close) never cuts a running shutdown short.
/// One shutdown runs; later requests wait for it, and only once it has finished is ending the app immediate.
public struct TerminationGate: Equatable, Sendable {
    public enum Action: Equatable, Sendable { case startShutdown, wait, endNow }

    /// What to do when the running shutdown finishes: answer a pending quit, or close the window that started it.
    public struct Completion: Equatable, Sendable {
        public var replyToQuit: Bool
        public var closeWindow: Bool
    }

    private enum Phase: Equatable, Sendable { case idle, running, done }
    private var phase = Phase.idle
    private var quitRequested = false
    private var updateRequested = false

    public init() {}

    /// A shutdown has begun (or finished): background work such as showing the window again must not start.
    public var started: Bool { phase != .idle }

    /// ⌘Q or the Dock's Quit. The caller answers `.later` for `.startShutdown` and `.wait`.
    public mutating func quit() -> Action {
        quitRequested = true
        return advance()
    }

    /// The window's close while serving is off.
    public mutating func close() -> Action { advance() }

    /// An update is about to install: the same one shutdown as a quit, but it answers nothing when it finishes (no quit is
    /// pending and the window stays), because the updater ends the app itself right after. A quit that arrives meanwhile still
    /// gets its answer.
    public mutating func prepareForUpdate() -> Action {
        updateRequested = true
        return advance()
    }

    private mutating func advance() -> Action {
        switch phase {
        case .idle: phase = .running; return .startShutdown
        case .running: return .wait
        case .done: return .endNow
        }
    }

    /// The shutdown finished.
    public mutating func finished() -> Completion {
        phase = .done
        return Completion(replyToQuit: quitRequested, closeWindow: !quitRequested && !updateRequested)
    }
}
