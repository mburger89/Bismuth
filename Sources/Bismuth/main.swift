import AppKit
import BismuthCore
import BismuthKit
import Foundation
import MetalUI

// Bismuth: chat with local models. The engine helper (`bismuth-engine`) is spawned on first use and stopped on quit.
// BISMUTH_DATA_DIR replaces Application Support; BISMUTH_FRAME_TIMING=1 writes MetalUI's frame timing there on SIGTERM.

let environment = ProcessInfo.processInfo.environment
let home = FileManager.default.homeDirectoryForCurrentUser

// A missing helper is not fatal: the first model load reports it in the top bar.
let engineURL = EngineLocator.engineURL() ?? URL(fileURLWithPath: "/nonexistent/bismuth-engine")
let model = AppModel(
    engine: EngineClient(executable: engineURL),
    catalog: ModelCatalog(roots: .standard(home: home), cacheFile: BismuthPaths.catalogCacheFile(),
                          projectorIndex: ProjectorIndex(file: BismuthPaths.projectorsDirectory().appendingPathComponent("index.json"))),
    chatsLoader: { ChatStore(directory: BismuthPaths.chatsDirectory()) },
    settings: SettingsStore(file: BismuthPaths.settingsFile()),
    budget: makeMemoryBudget(),
    budgetProvider: { makeMemoryBudget() },
    mlxEngine: EngineLocator.mlxEngineURL())

// The saved Glass setting applies before the first frame (`start()` reads settings.json later, off the main thread).
model.adoptSavedGlass(SettingsStore.savedGlass(in: BismuthPaths.settingsFile()))

let app = try App()
app.lightTheme = .bismuthLight
app.darkTheme = .bismuthDark
// `--headless` (the terminal client's launch): no window and no Dock icon until the user opens Bismuth normally.
let headless = CommandLine.arguments.dropFirst().contains("--headless")

// Settings (the app menu's Settings…, ⌘, and the sidebar's gear): one window, fronted when asked for again.
let settingsWindow = SettingsWindowController { title, size, minSize, root in
    try app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { settingsWindowElement(root) }
}
model.openSettingsWindow = { settingsWindow.open(app: model) }

// Found-server notifications: only from a real .app (never under `swift run` or tests). The poster is the notification
// center's (weak) delegate and holds the notifier weakly, so this owner keeps both alive for the app's lifetime.
@MainActor final class FoundNotificationOwner {
    static var poster: UserNotificationPoster?
    static var notifier: FoundServerNotifier?
}
if FoundNotifyPolicy.canNotify(bundleURL: Bundle.main.bundleURL, environment: environment) {
    MainActor.assumeIsolated {
        let poster = UserNotificationPoster()
        let notifier = FoundNotificationWiring.makeNotifier(model: model, poster: poster)
        poster.attach(notifier)
        // The delegate and categories now, before the app finishes launching: a banner click that launched the app (or one
        // left from an earlier run) is delivered only to a delegate that is already set. No authorization is asked here.
        poster.activate()
        FoundNotificationOwner.poster = poster
        FoundNotificationOwner.notifier = notifier
        model.announceFound = { servers in Task { @MainActor in await notifier.announce(servers) } }
    }
}
// The benchmark reads MetalUI's frame timing, written on SIGTERM. Without the flag nothing is installed.
var frameTimingTerm: DispatchSourceSignal?
var frameTimingDump: URL?
var mainWindow: Window?
/// The user closed the window while serving (so stopping the server brings one back). Headless and login launches never set it.
var windowClosedWhileServing = false
var gate = TerminationGate()

