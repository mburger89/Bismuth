@testable import BismuthAgents
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The limits on the Claude and Codex settings page.
extension ProcessSuites {
    @Suite(.serialized) @MainActor struct LimitSettingsTests {
        /// The stand-in's log, a line for each request it was sent.
        private func asked(_ f: AppFixture) -> Int {
            let log = f.root.appendingPathComponent("codex-read")
            return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.contains("account/rateLimits/read") }.count
        }

        private func shows(_ w: TestWindow, _ text: String) -> Bool {
            !((try? w.elements { ($0.value ?? "").contains(text) || ($0.label ?? "").contains(text) }) ?? []).isEmpty
        }

        private let codexAnswer = #"{"rateLimits":{"primary":{"usedPercent":74,"windowDurationMins":300,"resetsAt":4102444800},"secondary":{"usedPercent":31,"windowDurationMins":10080,"resetsAt":4102444800}}}"#

        /// Both programs stood in for, installed and signed in; the switch on and the page open.
        private func page(_ f: AppFixture, width: Float = 840, codex: String? = nil) async throws -> TestWindow {
            let log = try installCodex(f, answer: codex)
            let claude = log.deletingLastPathComponent().appendingPathComponent("agent-bin/claude")
            // Too old to be asked for its limits, so the page reads as without a check.
            try "#!/bin/sh\n[ \"$1\" = --version ] && { echo 2.1.0; exit 0; }\necho '{\"loggedIn\":true}'\n".write(to: claude, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            let w = try TestWindow(size: Size(width: Pixels(width), height: Pixels(1200))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick()
            w.tick()
            try await w.runUntil { has(w, "settings.tab.agents") }
            try w.click(w.element(identifier: "settings.tab.agents"))
            w.tick()
            try await w.runUntil { has(w, "settings.agents.codex.status") }
            // Opening the page asks Codex.
            try await w.runUntil { f.app.agentLimitsChecked[.codex] != nil && !f.app.isCheckingCodexLimits }
            w.tick()
            return w
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func says(_ w: TestWindow, _ id: String) -> String? {
            let element = try? w.element(identifier: id)
            return element?.value ?? element?.label
        }

        private func limit(_ name: String, _ percent: Int?) -> AgentLimit {
            AgentLimit(name: name, percent: percent, resetsAt: Date(timeIntervalSince1970: 4_102_444_800))
        }

        @Test func withNothingReportedItSaysSoInWords() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f)
                try await w.runUntil { f.app.claudeVersionAnswered }
                w.tick()
                #expect(says(w, "settings.agents.claude.limits.note")
                        == "No limits reported yet. Claude\u{2019}s arrive with its next reply.")
                #expect(says(w, "settings.agents.codex.limits.note")?.hasPrefix("No current limits reported. Last checked ") == true)
                #expect(!has(w, "settings.agents.claude.limit.0") && !has(w, "settings.agents.codex.limit.0"))
                // Claude has no check of its own.
                #expect(!has(w, "settings.agents.claude.limits.check"))
                let check = try w.element(identifier: "settings.agents.codex.limits.check")
                #expect(check.label == "Check Codex\u{2019}s limits now")
                #expect(check.hint?.hasPrefix("Check Codex\u{2019}s limits now. Last checked ") == true)
                #expect(!shows(w, "0% used"))
                // The same search does find a figure.
                f.app.noteLimits(AgentLimitsReport([limit("5-hour limit", 0)], full: true), of: .claude)
                try await w.runUntil { shows(w, "0% used") }
            }
        }

        @Test func checkNowFillsCodexsRows() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f, codex: codexAnswer)
                try w.click(w.element(identifier: "settings.agents.codex.limits.check"))
                try await w.runUntil { asked(f) == 2 && !f.app.isCheckingCodexLimits }
                w.tick()
                #expect(says(w, "settings.agents.codex.limit.0")?.hasPrefix("5-hour limit, 74% used, starts again on ") == true)
                #expect(says(w, "settings.agents.codex.limit.1")?.hasPrefix("Weekly limit, 31% used") == true)
                #expect(try w.element(identifier: "settings.agents.codex.limits.check").hint?
                    .hasPrefix("Check Codex\u{2019}s limits now. Last checked ") == true)
                #expect(!has(w, "settings.agents.codex.limits.note"))
                #expect(!has(w, "settings.agents.claude.limit.0"))
            }
        }

        @Test func aCheckThatFailsSaysSo() async throws {
            try await withFixture(withModels: false) { f in
                // No snapshot and no reason: nothing can be told.
                let w = try await page(f)
                let script = f.root.appendingPathComponent("agent-bin/codex")
                // Still signed in, but it can't be asked.
                try "#!/bin/sh\n[ \"$*\" = 'login status' ]\n".write(to: script, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try w.click(w.element(identifier: "settings.agents.codex.limits.check"))
                try await w.runUntil { says(w, "settings.agents.codex.limits.note")?.hasPrefix("Couldn\u{2019}t check") == true }
                // The next figures take the line away.
                f.app.noteLimits(AgentLimitsReport([limit("5-hour limit", 5)], full: true), of: .codex)
                try await w.runUntil { !has(w, "settings.agents.codex.limits.note") }
            }
        }

        @Test func openingThePageAsksCodexOnceInFiveMinutes() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f, codex: codexAnswer)
                try await w.runUntil { has(w, "settings.agents.codex.limit.1") }
                #expect(asked(f) == 1)
                @MainActor func reopen() async throws {
                    try w.click(w.element(identifier: "settings.tab.models"))
                    w.tick()
                    try w.click(w.element(identifier: "settings.tab.agents"))
                    for _ in 0..<20 { w.tick(); try await Task.sleep(for: .milliseconds(50)) }
                    try await w.runUntil { !f.app.isCheckingCodexLimits }
                }
                try await reopen()
                #expect(asked(f) == 1)
                f.app.noteLimits(AgentLimitsReport([limit("5-hour limit", 5)], full: true), of: .codex,
                                 at: Date().addingTimeInterval(-400))
                try await reopen()
                try await w.runUntil { asked(f) == 2 }
            }
        }

        @Test func aRunningCheckSaysSoWithoutMovingTheRows() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f, codex: codexAnswer)
                try await w.runUntil { has(w, "settings.agents.codex.limit.1") }
                let before = try w.element(identifier: "settings.agents.codex.limit.1").frame
                f.app.isCheckingCodexLimits = true
                try await w.runUntil { says(w, "settings.agents.codex.limits.state") == "Checking\u{2026}" }
                #expect(try w.element(identifier: "settings.agents.codex.limit.1").frame == before)
                f.app.isCheckingCodexLimits = false
            }
        }

        @Test func aResetThatPassesWhileThePageIsOpenTakesItsRow() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f)
                let soon = AgentLimit(name: "5-hour limit", percent: 50, resetsAt: Date().addingTimeInterval(2))
                f.app.noteLimits(AgentLimitsReport([soon], full: false), of: .claude)
                try await w.runUntil { has(w, "settings.agents.claude.limit.0") }
                let day = f.app.listDay
                try await w.runUntil { f.app.listDay != day }
                try await w.runUntil { !has(w, "settings.agents.claude.limit.0") }
                #expect(says(w, "settings.agents.claude.limits.note")
                        == "No current limits reported. Claude\u{2019}s arrive with its next reply.")
            }
        }

        @Test func aFailedCheckWithRowsShowingSaysSoBesideTheIcons() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f, codex: codexAnswer)
                try await w.runUntil { has(w, "settings.agents.codex.limit.1") }
                #expect(!has(w, "settings.agents.codex.limits.state"))
                let script = f.root.appendingPathComponent("agent-bin/codex")
                try "#!/bin/sh\n[ \"$*\" = 'login status' ]\n".write(to: script, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try w.click(w.element(identifier: "settings.agents.codex.limits.check"))
                try await w.runUntil { says(w, "settings.agents.codex.limits.state") == "Couldn\u{2019}t check just now" }
                #expect(has(w, "settings.agents.codex.limit.1") && !has(w, "settings.agents.codex.limits.note"))
            }
        }

        @Test func turningTheAgentsOffForgetsAFailedCheck() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f)
                let script = f.root.appendingPathComponent("agent-bin/codex")
                try "#!/bin/sh\n[ \"$*\" = 'login status' ]\n".write(to: script, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
                try w.click(w.element(identifier: "settings.agents.codex.limits.check"))
                try await w.runUntil { says(w, "settings.agents.codex.limits.note")?.hasPrefix("Couldn\u{2019}t check") == true }
                f.app.setAgentsOn(false)
                try await w.runUntil { !has(w, "settings.agents.codex.limits.note") }
                f.app.setAgentsOn(true)
                await f.app.refreshAgents()
                try await w.runUntil {
                    says(w, "settings.agents.codex.limits.note") == "Couldn\u{2019}t check just now."
                }
            }
        }

        /// Claude only ever reports one limit at a time, never all there are.
        @Test func claudeSaysWhenItsFiguresArrive() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f)
                @MainActor func report(_ limit: AgentLimit) {
                    f.app.noteLimits(AgentLimitsReport([limit], full: false), of: .claude)
                }
                report(limit("Weekly limit", 18))
                report(limit("5-hour limit", 100))
                try await w.runUntil { has(w, "settings.agents.claude.limit.1") }
                #expect(says(w, "settings.agents.claude.limit.0")?.hasPrefix("5-hour limit, 100% used") == true)
                #expect(says(w, "settings.agents.claude.limits.note")?
                    .hasPrefix("New figures arrive with Claude\u{2019}s next reply. Last reported ") == true)
                // A new window with no figure yet says that, never 0 %.
                var bare = limit("5-hour limit", nil)
                bare.resetsAt = Date(timeIntervalSince1970: 4_102_448_400)
                report(bare)
                try await w.runUntil { says(w, "settings.agents.claude.limit.0")?.contains("use not reported") == true }
                // Once the reported times have passed, it says so in words.
                for name in ["5-hour limit", "Weekly limit"] {
                    report(AgentLimit(name: name, resetsAt: Date().addingTimeInterval(-1)))
                }
                try await w.runUntil { !has(w, "settings.agents.claude.limit.0") }
                #expect(says(w, "settings.agents.claude.limits.note")
                        == "No current limits reported. Claude\u{2019}s arrive with its next reply.")
            }
        }

        @Test func rowsFitTheNarrowestWindow() async throws {
            try await withFixture(withModels: false) { f in
                let width = SettingsWindowController.minimumSize.width
                let w = try await page(f, width: width.value)
                f.app.noteLimits(AgentLimitsReport([limit("Weekly Sonnet limit", 100)], full: true), of: .claude)
                try await w.runUntil { has(w, "settings.agents.claude.limit.0") }
                let row = try w.element(identifier: "settings.agents.claude.limit.0")
                #expect(row.frame.minX >= Pixels(24) && row.frame.maxX <= width - Pixels(24))
                #expect(row.visibleFrame.size.width == row.frame.size.width)
            }
        }

        @Test func aProgramThatIsNotReadyShowsNoLimits() async throws {
            try await withFixture(withModels: false) { f in
                let w = try await page(f)
                f.app.agentStatus[.claude] = .notSignedIn
                try await w.runUntil { !has(w, "settings.agents.claude.limits.note") }
                #expect(has(w, "settings.agents.codex.limits.note"))
            }
        }
    }
}
