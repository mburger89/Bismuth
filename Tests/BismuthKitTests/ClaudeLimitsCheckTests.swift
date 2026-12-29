@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A stand-in `claude` in the fixture's own folder: signed in, of `version`, and answering each check as `answer` says.
@MainActor
struct FakeClaude {
    let log: URL
    private let folder: URL

    init(_ f: AppFixture, version: String = "2.1.358 (Claude Code)", loggedIn: Bool = true, versionShell: String? = nil) throws {
        folder = f.root.appendingPathComponent("claude-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        log = folder.appendingPathComponent("checks")
        let script = """
        #!/bin/sh
        case "$*" in
          "auth status") echo '{"loggedIn":\(loggedIn)}'; exit 0;;
          "--version") . '\(folder.path)/version.sh'; exit 0;;
        esac
        read line; echo "$$" >> '\(log.path)'
        . '\(folder.path)/answer.sh'
        """
        let file = folder.appendingPathComponent("claude")
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try self.version(versionShell ?? "echo '\(version)'")
        try answer(Self.limits(41))
        let data = f.app.dataDirectory, home = f.root, path = folder.path
        f.app.makeLauncher = { AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: []) }
    }

    /// The shell `claude --version` runs.
    func version(_ text: String) throws {
        try (text + "\n").write(to: folder.appendingPathComponent("version.sh"), atomically: true, encoding: .utf8)
    }

    static func limits(_ percent: Int) -> String {
        #"{"rate_limits":{"limits":[{"kind":"session","percent":\#(percent),"resets_at":"2099-12-26T02:10:00+00:00"}]}}"#
    }

    /// The shell that runs once the message has been read.
    func shell(_ text: String) throws {
        try (text + "\n").write(to: folder.appendingPathComponent("answer.sh"), atomically: true, encoding: .utf8)
    }

    func answer(_ report: String, after: String = "") throws {
        try shell("""
        \(after)
        echo '{"type":"assistant","message":{"model":"<synthetic>","content":[]},"local_command_run":{"command":"usage","args":""},"usage_report":\(report)}'
        echo '{"type":"result","is_error":false,"num_turns":0,"result":"private"}'
        read line
        """)
    }

    /// The process ids of the checks started.
    var checks: [Int32] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
    }
}

extension ProcessSuites {
    @Suite(.serialized) @MainActor struct ClaudeLimitsCheckTests {
        private func ready(_ f: AppFixture, version: String = "2.1.358 (Claude Code)", loggedIn: Bool = true) async throws -> FakeClaude {
            let claude = try FakeClaude(f, version: version, loggedIn: loggedIn)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            await f.app.claudeVersionKnown()
            return claude
        }

        private var checked: (AppModel) -> Date? { { $0.agentLimitsChecked[.claude] } }

        private func page(_ f: AppFixture) async throws -> TestWindow {
            let w = try TestWindow(size: Size(width: Pixels(840), height: Pixels(1200))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick()
            w.tick()
            try await w.runUntil { has(w, "settings.tab.agents") }
            try w.click(w.element(identifier: "settings.tab.agents"))
            w.tick()
            try await w.runUntil { has(w, "settings.agents.claude.status") }
            return w
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func says(_ w: TestWindow, _ id: String) -> String? {
            let element = try? w.element(identifier: id)
            return element?.value ?? element?.label
        }

        private func settle(_ w: TestWindow, seconds: Double = 0.5) async throws {
            for _ in 0..<Int(seconds * 20) { w.tick(); try await Task.sleep(for: .milliseconds(50)) }
        }

        @Test func aCheckIsAFullReportAndAtMostOneRuns() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                f.app.noteLimits(AgentLimitsReport([AgentLimit(name: "Weekly Opus limit", percent: 3)], full: false), of: .claude)
                #expect(f.app.limitsAreStale(.claude))
                async let first: Void = f.app.checkClaudeLimits()
                async let second: Void = f.app.checkClaudeLimits()
                _ = await (first, second)
                #expect(claude.checks.count == 1)
                #expect(f.app.limits(of: .claude).map(\.name) == ["5-hour limit"])
                #expect(checked(f.app) != nil && !f.app.limitsAreStale(.claude) && !f.app.isCheckingClaudeLimits)
                #expect(f.app.limitsAreStale(.claude, now: Date().addingTimeInterval(301)))
            }
        }