// The updater starts only in a real bundled app that has an https feed and a public key (never under `swift run` or in tests).
// An update installs only on quit or through the banner's "Restart to update", both after the normal shutdown below
// (`runShutdown`, through the same `gate` as a quit) has stopped the helper.
let updateModel = UpdateModel()
let sparkleDriver = SparkleDriver()
/// Callers of the update path waiting for the one shutdown to finish.
var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
let updateController = UpdateController(driver: sparkleDriver, model: updateModel, busySessions: {
    model.runningChatIDs.union(model.awaitingApprovalChatIDs).count
}, shutdown: {
    await withCheckedContinuation { continuation in
        switch gate.prepareForUpdate() {
        case .startShutdown: shutdownWaiters.append(continuation); runShutdown()
        case .wait: shutdownWaiters.append(continuation)
        case .endNow: continuation.resume()
        }
    }
}, mayRestart: { await model.mayQuit() })
sparkleDriver.controller = updateController
sparkleDriver.feedURLOverride = UpdateFeedPolicy.override(info: Bundle.main.infoDictionary ?? [:], environment: environment)
let updatesEnabled = updateController.start(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary ?? [:], environment: environment)
model.updates = updatesEnabled ? updateModel : nil

app.commands {
    if updatesEnabled {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates\u{2026}") { updateController.checkForUpdates() }
                .disabled(updateModel.isBusy)
                .accessibilityIdentifier("menu-check-updates")
        }
    }
    CommandGroup(replacing: .appSettings) {
        Button("Settings\u{2026}") { model.openSettingsWindow?() }
            .keyboardShortcut(",")
            .accessibilityIdentifier("menu-settings")
    }
}

/// Stops the helper and everything else, once. A quit or a close that arrives meanwhile waits for it (`TerminationGate`).
@MainActor func runShutdown() {
    settingsWindow.close()
    Task { @MainActor in
        await model.shutdown()
        let done = gate.finished()
        for waiter in shutdownWaiters { waiter.resume() }
        shutdownWaiters = []
        updateController.applicationWillQuit()
        if done.replyToQuit { app.replyToTerminateRequest(true) } else if done.closeWindow { mainWindow?.close() }
    }
}

