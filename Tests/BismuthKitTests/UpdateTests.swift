@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Sparkle
import Testing

@MainActor
final class FakeUpdateDriver: UpdateDriving {
    var automaticChecks = true
    var lastUpdateCheckDate: Date?
    var events: [String] = []
    var startCount = 0
    func start() throws { startCount += 1; events.append("start") }
    func checkForUpdates() { events.append("check") }
    func installNow() { events.append("installNow") }
    func installOnQuit() { events.append("installOnQuit") }
}

private let appURL = URL(fileURLWithPath: "/Applications/Bismuth.app")
private let validKey = Data(repeating: 7, count: 32).base64EncodedString()
private var goodInfo: [String: Any] { ["SUFeedURL": "https://mburger89.github.io/Bismuth/appcast.xml", "SUPublicEDKey": validKey] }

@MainActor
private func started(_ driver: FakeUpdateDriver = FakeUpdateDriver(), shutdown: @escaping @MainActor () async -> Void = {})
    -> (UpdateController, UpdateModel, FakeUpdateDriver) {
    let model = UpdateModel()
    let controller = UpdateController(driver: driver, model: model, now: { Date(timeIntervalSince1970: 1_800_000_000) }, shutdown: shutdown)
    #expect(controller.start(bundleURL: appURL, info: goodInfo, environment: [:]))
    return (controller, model, driver)
}

@MainActor
private func text(_ window: TestWindow, _ id: String) -> String? { (try? window.element(identifier: id)).flatMap { $0.value ?? $0.label } }

private let notes = "## 0.2.0\n\n- Faster **startup**\n- Fixes a crash"

@MainActor
@Suite struct UpdateTests {
    @Test func lastCheckIsLoadedFromTheEngineAtStart() async throws {
        let driver = FakeUpdateDriver()
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        driver.lastUpdateCheckDate = when
        let (_, model, _) = started(driver)
        #expect(model.lastCheck == when)
        #expect(UpdatesSection.lastChecked(model).hasPrefix("Last checked"))
        let (_, fresh, _) = started()
        #expect(fresh.lastCheck == nil)
        #expect(UpdatesSection.lastChecked(fresh) == "Not checked yet")
    }

    @Test func releaseNotesFollowTheItemsFormat() {
        let md = "## 0.2.0\n\n- Faster **startup**\n- A <b>literal</b>"
        #expect(ReleaseNotesFormat.text(md, format: "markdown") == md)
        #expect(ReleaseNotesFormat.text(md, format: "plain-text") == md)
        let html = "<h2>0.2.0</h2><p>Fast &amp; <b>small</b>.</p><ul><li>Faster startup</li><li>Fixes a &lt;crash&gt;</li></ul><script>alert(1)</script>"
        let text = ReleaseNotesFormat.text(html, format: "html")
        #expect(text == "0.2.0\n\nFast & small.\n\n- Faster startup\n- Fixes a <crash>", "\(text ?? "nil")")
        #expect(ReleaseNotesFormat.text("<p>No format</p>", format: nil) == "No format")
        #expect(ReleaseNotesFormat.text(nil, format: "html") == nil)
        #expect(ReleaseNotesFormat.format(forMIMEType: "text/markdown") == "markdown")
        #expect(ReleaseNotesFormat.format(forMIMEType: "text/html") == nil)
    }

    @Test func releaseBuildIgnoresTheFeedOverride() {
        let env = ["BISMUTH_UPDATE_FEED_URL": "https://example.test/appcast.xml"]
        #expect(UpdateFeedPolicy.override(info: [:], environment: env) == "https://example.test/appcast.xml")
        #expect(UpdateFeedPolicy.override(info: ["BismuthReleaseBuild": false], environment: env) == "https://example.test/appcast.xml")
        #expect(UpdateFeedPolicy.override(info: ["BismuthReleaseBuild": true], environment: env) == nil)
        #expect(UpdateFeedPolicy.override(info: [:], environment: [:]) == nil)
        #expect(UpdateFeedPolicy.override(info: [:], environment: ["BISMUTH_UPDATE_FEED_URL": "not a url"]) == nil)
        #expect(UpdateFeedPolicy.override(info: [:], environment: ["BISMUTH_UPDATE_FEED_URL": "file:///etc/passwd"]) == nil)
    }