        @Test func openingSettingsTwiceAsksOnceAndCheckNowAsksAgain() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                let w = try await page(f)
                try await w.runUntil { has(w, "settings.agents.claude.limit.0") }
                try w.click(w.element(identifier: "settings.tab.models"))
                w.tick()
                try w.click(w.element(identifier: "settings.tab.agents"))
                try await settle(w)
                #expect(claude.checks.count == 1)
                #expect(!has(w, "settings.agents.claude.limits.note"))
                let button = try w.element(identifier: "settings.agents.claude.limits.check")
                #expect(button.label == "Check Claude\u{2019}s limits now")
                #expect(button.hint?.hasPrefix("Check Claude\u{2019}s limits now. Last checked ") == true)
                try w.click(button)
                try await w.runUntil { claude.checks.count == 2 && !f.app.isCheckingClaudeLimits }
                // One that fails says so and keeps the rows.
                try claude.answer("null")
                try w.click(w.element(identifier: "settings.agents.claude.limits.check"))
                try await w.runUntil { says(w, "settings.agents.claude.limits.state") == "Couldn\u{2019}t check just now" }
                #expect(has(w, "settings.agents.claude.limit.0"))
            }
        }

        @Test func anOlderVersionKeepsTodaysWords() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f, version: "2.1.357 (Claude Code)")
                let w = try await page(f)
                await f.app.checkClaudeLimits()
                try await settle(w)
                #expect(claude.checks.isEmpty && !f.app.limitsAreStale(.claude))
                #expect(!has(w, "settings.agents.claude.limits.check"))
                #expect(says(w, "settings.agents.claude.limits.note")
                        == "No limits reported yet. Claude\u{2019}s arrive with its next reply.")
            }
        }

        @Test func noLimitsIsNotAFailureAndDrawsNoRing() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                // An answer without a report, as with an API key.
                try claude.shell("""
                echo '{"type":"assistant","message":{"model":"<synthetic>","content":[]},"local_command_run":{"command":"usage","args":""}}'
                echo '{"type":"result","is_error":false,"num_turns":0}'
                read line
                """)
                let w = try await page(f)
                try await w.runUntil { checked(f.app) != nil && !f.app.isCheckingClaudeLimits }
                try await settle(w)
                #expect(says(w, "settings.agents.claude.limits.note")?.hasPrefix("No limits reported. Last checked ") == true)
                #expect(!has(w, "settings.agents.claude.limits.state"))
                f.app.choose(ChatAgent(kind: .claude, model: "opus", modelName: ""))
                #expect(f.app.current?.ring == nil)
            }
        }

        /// A null `rate_limits` means Claude Code couldn't get them.
        @Test func nullRateLimitsWithNothingKnownSaysItCouldNotCheck() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                try claude.answer(#"{"rate_limits":null}"#)
                let w = try await page(f)
                try await w.runUntil { claude.checks.count == 1 && !f.app.isCheckingClaudeLimits }
                try await settle(w)
                #expect(says(w, "settings.agents.claude.limits.note") == "Couldn\u{2019}t check just now.")
                #expect(checked(f.app) == nil && has(w, "settings.agents.claude.limits.check"))
            }
        }

        @Test func theRingSaysWhenItWasLastChecked() async throws {
            try await withFixture(withModels: false) { f in
                _ = try await ready(f)
                f.app.choose(ChatAgent(kind: .claude, model: "opus", modelName: ""))
                await f.app.checkClaudeLimits()
                let at = try #require(checked(f.app))
                #expect(f.app.current?.ring?.percent == 41)
                #expect(f.app.current?.ring?.footer == LimitFigures.checked(at) + ".")
            }
        }

        @Test func afterAModelsAnswerItIsNotAskedAgain() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                try claude.shell(#"echo '{"type":"stream_event","event":{"type":"message_start"}}'; exec /bin/sleep 60"#)
                let w = try await page(f)
                try await w.runUntil { claude.checks.count == 1 && !f.app.isCheckingClaudeLimits }
                try await settle(w)
                #expect(says(w, "settings.agents.claude.limits.note")
                        == "Bismuth can\u{2019}t ask this Claude Code for its limits until Bismuth is restarted.")
                #expect(!has(w, "settings.agents.claude.limits.check") && !has(w, "settings.agents.claude.limits.state"))
                try claude.answer(FakeClaude.limits(1))
                f.app.setAgentsOn(false)
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                await f.app.claudeVersionKnown()
                await f.app.checkClaudeLimits()
                #expect(claude.checks.count == 1 && !f.app.limitsAreStale(.claude))
            }
        }

        @Test func notWithAgentsOffNorSignedOut() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f, loggedIn: false)
                await f.app.checkClaudeLimits()
                f.app.setAgentsOn(false)
                await f.app.checkClaudeLimits()
                #expect(claude.checks.isEmpty && !f.app.limitsAreStale(.claude))
            }
        }

        @Test func aReplyIsFollowedByACheckThatHoldsNothingUp() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                let gate = f.root.appendingPathComponent("answer-now")
                try claude.answer(FakeClaude.limits(41), after: "while [ ! -e '\(gate.path)' ]; do /bin/sleep 0.05; done")
                let script = AgentScript()
                f.app.makeConversation = { _, _ in ScriptedConversation(script) }
                f.app.choose(ChatAgent(kind: .claude, model: "opus", modelName: ""))
                let session = try #require(f.app.current)
                script.answer([])
                session.send("one")
                #expect(await waitUntil { script.sent.count == 1 })
                #expect(claude.checks.isEmpty)
                _ = session.submit("two", images: [])
                script.answer([.session("s"), .text("yes"), .finished])
                script.emit(.session("s"), .text("yes"), .finished)
                // Both replies end while the check is still waiting.
                #expect(await waitUntil { !session.isGenerating && script.sent.count == 2 })
                #expect(await waitUntil { claude.checks.count == 1 })
                #expect(f.app.isCheckingClaudeLimits)
                // A check during a reply.
                script.answer([])
                session.send("three")
                #expect(await waitUntil { script.sent.count == 3 })
                try Data().write(to: gate)
                #expect(await waitUntil { checked(f.app) != nil })
                #expect(session.isGenerating)
                script.emit(.finished)
                #expect(await waitUntil { !session.isGenerating })
                // Just checked: not again.
                try await Task.sleep(for: .milliseconds(500))
                #expect(claude.checks.count == 1)
            }
        }

        @Test func quittingEndsARunningCheck() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                try claude.shell("exec /bin/sleep 60")
                let check = Task { await f.app.checkClaudeLimits() }
                #expect(await waitUntil { claude.checks.count == 1 })
                let before = ContinuousClock.now
                await f.app.shutdown()
                await check.value
                #expect(ContinuousClock.now - before < .seconds(10))
                let pid = try #require(claude.checks.first)
                #expect(await waitUntil { kill(pid, 0) != 0 })
                #expect(checked(f.app) == nil && !f.app.isCheckingClaudeLimits)
                await f.app.checkClaudeLimits()
                #expect(claude.checks.count == 1)
            }
        }

        private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        /// When the fake's own 5-hour window starts again.
        private var resets: Date { date("2099-12-26T02:10:00Z") }

        private func hours(_ percent: Int?, _ at: Date?) -> AgentLimit { AgentLimit(name: "5-hour limit", percent: percent, resetsAt: at) }

        @discardableResult
        private func refused(_ f: AppFixture, until: Date?) -> UUID {
            let chat = UUID()
            f.app.setReached(ReachedLimit(kind: .claude, limit: hours(100, until)), of: chat)
            return chat
        }

        private func full(_ f: AppFixture, _ limits: [AgentLimit]) {
            f.app.noteLimits(AgentLimitsReport(limits, full: true), of: .claude)
        }

        @Test func aReportWithoutLimitsKeepsWhatIsKnown() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                f.app.noteLimits(AgentLimitsReport([hours(100, resets)], full: false), of: .claude)
                let chat = refused(f, until: resets)
                for report in [#"{"rate_limits":null}"#, "{}", #"{"rate_limits":{"limits":null}}"#] {
                    try claude.answer(report)
                    await f.app.checkClaudeLimits()
                    #expect(f.app.limits(of: .claude) == [hours(100, resets)], "\(report)")
                    #expect(f.app.limitReached(of: chat) != nil && checked(f.app) == nil, "\(report)")
                }
                // A refusal alone is kept too.
                f.app.agentLimits = [:]
                await f.app.checkClaudeLimits()
                #expect(f.app.limitReached(of: chat) != nil && checked(f.app) == nil)
                // An empty list clears the figures, never the refusal.
                f.app.noteLimits(AgentLimitsReport([hours(100, resets)], full: false), of: .claude)
                try claude.answer(#"{"rate_limits":{"limits":[]}}"#)
                await f.app.checkClaudeLimits()
                #expect(f.app.limits(of: .claude).isEmpty && checked(f.app) != nil)
                #expect(f.app.limitReached(of: chat) != nil)
            }
        }

        @Test func aFigureEndsAClaudeRefusalOnlyInALaterWindow() async throws {
            try await withFixture(withModels: false) { f in
                _ = try await ready(f)
                let chat = refused(f, until: resets)
                let weekly = AgentLimit(name: "Weekly limit", percent: 3, resetsAt: resets)
                for limits in [[weekly], [], [hours(41, resets)], [hours(41, resets.addingTimeInterval(0.5))],
                               [hours(41, resets.addingTimeInterval(60))], [hours(41, resets.addingTimeInterval(-7200))],
                               [hours(41, nil)], [hours(nil, resets.addingTimeInterval(7200))]] {
                    full(f, limits)
                    #expect(f.app.limitReached(of: chat) != nil, "\(limits)")
                }
                full(f, [hours(41, resets.addingTimeInterval(61))])
                #expect(f.app.limitReached(of: chat) == nil)
                var allowed = hours(nil, resets)
                allowed.endsRejection = true
                let other = refused(f, until: resets)
                f.app.noteLimits(AgentLimitsReport([allowed], full: false), of: .claude)
                #expect(f.app.limitReached(of: other) == nil)
                // Without a time of its own, only "allowed" ends it.
                let timeless = refused(f, until: nil)
                full(f, [hours(41, resets)])
                #expect(f.app.limitReached(of: timeless) != nil)
            }
        }

        @Test func afterAFailedCheckItWaitsFiveMinutesUnlessAsked() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f)
                try claude.answer("null")
                let w = try await page(f)
                try await w.runUntil { claude.checks.count == 1 && !f.app.isCheckingClaudeLimits }
                #expect(!f.app.limitsAreStale(.claude))
                #expect(f.app.limitsAreStale(.claude, now: Date().addingTimeInterval(301)))
                try w.click(w.element(identifier: "settings.tab.models"))
                w.tick()
                try w.click(w.element(identifier: "settings.tab.agents"))
                try await settle(w)
                #expect(claude.checks.count == 1)
                try w.click(w.element(identifier: "settings.agents.claude.limits.check"))
                try await w.runUntil { claude.checks.count == 2 && !f.app.isCheckingClaudeLimits }
            }
        }

        @Test func aHangingVersionDoesNotDelayReady() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try FakeClaude(f, version: "2.1.358", versionShell: "exec /bin/sleep 3; echo")
                f.app.setAgentsOn(true)
                let before = ContinuousClock.now
                await f.app.refreshAgents()
                #expect(f.app.agentStatus[.claude] == .ready)
                #expect(ContinuousClock.now - before < .seconds(2))
                let w = try await page(f)
                // The page checks once the version is known.
                #expect(claude.checks.isEmpty)
                try claude.version("echo 2.1.358")
                try await w.runUntil(timeout: .seconds(15)) { claude.checks.count == 1 }
            }
        }

        @Test func aVersionThatCannotBeReadKeepsTheButton() async throws {
            try await withFixture(withModels: false) { f in
                let claude = try await ready(f, version: "")
                let w = try await page(f)
                try await settle(w)
                #expect(has(w, "settings.agents.claude.limits.check") && claude.checks.isEmpty)
                #expect(says(w, "settings.agents.claude.limits.note")?.hasPrefix("Couldn\u{2019}t check just now.") == true)
            }
        }
    }
}