/// Opens the main window and makes the app a regular one (Dock icon, menu bar). A second call while it is open does nothing.
@MainActor func openMainWindow() {
    if mainWindow != nil {
        app.activationPolicy = .regular
        return
    }
    do {
        let window = try app.openWindow(title: "Bismuth", size: Size(width: Pixels(1100), height: Pixels(750)),
                                        minSize: Size(width: Pixels(700), height: Pixels(450)),
                                        windowStyle: .hiddenTitleBar) {
            rootView(app: model)
        }
        mainWindow = window
        windowClosedWhileServing = false
        // While a window is open MetalUI's default stands: its last close ends the app.
        app.terminatesAfterLastWindowClosed = true
        app.activationPolicy = .regular
        // Closing the window while serving is a real close and the app stays (the flag is lowered just for that close). With
        // serving off it stops the helper first, so no `bismuth-engine` outlives the app, and the app ends with its window.
        window.onCloseRequest = {
            let action = WindowClosePolicy.onClose(serving: model.isServing, phoneOn: model.isPhoneOn)
            switch action {
            case .closeWindowOnly:
                // A question in a window that goes could never be answered.
                model.answerQuit(false)
                settingsWindow.close()
                app.terminatesAfterLastWindowClosed = action.terminatesAfterLastWindowClosed
                mainWindow = nil
                windowClosedWhileServing = true
                return .now
            case .shutDown:
                if model.hasUnsavedChats, !gate.started {
                    Task { @MainActor in
                        if await model.mayQuit(), gate.close() == .startShutdown { runShutdown() }
                    }
                    return .cancel
                }
                switch gate.close() {
                case .startShutdown: runShutdown(); return .cancel
                case .wait: return .cancel
                case .endNow: return .now
                }
            }
        }
        if frameTimingDump == nil {
            frameTimingDump = FrameTimingRecorder.install(on: window, environment: environment)
            if let dumpURL = frameTimingDump, let timing = window.frameTiming {
                signal(SIGTERM, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
                source.setEventHandler {
                    MainActor.assumeIsolated { try? FrameTimingRecorder.write(timing, to: dumpURL) }
                    exit(0)
                }
                source.resume()
                frameTimingTerm = source
            }
        }
    } catch {
        FileHandle.standardError.write(Data("bismuth: could not open the window: \(error)\n".utf8))
    }
}

/// A one-line diagnostic on stderr, only with BISMUTH_DIAG=1 (the live test reads it).
func diagnose(_ line: String) {
    guard environment["BISMUTH_DIAG"] == "1" else { return }
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

// The quit question is in the main window, so that has to be up and in front: it may be closed, minimised or hidden. A file
// panel or another sheet would keep the question from showing, so the first time it is closed (as Cancel).
model.presentQuitQuestion = { closingOthers in
    openMainWindow()
    if closingOthers {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        }
    }
    mainWindow?.makeKeyAndOrderFront()
    app.activate()
    return mainWindow != nil
}

// A quit (⌘Q, the Dock's Quit) stops the helper first whatever the windows are, open or none. Without this the walk over the
// windows would ask the main window, which closes without stopping anything while serving.
app.onTerminateRequest = {
    // A chat that can't be saved: one more try, then the person is asked, in the window.
    if model.hasUnsavedChats, !model.isShuttingDown, !gate.started {
        Task { @MainActor in
            guard await model.mayQuit() else { return app.replyToTerminateRequest(false) }
            switch gate.quit() {
            case .startShutdown: runShutdown()
            case .wait: break
            case .endNow: app.replyToTerminateRequest(true)
            }
        }
        return .later
    }
    switch gate.quit() {
    case .startShutdown: runShutdown(); return .later
    case .wait: return .later
    case .endNow: return .now
    }
}
// Serving stopped while no window is open: open one again rather than leave an app with nothing to see.
// The terminal client's `quit` ends the app through the same gate as ⌘Q (headless too: the terminate request is not window-based).
model.onQuit = { app.terminate() }
model.onServingStopped = {
    if WindowClosePolicy.reopensOnServingStopped(closedWhileServing: windowClosedWhileServing, shuttingDown: model.isShuttingDown, shutdownStarted: gate.started, phoneOn: model.isPhoneOn, serving: model.isServing) { openMainWindow(); app.activate() }
}

// A normal launch opens the window; a login launch (the launch Apple event says so, or `--login`) opens none and keeps the Dock icon.
// The Apple event is only current while the launch finishes, so the decision is made there and nowhere earlier.
var launchDecided = false
var launchObserver: NSObjectProtocol?
@MainActor func decideLaunch() {
    guard !launchDecided else { return }
    launchDecided = true
    switch LaunchKind.current(arguments: CommandLine.arguments, appleEvent: NSAppleEventManager.shared().currentAppleEvent) {
    case .headless:
        break
    case .login:
        app.activationPolicy = .regular
        // The serve settings load asynchronously: the window opens only when serving is off.
        Task { @MainActor in
            let serving = await model.savedServeEnabled()
            let opens = LaunchKind.opensWindow(.login, serving: serving || model.isPhoneOn)
            diagnose("bismuth: login, serving=\(serving), windows=\(opens ? 1 : 0)")
            if opens && !model.isShuttingDown && !gate.started { openMainWindow() }
        }
    case .normal:
        diagnose("bismuth: normal, windows=1")
        openMainWindow()
    }
}
if headless {
    app.activationPolicy = .accessory
    diagnose("bismuth: headless, windows=0")
} else {
    launchObserver = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { decideLaunch() }
    }
}
// A Dock click, a Finder open or `open -a` while running: show the window (and the Dock icon) if it is not up.
app.onReopen = { _ in
    guard WindowClosePolicy.reopensOnDockClick(windowOpen: mainWindow != nil, shutdownStarted: gate.started) else { return }
    openMainWindow()
    app.activate()
    diagnose("bismuth: reopen, windows=\(mainWindow == nil ? 0 : 1)")
}

// Lists chats and models off the main thread, then reloads the last model when it is still there, online and fits.
// With BISMUTH_AUTOPILOT_MODEL and _PROMPT set (dev hook), it then picks that model, sends the prompt, and with
// BISMUTH_AUTOPILOT_QUIT=1 writes the frame timing, stops the helper and exits (status 1 when no reply came).
Task { @MainActor in
    await model.start()
    guard let autopilot = AutopilotConfig(environment: environment) else { return }
    let replied = await model.runAutopilot(autopilot)
    guard autopilot.quit else { return }
    if let dumpURL = frameTimingDump, let timing = mainWindow?.frameTiming { try? FrameTimingRecorder.write(timing, to: dumpURL) }
    await model.shutdown()
    exit(replied ? 0 : 1)
}
app.run()
