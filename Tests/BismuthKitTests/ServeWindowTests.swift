import BismuthCore
@testable import BismuthKit
import Carbon.OpenScripting
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A login item that records what it was asked and can be told to fail. Never touches the real login items.
private final class FakeLoginItem: LoginItemControlling, @unchecked Sendable {
    struct Failure: LocalizedError { var errorDescription: String? { "not allowed" } }
    private let lock = NSLock()
    private var registered = false
    private var fail = false
    private(set) var calls: [String] = []
    var approvalNeeded = false
    var needsApproval: Bool { approvalNeeded }
    var failUnregister = false
    var failing: Bool {
        get { lock.withLock { fail } }
        set { lock.withLock { fail = newValue } }
    }
    var isRegistered: Bool { lock.withLock { registered } }
    func register() throws {
        try lock.withLock {
            calls.append("register")
            if fail { throw Failure() }
            registered = true
        }
    }
    func unregister() throws {
        try lock.withLock {
            calls.append("unregister")
            if failUnregister { throw Failure() }
            registered = false
        }
    }
}

private func chatBody() -> String {
    #"{"model":"small-model","stream":true,"input":"hi"}"#
}

extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct ServeWindowTests {
        private func window(_ app: AppModel) throws -> TestWindow {
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: app) }
            window.tick()
            window.tick()
            return window
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func text(_ w: TestWindow, _ id: String) -> String? {
            guard let element = try? w.element(identifier: id) else { return nil }
            return element.value ?? element.label
        }

        @Test func closePolicyFollowsServing() {
            #expect(WindowClosePolicy.onClose(serving: true) == .closeWindowOnly)
            #expect(WindowClosePolicy.onClose(serving: false) == .shutDown)
        }

        @Test func aCloseWhileServingIsARealCloseThatKeepsTheApp() {
            // The window really closes, so the app must not end with it; with serving off the close ends the app as before.
            #expect(!WindowClosePolicy.onClose(serving: true).terminatesAfterLastWindowClosed)
            #expect(WindowClosePolicy.onClose(serving: false).terminatesAfterLastWindowClosed)
        }

        @Test func closeKeepsRunningWhilePhoneOn() {
            #expect(WindowClosePolicy.onClose(serving: false, phoneOn: true) == .closeWindowOnly)
            #expect(!WindowClosePolicy.onClose(serving: false, phoneOn: true).terminatesAfterLastWindowClosed)
            #expect(WindowClosePolicy.onClose(serving: true, phoneOn: false) == .closeWindowOnly)
            #expect(WindowClosePolicy.onClose(serving: false, phoneOn: false) == .shutDown)
            // Switching one off brings the window back only when the other is off too.
            #expect(WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: false, shutdownStarted: false))
            #expect(!WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: false, shutdownStarted: false,
                                                               phoneOn: true))
            #expect(!WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: false, shutdownStarted: false,
                                                               serving: true))
        }

        @Test func servingStoppedReopensOnlyAfterTheWindowWasClosedForServing() {
            #expect(WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: false, shutdownStarted: false))
            // A headless or login launch never had a window: stopping serving must not invent one.
            #expect(!WindowClosePolicy.reopensOnServingStopped(closedWhileServing: false, shuttingDown: false, shutdownStarted: false))
            #expect(!WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: true, shutdownStarted: false))
            #expect(!WindowClosePolicy.reopensOnServingStopped(closedWhileServing: true, shuttingDown: false, shutdownStarted: true))
        }

        @Test func aDockClickOpensAWindowOnlyWhenNoneIsOpen() {
            #expect(WindowClosePolicy.reopensOnDockClick(windowOpen: false, shutdownStarted: false))
            #expect(!WindowClosePolicy.reopensOnDockClick(windowOpen: true, shutdownStarted: false))
            #expect(!WindowClosePolicy.reopensOnDockClick(windowOpen: false, shutdownStarted: true))
        }

        @Test func launchKindDetection() {
            func login() -> NSAppleEventDescriptor {
                let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                                   transactionID: AETransactionID(kAnyTransactionID))
                event.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
                return event
            }
            let plain = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            #expect(LaunchKind.current(arguments: ["Bismuth"], appleEvent: nil) == .normal)
            #expect(LaunchKind.current(arguments: ["Bismuth"], appleEvent: plain) == .normal)
            #expect(LaunchKind.current(arguments: ["Bismuth", "--headless"], appleEvent: nil) == .headless)
            #expect(LaunchKind.current(arguments: ["Bismuth"], appleEvent: login()) == .login)
            #expect(LaunchKind.current(arguments: ["Bismuth", "--login"], appleEvent: nil) == .login)
        }

        @Test func loginLaunchOpensTheWindowUnlessServing() {
            #expect(LaunchKind.opensWindow(.normal, serving: false))
            #expect(LaunchKind.opensWindow(.normal, serving: true))
            #expect(!LaunchKind.opensWindow(.headless, serving: false))
            #expect(LaunchKind.opensWindow(.login, serving: false))
            #expect(!LaunchKind.opensWindow(.login, serving: true))
        }

        @Test func statusLineShowsGeneratingClientAndStopStops() async throws {
            try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await host.start()
                f.app.serveHost = host
                defer { host.stop(); f.app.serveHost = nil }
                let w = try window(f.app)
                #expect(!has(w, "serve.stop"))
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: chatBody()))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                try await w.runUntil { has(w, "serve.stop") }
                #expect(text(w, "serve.window.status") == "Serving \u{B7} Codex is generating")
                try w.click(w.element(identifier: "serve.stop"))
                _ = try #require(await c.read(until: "interrupted"))
                #expect(await waitUntil { host.activity.entries.first?.outcome == .stoppedInBismuth })
                try await w.runUntil { !has(w, "serve.stop") }
            }
        }

        @Test func titleIslandSurvivesRedrawAndASecondWindow() async throws {
            try await withFixture { f in
                let w = try window(f.app)
                #expect(has(w, "island.title"))
                // MetalUI's TestWindow cannot hide and show a window (`orderOut` lives in main.swift): the real hide/show is a hands-on check.
                w.window.setNeedsRedraw(); w.tick(); w.tick()
                #expect(has(w, "island.title") && has(w, "island.sidebar") && has(w, "island.chat"))
                // A second window over the same model (a reopen after a close) builds the same shell.
                let again = try window(f.app)
                #expect(has(again, "island.title") && has(again, "model-picker"))
            }
        }

        @Test func chatShowsWaitingForClient() async throws {
            try await withFixture(script: ["tokens": ["Hello"], "delayMs": 1]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let session = try #require(f.app.current)
                let w = try window(f.app)
                #expect(!has(w, "waiting-for-client"))
                let codex = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
                #expect(await f.app.turnLine.take(codex))
                session.send("hi")
                #expect(await waitUntil { session.waitingFor == "Codex" })
                try await w.runUntil { has(w, "waiting-for-client") }
                #expect(text(w, "waiting-for-client") == "Waiting for Codex\u{2026}")
                f.app.turnLine.release(codex.id)
                #expect(await waitUntil { session.isGenerating == false })
                try await w.runUntil { !has(w, "waiting-for-client") }
            }
        }

        @Test func pickShowsWaitingForClient() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                let small = try f.model(AppFixture.small)
                let w = try window(f.app)
                #expect(!has(w, "pick-waiting-for"))
                let codex = EngineTurnLine.Holder(id: UUID(), label: "Codex", isChat: false)
                #expect(await f.app.turnLine.take(codex))
                let pick = Task { await f.app.select(model: small) }
                #expect(await waitUntil { f.app.pickWaitingFor == "Codex" })
                try await w.runUntil { has(w, "pick-waiting-for") }
                #expect(text(w, "pick-waiting-for") == "Waiting for Codex\u{2026}")
                f.app.turnLine.release(codex.id)
                await pick.value
                #expect(f.app.loadedModelID == small.id)
                try await w.runUntil { !has(w, "pick-waiting-for") }
            }
        }

        @Test func loadedForBadgeShowsAndClears() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try window(f.app)
                #expect(!has(w, "loaded-for"))
                f.app.loadedForClient = "Codex"
                try await w.runUntil { has(w, "loaded-for") }
                #expect(text(w, "loaded-for") == "Loaded for Codex")
                f.app.loadedForClient = nil
                try await w.runUntil { !has(w, "loaded-for") }
            }
        }


        @Test func terminationGateOrdersShutdowns() {
            var quitTwice = TerminationGate()
            #expect(quitTwice.quit() == .startShutdown)
            #expect(quitTwice.quit() == .wait)
            #expect(quitTwice.finished() == .init(replyToQuit: true, closeWindow: false))
            #expect(quitTwice.quit() == .endNow)

            var closeThenQuit = TerminationGate()
            #expect(closeThenQuit.close() == .startShutdown)
            #expect(closeThenQuit.quit() == .wait)
            #expect(closeThenQuit.finished() == .init(replyToQuit: true, closeWindow: false))

            var closeOnly = TerminationGate()
            #expect(!closeOnly.started)
            #expect(closeOnly.close() == .startShutdown && closeOnly.started)
            #expect(closeOnly.finished() == .init(replyToQuit: false, closeWindow: true))
            #expect(closeOnly.quit() == .endNow)
        }

        @Test func shutdownRunsOnceForConcurrentCallers() async throws {
            try await withFixture { f in
                _ = try await f.app.startServing(port: 0, requiredKey: nil)
                var stops = 0
                f.app.onServingStopped = { stops += 1 }
                #expect(!f.app.isShuttingDown)
                async let first: Void = f.app.shutdown()
                async let second: Void = f.app.shutdown()
                _ = await (first, second)
                await f.app.shutdown()
                #expect(f.app.shutdownRuns == 1)
                #expect(f.app.isShuttingDown)
                #expect(stops == 1)
            }
        }

        @Test func failedBindIsNotServing() async throws {
            try await withFixture { f in
                let first = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await first.start()
                defer { first.stop() }
                _ = try? await f.app.startServing(port: port, requiredKey: nil)
                #expect(f.app.serveHost != nil)
                #expect(!f.app.isServing)
                f.app.stopServing()
                _ = try await f.app.startServing(port: 0, requiredKey: nil)
                #expect(f.app.isServing)
                f.app.stopServing()
            }
        }

        @Test func stoppingServingCallsBack() async throws {
            try await withFixture { f in
                var calls = 0
                f.app.onServingStopped = { calls += 1 }
                f.app.stopServing()
                #expect(calls == 0, "nothing was running")
                _ = try await f.app.startServing(port: 0, requiredKey: nil)
                _ = try await f.app.startServing(port: 0, requiredKey: nil)
                #expect(calls == 0, "a restart is not a stop")
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
                #expect(calls == 1)
                #expect(f.app.serveHost == nil)
            }
        }

        @Test func loginItemErrorsAreVisible() async throws {
            try await withFixture { f in
                let fake = FakeLoginItem()
                f.app.loginItem = fake
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                fake.approvalNeeded = true
                f.app.setOpenAtLogin(true)
                await f.app.flushServe()
                #expect(f.app.serveSettings.openAtLogin)
                #expect(f.app.loginItemError?.contains("System Settings") == true)
                fake.failUnregister = true
                f.app.setOpenAtLogin(false)
                await f.app.flushServe()
                #expect(f.app.loginItemError?.contains("not allowed") == true)
            }
        }

        @Test func openAtLoginTogglesTheLoginItem() async throws {
            try await withFixture { f in
                let fake = FakeLoginItem()
                f.app.loginItem = fake
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                f.app.setOpenAtLogin(true)
                await f.app.flushServe()
                #expect(fake.isRegistered && f.app.serveSettings.openAtLogin && f.app.loginItemError == nil)
                f.app.setOpenAtLogin(false)
                await f.app.flushServe()
                #expect(!fake.isRegistered && !f.app.serveSettings.openAtLogin)
                // A refusal leaves the flag off and says why.
                fake.failing = true
                f.app.setOpenAtLogin(true)
                await f.app.flushServe()
                #expect(!f.app.serveSettings.openAtLogin)
                #expect(f.app.loginItemError?.contains("not allowed") == true)
                // Turning serving off while it is on unregisters.
                fake.failing = false
                f.app.setOpenAtLogin(true)
                await f.app.flushServe()
                #expect(fake.isRegistered)
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
                #expect(!fake.isRegistered && !f.app.serveSettings.openAtLogin)
            }
        }
    }
}