    // MARK: Views (a fixture app with the update model set)

    private func settingsWindow(_ f: AppFixture) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: SettingsWindowController.windowSize.width, height: Pixels(800))) {
            settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
        }
        w.tick(); w.tick()
        return w
    }

    private func openUpdatesTab(_ f: AppFixture) async throws -> TestWindow {
        let w = try settingsWindow(f)
        try await w.runUntil { has(w, "settings.tab.updates") }
        try w.click(w.element(identifier: "settings.tab.updates"))
        try await w.runUntil { has(w, "settings-update-section") }
        return w
    }

    private func mainWindow(_ f: AppFixture) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) { rootView(app: f.app) }
        w.tick(); w.tick()
        return w
    }

    private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

    @Test func foundUpdateShowsBannerOnlyWhenReady() async throws {
        try await withFixture { f in
            let (controller, model, _) = started()
            f.app.updates = model
            let window = try mainWindow(f)
            #expect(!has(window, "update-banner"))
            controller.updateFound(version: "0.2.0", notes: notes)
            controller.downloadProgress(0.5)
            window.tick()
            #expect(!has(window, "update-banner"))   // downloading is quiet
            controller.readyToInstall(version: "0.2.0")
            for _ in 0..<3 { window.tick() }
            #expect(text(window, "update-banner-title") == "Bismuth 0.2.0 is ready")
            _ = try window.element(identifier: "update-restart")
        }
    }

    @Test func noUpdaterMeansNoBannerAndNoTab() async throws {
        try await withFixture { f in
            #expect(f.app.updates == nil)
            let window = try mainWindow(f)
            #expect(!has(window, "update-banner"))
            let w = try settingsWindow(f)
            try await w.runUntil { has(w, "settings.tab.appearance") }
            #expect(!has(w, "settings.tab.updates"))
        }
    }

    @Test func notesOpenOverTheChatAndClose() async throws {
        try await withFixture { f in
            let (controller, model, _) = started()
            f.app.updates = model
            let window = try mainWindow(f)
            controller.updateFound(version: "0.2.0", notes: notes)
            controller.readyToInstall(version: "0.2.0")
            for _ in 0..<3 { window.tick() }
            #expect(!has(window, "update-notes"))
            try window.click(window.element(identifier: "update-show-notes"))
            for _ in 0..<5 { window.tick() }
            #expect(text(window, "update-notes-title") == "What's new in Bismuth 0.2.0")
            _ = try window.element(label: "Fixes a crash")
            try window.click(window.element(identifier: "update-notes-close"))
            for _ in 0..<3 { window.tick() }
            #expect(!has(window, "update-notes"))
        }
    }

    @Test func noUpdateTakesNoRoomAboveTheChatList() async throws {
        try await withFixture { f in
            let chat = ChatSummary(id: UUID(), title: "chat", updatedAt: Date())
            @MainActor func rowTop() throws -> Float {
                let window = try mainWindow(f)
                f.app.chatList = [chat]
                for _ in 0..<3 { window.tick() }
                return try window.element(identifier: "chat-row-\(chat.id)").frame.minY.value
            }
            let without = try rowTop()
            f.app.updates = started().1
            #expect(try rowTop() == without)
        }
    }

    @Test func theChatListStartsBelowTheBanner() async throws {
        try await withFixture { f in
            let (controller, model, _) = started()
            f.app.updates = model
            controller.readyToInstall(version: "0.2.0")
            let window = try mainWindow(f)
            f.app.chatList = (0..<60).map { ChatSummary(id: UUID(), title: "chat \($0)", updatedAt: Date()) }
            for _ in 0..<3 { window.tick() }
            let bottom = try window.element(identifier: "update-banner").frame.maxY.value
            window.scroll(at: Point(x: Pixels(160), y: Pixels(400)), byDeltaX: 0, deltaY: -230)
            for _ in 0..<3 { window.tick() }
            let rows = try window.elements { $0.identifier?.hasPrefix("chat-row-") == true && $0.visibleFrame.size.height.value > 0 }
            let cut = rows.filter { $0.visibleFrame.size.height.value < $0.frame.size.height.value - 1 }
            #expect(!cut.isEmpty, "scrolled")
            let top = try #require(rows.map(\.visibleFrame.minY.value).min())
            #expect(top >= bottom - 0.5, "rows from \(top), banner to \(bottom)")
        }
    }

    @Test func confirmationShowsInTheBanner() async throws {
        try await withFixture { f in
            let model = UpdateModel()
            let controller = UpdateController(driver: FakeUpdateDriver(), model: model, busySessions: { 2 })
            controller.start(bundleURL: appURL, info: goodInfo, environment: [:])
            controller.readyToInstall(version: "0.2.0")
            f.app.updates = model
            let window = try mainWindow(f)
            for _ in 0..<3 { window.tick() }
            try window.click(window.element(identifier: "update-restart"))
            for _ in 0..<3 { window.tick() }
            #expect(text(window, "update-restart-confirm-text") == "2 chats are still replying. Restarting stops them.")
            try window.click(window.element(identifier: "update-restart-cancel"))
            for _ in 0..<3 { window.tick() }
            #expect(!has(window, "update-restart-confirm"))
            _ = try window.element(identifier: "update-restart")
        }
    }

    @Test func updatesTabIsLastAndShowsTheControls() async throws {
        try await withFixture { f in
            let (_, model, _) = started()
            f.app.updates = model
            let w = try await openUpdatesTab(f)
            #expect(text(w, "settings-update-last-checked") == "Not checked yet")
            _ = try w.element(identifier: "settings-update-automatic")
            _ = try w.element(identifier: "settings-update-check")
            // Last: its frame sits right of every other tab's.
            let updates = try w.element(identifier: "settings.tab.updates").frame
            for id in ["models", "permissions", "mcp", "serve", "phone", "appearance"] {
                #expect(try w.element(identifier: "settings.tab.\(id)").frame.minX < updates.minX, "\(id)")
            }
        }
    }

    @Test func feedErrorIsQuietAndShownInSettings() async throws {
        try await withFixture { f in
            let (controller, model, _) = started()
            f.app.updates = model
            let window = try mainWindow(f)
            controller.checkStarted()
            controller.failed(message: "The network connection was lost.")
            #expect(model.state == .error(message: "The network connection was lost."))
            for _ in 0..<3 { window.tick() }
            #expect(!has(window, "update-banner") && !has(window, "update-notes"))
            let sw = try await openUpdatesTab(f)
            let status = try #require(text(sw, "settings-update-status"))
            #expect(status.hasPrefix("Couldn\u{2019}t check for updates ("))
            // A waiting update survives a later failed check.
            controller.readyToInstall(version: "0.2.0")
            controller.failed(message: "offline")
            #expect(model.readyVersion == "0.2.0")
            controller.noUpdate()
            #expect(model.readyVersion == "0.2.0")
        }
    }

    @Test func settingsDriveTheEngine() async throws {
        try await withFixture { f in
            let driver = FakeUpdateDriver()
            let (controller, model, _) = started(driver)
            defer { withExtendedLifetime(controller) {} }
            f.app.updates = model
            let w = try await openUpdatesTab(f)
            for _ in 0..<3 { w.tick() }
            try w.click(w.element(identifier: "settings-update-automatic"))
            w.tick()
            #expect(!driver.automaticChecks && !model.automaticChecks)
            try w.click(w.element(identifier: "settings-update-check"))
            #expect(driver.events.last == "check")
        }
    }

    /// An update installed while a reply runs goes through the one quit shutdown: the install only happens after it finished.
    @Test func installNowWaitsForTheShutdown() async throws {
        let driver = FakeUpdateDriver()
        let shutdownFinished = Latch()
        let (controller, _, _) = started(driver, shutdown: {
            await shutdownFinished.wait()
            driver.events.append("shutdown finished")
        })
        controller.readyToInstall(version: "0.2.0")
        controller.restartToUpdate()
        for _ in 0..<100 { await Task.yield() }
        #expect(!driver.events.contains("installNow"), "install must wait for the shutdown")
        await shutdownFinished.open()
        for _ in 0..<100 where !driver.events.contains("installNow") { await Task.yield() }
        #expect(driver.events.suffix(2) == ["shutdown finished", "installNow"])
    }

    @Test func quitInstallsOnlyAfterTheShutdownHook() async throws {
        let (controller, _, driver) = started()
        controller.readyToInstall(version: "0.2.0")
        #expect(!driver.events.contains("installOnQuit"))
        controller.applicationWillQuit()   // the quit path calls this once the shutdown finished
        #expect(driver.events.last == "installOnQuit")
        let (c2, _, d2) = started()
        c2.applicationWillQuit()
        #expect(!d2.events.contains("installOnQuit"))
    }

    @Test func updateShutdownAnswersNoQuitAndClosesNoWindow() {
        var gate = TerminationGate()
        #expect(gate.prepareForUpdate() == .startShutdown)
        #expect(gate.quit() == .wait)   // a quit meanwhile waits for the same shutdown
        #expect(gate.finished() == TerminationGate.Completion(replyToQuit: true, closeWindow: false))
        var alone = TerminationGate()
        #expect(alone.prepareForUpdate() == .startShutdown)
        #expect(alone.prepareForUpdate() == .wait)
        #expect(alone.finished() == TerminationGate.Completion(replyToQuit: false, closeWindow: false))
        #expect(alone.quit() == .endNow)   // the updater's own terminate, after the shutdown
    }




    @Test func quitWithoutReadyUpdateInstallsNothing() async throws {
        let (controller, _, driver) = started()
        controller.applicationWillQuit()
        #expect(!driver.events.contains("installOnQuit"))
    }

    @Test func restartRunsShutdownThenInstalls() async throws {
        let driver = FakeUpdateDriver()
        let (controller, model, _) = started(driver, shutdown: { driver.events.append("shutdown") })
        controller.restartToUpdate()   // nothing ready yet: ignored
        for _ in 0..<20 { await Task.yield() }
        #expect(!driver.events.contains("shutdown"))
        controller.readyToInstall(version: "0.2.0")
        model.restartToUpdate()
        for _ in 0..<50 where !driver.events.contains("installNow") { await Task.yield() }
        #expect(driver.events.suffix(2) == ["shutdown", "installNow"])
        // The shutdown's own quit hook must not take the install-on-quit path while restarting.
        controller.applicationWillQuit()
        #expect(!driver.events.contains("installOnQuit"))
    }




    @Test func startPolicyRejectsNonHTTPSFeeds() {
        for feed in ["http://example.test/appcast.xml", "ftp://example.test/appcast.xml", "file:///x", "https://", "https:///appcast.xml", "not a url", ""] {
            var info = goodInfo
            info["SUFeedURL"] = feed
            #expect(!UpdateStartPolicy.canStart(bundleURL: appURL, info: info, environment: [:]), "\(feed)")
        }
    }

    @Test func startPolicyAcceptsHTTPS() {
        #expect(UpdateStartPolicy.canStart(bundleURL: appURL, info: goodInfo, environment: [:]))
    }

    @Test func updaterNotStartedOutsideBundle() async throws {
        let driver = FakeUpdateDriver()
        let controller = UpdateController(driver: driver, model: UpdateModel())
        // swift run / debug binary: not a .app.
        #expect(!controller.start(bundleURL: URL(fileURLWithPath: "/x/.build/debug"), info: goodInfo, environment: [:]))
        // Bundle without a key (dev or ad hoc build), without a feed, with a blank key.
        #expect(!controller.start(bundleURL: appURL, info: ["SUFeedURL": goodInfo["SUFeedURL"]!], environment: [:]))
        #expect(!controller.start(bundleURL: appURL, info: ["SUPublicEDKey": validKey], environment: [:]))
        #expect(!controller.start(bundleURL: appURL, info: ["SUFeedURL": "https://x/a.xml", "SUPublicEDKey": " "], environment: [:]))
        // Placeholder, short and non-base64 keys are no key.
        for bad in ["REPLACE_AT_BUNDLE_TIME", "abc=", Data(repeating: 1, count: 31).base64EncodedString()] {
            #expect(!controller.start(bundleURL: appURL, info: ["SUFeedURL": "https://x/a.xml", "SUPublicEDKey": bad], environment: [:]), "\(bad)")
        }
        // Under a test runner, even a complete bundle does not start.
        #expect(!controller.start(bundleURL: appURL, info: goodInfo, environment: ["XCTestConfigurationFilePath": "/t"]))
        #expect(!controller.started)
        #expect(driver.startCount == 0)
        #expect(controller.start(bundleURL: appURL, info: goodInfo, environment: [:]))
        #expect(driver.startCount == 1)
        // The test process itself is not a bundled app: the real bundle never qualifies.
        #expect(!UpdateStartPolicy.canStart(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary ?? [:],
                                            environment: ProcessInfo.processInfo.environment))
    }


    @Test func foundUpdateDecisionCoversEveryStage() {
        #expect(UpdateFoundDecision.decide(stage: .notDownloaded, informationOnly: false) == .download)
        #expect(UpdateFoundDecision.decide(stage: .downloaded, informationOnly: false) == .download)
        // A resumed prepared installer must never be answered "install" (that relaunches at once).
        #expect(UpdateFoundDecision.decide(stage: .installing, informationOnly: false) == .holdAsReady)
        for stage in [SPUUserUpdateStage.notDownloaded, .downloaded, .installing] {
            #expect(UpdateFoundDecision.decide(stage: stage, informationOnly: true) == .dismiss)
        }
    }

    @Test func cycleErrorsAreMapped() {
        #expect(UpdateCycleError.message(nil) == nil)
        let none = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
        #expect(UpdateCycleError.message(none) == nil)
        let feed = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                           userInfo: [NSLocalizedDescriptionKey: "offline"])
        #expect(UpdateCycleError.message(feed) == "offline")
    }

    @Test func backgroundCycleRecordsLastCheckAndQuietFailure() {
        let (controller, model, _) = started()
        #expect(model.lastCheck == nil)
        controller.cycleFinished(errorMessage: nil)
        #expect(model.lastCheck != nil && model.lastFailure == nil)
        controller.cycleFinished(errorMessage: "offline")
        #expect(model.lastFailure != nil)
        #expect(model.state == .error(message: "offline"))
        controller.cycleFinished(errorMessage: nil)
        #expect(model.lastFailure == nil && model.state == .idle)
    }

    @Test func restartAsksWhenASessionIsBusy() async {
        let driver = FakeUpdateDriver()
        var busy = 1
        let model = UpdateModel()
        let controller = UpdateController(driver: driver, model: model, busySessions: { busy }, shutdown: { driver.events.append("shutdown") })
        controller.start(bundleURL: appURL, info: goodInfo, environment: [:])
        controller.readyToInstall(version: "0.2.0")
        model.restartToUpdate()
        for _ in 0..<30 { await Task.yield() }
        #expect(model.confirmingRestart && model.busySessionCount == 1)
        #expect(!driver.events.contains("shutdown"), "nothing stops before the user confirms")
        model.cancelRestart()
        #expect(!model.confirmingRestart)
        for _ in 0..<30 { await Task.yield() }
        #expect(!driver.events.contains("shutdown") && !driver.events.contains("installNow"))
        model.restartToUpdate()
        model.confirmRestart()
        for _ in 0..<50 where !driver.events.contains("installNow") { await Task.yield() }
        #expect(driver.events.suffix(2) == ["shutdown", "installNow"])
        // Idle sessions: restarts directly.
        busy = 0
        let d2 = FakeUpdateDriver()
        let m2 = UpdateModel()
        let c2 = UpdateController(driver: d2, model: m2, busySessions: { busy }, shutdown: { d2.events.append("shutdown") })
        c2.start(bundleURL: appURL, info: goodInfo, environment: [:])
        c2.readyToInstall(version: "0.2.0")
        m2.restartToUpdate()
        for _ in 0..<50 where !d2.events.contains("installNow") { await Task.yield() }
        #expect(!m2.confirmingRestart)
        #expect(d2.events.suffix(2) == ["shutdown", "installNow"])
    }


    @Test func droppedPreparedUpdateClearsBannerAndRestartRecovers() async {
        let driver = FakeUpdateDriver()
        let (controller, model, _) = started(driver)
        controller.readyToInstall(version: "0.2.0")
        controller.restartToUpdate()
        for _ in 0..<50 where !driver.events.contains("installNow") { await Task.yield() }
        controller.preparedUpdateDropped()
        #expect(model.readyVersion == nil && model.state == .idle)
        controller.readyToInstall(version: "0.3.0")
        controller.restartToUpdate()   // not stuck in "restarting"
        for _ in 0..<50 where driver.events.filter({ $0 == "installNow" }).count < 2 { await Task.yield() }
        #expect(driver.events.filter { $0 == "installNow" }.count == 2)
    }

    @Test func checkWhileReadyShowsTheReadyUpdate() {
        let (controller, model, driver) = started()
        controller.updateFound(version: "0.2.0", notes: notes)
        controller.readyToInstall(version: "0.2.0")
        let checks = driver.events.filter { $0 == "check" }.count
        controller.checkForUpdates()
        #expect(model.showingNotes)
        #expect(driver.events.filter { $0 == "check" }.count == checks, "Sparkle would refuse a check while a session is waiting")
    }

    @Test func cancelledTerminationThenRestartWorks() async {
        let driver = FakeUpdateDriver()
        let (controller, _, _) = started(driver)
        controller.readyToInstall(version: "0.2.0")
        controller.restartToUpdate()
        for _ in 0..<50 where !driver.events.contains("installNow") { await Task.yield() }
        controller.restartToUpdate()   // still restarting: ignored
        for _ in 0..<20 { await Task.yield() }
        #expect(driver.events.filter { $0 == "installNow" }.count == 1)
        controller.restartAborted()    // termination was cancelled
        controller.restartToUpdate()
        for _ in 0..<50 where driver.events.filter({ $0 == "installNow" }).count < 2 { await Task.yield() }
        #expect(driver.events.filter { $0 == "installNow" }.count == 2)
    }

    @Test func staleAutomaticBlockIsDroppedAndReplyWins() {
        let driver = SparkleDriver(defaults: UserDefaults(suiteName: "bismuth-update-\(UUID().uuidString)")!)
        let model = UpdateModel()
        let controller = UpdateController(driver: FakeUpdateDriver(), model: model)
        driver.controller = controller
        let calls = Calls()
        // Automatic block, then a newer manual reply: the reply is used, the block never.
        driver.holdImmediateInstall { calls.add("block") }
        driver.holdReadyReply { calls.add("reply \($0 == .install)") }
        driver.installNow()
        #expect(calls.list == ["reply true"])
        // An aborted automatic session: the block is dead, installNow does nothing.
        let other = SparkleDriver(defaults: UserDefaults(suiteName: "bismuth-update-\(UUID().uuidString)")!)
        other.controller = controller
        model.state = .readyToInstall(version: "0.2.0")
        other.holdImmediateInstall { calls.add("dead block") }
        other.automaticSessionEnded()
        other.installNow()
        #expect(!calls.list.contains("dead block"))
        #expect(model.readyVersion == nil, "the banner goes with the dead block")
    }

    @Test func informationOnlyUpdateStaysOffered() {
        let (controller, model, _) = started()
        controller.updateFound(version: "1.0.0", notes: nil)
        controller.cycleFinished(errorMessage: nil)
        #expect(model.state == .available(version: "1.0.0", notes: nil))
    }
}

actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if isOpen { return }; await withCheckedContinuation { waiters.append($0) } }
    func open() { isOpen = true; for w in waiters { w.resume() }; waiters = [] }
}

final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var list: [String] { lock.withLock { items } }
}
