@testable import BismuthAgents
import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Limits in a chat: the message box's ring and the line for a reached one.
extension ProcessSuites {
    @Suite(.serialized) @MainActor struct LimitChatTests {
        /// Friday 25 Dec 2099, 11:20 here: the reset times stay ahead of the real clock, which the engine side reads.
        private static let now = Calendar.current.date(from: DateComponents(year: 2099, month: 12, day: 25, hour: 11, minute: 20))!
        private var later: Date { Self.now.addingTimeInterval(3 * 3600) }

        private func limit(_ name: String, _ percent: Int?, _ resets: Date? = nil) -> AgentLimit {
            AgentLimit(name: name, percent: percent, resetsAt: resets)
        }

        private func again(_ date: Date) -> String {
            LimitFigures.startsAgain(date, now: Self.now, calendar: .current, locale: .current)!
        }

        /// A chat of this agent with scripted replies, the whole window or the column alone.
        private func rig(_ f: AppFixture, _ kind: AgentKind = .claude, width: Float = 1100, columnOnly: Bool = false,
                         clock: Date? = now) async throws -> (TestWindow, ChatSession, AgentScript) {
            let script = AgentScript()
            f.app.makeConversation = { _, _ in ScriptedConversation(script) }
            f.app.setAgentsOn(true)
            await f.app.refreshAgents()
            if let clock { f.app.limitClock = { clock } }
            f.app.choose(ChatAgent(kind: kind, model: kind == .claude ? "opus" : "", modelName: ""))
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            let size = Size(width: Pixels(width), height: Pixels(750))
            let window = columnOnly
                ? try TestWindow(size: size) { VStack(spacing: 0) { ChatColumn(host: session).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity) }
                : try TestWindow(size: size) { rootView(app: f.app) }
            settle(window)
            return (window, session, script)
        }

        private func settle(_ w: TestWindow) { for _ in 0..<3 { w.tick() } }
        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }
        private func text(_ w: TestWindow, _ id: String) -> String? {
            let element = try? w.element(identifier: id)
            return element?.label ?? element?.value
        }

        private func note(_ f: AppFixture, _ kind: AgentKind, _ limits: [AgentLimit], at: Date = now) {
            f.app.noteLimits(AgentLimitsReport(limits, full: false), of: kind, at: at)
        }

        // MARK: - The ring

        @Test func theRingShowsTheFullestLimitAndListsAll() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, _) = try await rig(f)
                #expect(session.ring == nil && !has(w, "status-context"))
                let monday = Self.now.addingTimeInterval(3 * 86400)
                note(f, .claude, [limit("Weekly limit", 18, monday)])
                note(f, .claude, [limit("5-hour limit", 42, later)])
                settle(w)
                #expect(text(w, "status-context") == "5-hour limit 42%")
                let ring = try #require(session.ring)
                #expect(ring.percent == 42 && ring.level == .normal && ring.title == "Claude limits")
                #expect(ring.rows.map(\.label) == ["5-hour limit", "Weekly limit"])
                #expect(ring.rows.map(\.value) == ["42% used", "18% used"])
                #expect(ring.rows.map(\.note) == [again(later), again(monday)])
                #expect(ring.rows.map(\.fraction) == [0.42, 0.18])
                #expect(ring.footer == "Last reported \(LimitFigures.time(Self.now, calendar: .current, locale: .current)).")
                try w.click(w.element(identifier: "status-context"))
                settle(w)
                #expect(has(w, "context-details") && text(w, "limit-1") == "18% used")
                // The figures stand at the panel's right edge.
                let panel = try w.element(identifier: "context-details").frame
                #expect(panel.maxX.value - (try w.element(identifier: "limit-1")).frame.maxX.value < 20)
                #expect(text(w, "limits-reported") == ring.footer)
            }
        }

        @Test func levelsAndALimitWithoutAFigure() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, _) = try await rig(f, .codex)
                note(f, .codex, [limit("5-hour limit", 70, later), limit("Weekly limit", nil, later),
                                 limit("Weekly Opus limit", 85, later)])
                settle(w)
                let ring = try #require(session.ring)
                #expect(ring.title == "Codex limits" && ring.percent == 85 && ring.level == .red)
                #expect(ring.rows.map(\.level) == [.amber, .normal, .red])
                #expect(ring.rows[1].fraction == nil && ring.rows[1].value == "Use not reported")
                #expect(ring.rows.map(\.quiet) == [false, true, false])
                // Codex's figures are asked for, so nothing says how old they are.
                #expect(ring.footer == nil)
                #expect(!ring.spoken.contains(" 0%"))
                // Only a time: a ring to open the list, without a number.
                f.app.noteLimits(AgentLimitsReport([limit("5-hour limit", nil, later)], full: true), of: .codex)
                settle(w)
                #expect(session.ring?.percent == nil && text(w, "status-context") == "Codex limits")
            }
        }

        @Test func limitsBelongToTheAccountAndALocalChatKeepsItsContext() async throws {
            try await withFixture { f in
                let (w, session, script) = try await rig(f)
                script.answer([.session("s"), .text("yes"), .finished])
                session.send("one")
                #expect(await waitUntil { !session.isGenerating })
                note(f, .claude, [limit("5-hour limit", 42, later)])
                f.app.newChat()
                f.app.choose(ChatAgent(kind: .claude, model: "sonnet", modelName: ""))
                let other = try #require(f.app.current)
                #expect(other.id != session.id && other.ring?.percent == 42)
                await f.app.refreshModels()
                f.app.newChat()
                await f.app.select(model: try f.model(AppFixture.small))
                let local = try #require(f.app.current)
                #expect(local.agent == nil && local.ring == nil)
                settle(w)
            }
        }

        @Test func aResetThatPassesTakesItsFigureWhileTheChatIsOpen() async throws {
            try await withFixture(withModels: false) { f in
                // The column alone: no chat list whose own waking would do it.
                let (w, _, _) = try await rig(f, columnOnly: true, clock: nil)
                note(f, .claude, [limit("5-hour limit", 42, Date().addingTimeInterval(2))], at: Date())
                try await w.runUntil { has(w, "status-context") }
                let day = f.app.listDay
                try await w.runUntil { f.app.listDay != day }
                try await w.runUntil { !has(w, "status-context") }
            }
        }

        // MARK: - Reached

        private func reachedBubble(_ w: TestWindow, _ session: ChatSession) -> String? {
            guard case .notice(let id, _, _) = session.log.blocks.last else { return nil }
            return text(w, "block-\(id)")
        }

        private func refuse(_ session: ChatSession, _ script: AgentScript, _ w: TestWindow, _ reached: AgentLimit?) async {
            script.answer([.failed(.limit("You've hit your limit \u{b7} resets 3pm", reached: reached))])
            session.send("one")
            #expect(await waitUntil { !session.isGenerating })
            settle(w)
        }

        @Test func aReachedLimitIsSaidWithItsLiveTime() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f)
                let full = limit("5-hour limit", 100, later)
                await refuse(session, script, w, full)
                #expect(reachedBubble(w, session) == "5-hour limit reached. \(again(later))")
                // The saved words name the day, so they still hold when read later.
                guard case .notice(_, _, let saved) = session.log.blocks.last else { Issue.record("no notice"); return }
                #expect(saved == AgentFailure.limit("", reached: full).line(.claude))
                #expect(saved.contains(" on "))
                // The ring says 100 % as the refusal does.
                #expect(session.ring?.percent == 100 && session.ring?.level == .red)
                // Past the reset, nothing is promised.
                let past = later.addingTimeInterval(60)
                f.app.limitClock = { past }
                f.app.refreshListTimes()
                settle(w)
                #expect(reachedBubble(w, session) == "5-hour limit reached")
            }
        }

        /// A limit ended by a report, not by the clock: the bubble stays and promises nothing.
        private func ends(_ kind: AgentKind, resets: Date, at clock: Date, by report: AgentLimitsReport) async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f, kind)
                await refuse(session, script, w, limit("5-hour limit", 100, resets))
                #expect(reachedBubble(w, session) == "5-hour limit reached. \(again(resets))")
                f.app.limitClock = { clock }
                f.app.noteLimits(report, of: kind, at: clock)
                settle(w)
                #expect(reachedBubble(w, session) == "5-hour limit reached")
                #expect(f.app.limitReached(of: session.id, now: clock) == nil)
                // Later reports and a second look change nothing.
                f.app.noteLimits(report, of: kind, at: clock)
                f.app.refreshListTimes()
                settle(w)
                #expect(reachedBubble(w, session) == "5-hour limit reached")
            }
        }

        @Test func aFullCodexReportAfterTheResetKeepsTheBubbleWithoutATime() async throws {
            try await ends(.codex, resets: later, at: later.addingTimeInterval(60),
                           by: AgentLimitsReport([limit("5-hour limit", 3, later.addingTimeInterval(18000))], full: true))
        }

        @Test func aClaudeAllowedAfterTheResetKeepsTheBubbleWithoutATime() async throws {
            var allowed = limit("5-hour limit", nil, later.addingTimeInterval(18000))
            allowed.endsRejection = true
            try await ends(.claude, resets: later, at: later.addingTimeInterval(60), by: AgentLimitsReport([allowed], full: false))
        }

        @Test func aLimitThatEndsEarlyKeepsTheBubbleWithoutATime() async throws {
            try await ends(.codex, resets: later, at: Self.now.addingTimeInterval(60),
                           by: AgentLimitsReport([limit("5-hour limit", 3, later)], full: true))
        }

        @Test(arguments: [false, true])
        func agentsOffOrALostSignInKeepsTheBubbleWithoutATime(signOut: Bool) async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f, .codex)
                await refuse(session, script, w, limit("5-hour limit", 100, later))
                if signOut {
                    _ = try installCodex(f, loggedIn: false)
                    await f.app.refreshAgents()
                } else {
                    f.app.setAgentsOn(false)
                }
                settle(w)
                #expect(reachedBubble(w, session) == "5-hour limit reached")
            }
        }

        /// A refusal that named no limit may have been about spending, so a later report doesn't name one for it.
        @Test func aLaterFullWindowIsNotGivenAsTheReasonOfAnUnnamedRefusal() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f, .codex)
                await refuse(session, script, w, nil)
                f.app.noteLimits(AgentLimitsReport([limit("5-hour limit", 100, later)], full: true), of: .codex, at: Self.now)
                settle(w)
                #expect(session.limitNotice == nil)
                #expect(f.app.limitReached(of: session.id, now: Self.now) == nil)
                // Neither the chat list nor the chat says so; the ring shows the account's figure.
                #expect(((try? w.elements { (($0.label ?? "") + ($0.value ?? "")).contains("limit reached") }) ?? []).isEmpty)
                #expect(text(w, "status-context") == "5-hour limit 100%")
            }
        }

        @Test func withoutAKnownLimitOrTimeTheWordsStayAsBefore() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f)
                await refuse(session, script, w, nil)
                #expect(session.limitNotice == nil)
                // The notice as before.
                #expect(!((try? w.elements { (($0.label ?? "") + ($0.value ?? "")).contains("resets 3pm") }) ?? []).isEmpty)
                // A known limit without a time is named.
                await refuse(session, script, w, limit("5-hour limit", 100))
                #expect(reachedBubble(w, session) == "5-hour limit reached")
            }
        }

        @Test func theNextReplyLeavesTheSavedWordsAndAQueueGoesOnAsBefore() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f)
                script.answer([])
                session.send("one")
                #expect(await waitUntil { script.sent.count == 1 })
                _ = session.submit("two", images: [])
                script.answer([.session("s"), .text("yes"), .finished])
                script.emit(.failed(.limit("theirs", reached: limit("5-hour limit", 100, later))))
                #expect(await waitUntil { !session.isGenerating && script.sent.count == 2 })
                settle(w)
                #expect(session.limitNotice == nil && session.queue.items.isEmpty)
                #expect(session.log.blocks.contains { if case .notice(_, _, let t) = $0 { t.hasPrefix("5-hour limit reached.") } else { false } })
                #expect(has(w, "rerun"))
            }
        }

        @Test func theBubbleStaysInANarrowWindow() async throws {
            try await withFixture(withModels: false) { f in
                let (w, session, script) = try await rig(f, width: 420, columnOnly: true)
                await refuse(session, script, w, limit("5-hour limit", 100, later))
                guard case .notice(let id, _, _) = session.log.blocks.last else { Issue.record("no notice"); return }
                let frame = try w.element(identifier: "block-\(id)").frame
                #expect(frame.minX.value >= 0 && frame.maxX.value <= 420)
            }
        }

        // MARK: - Cost

        /// A figure that did not change costs nothing more; a new one redraws the ring and not the transcript.
        @Test func figuresDuringAReplyLeaveTheTranscriptAlone() async throws {
            try await withFixture(withModels: false) { f in
                var costs: [Int: (word: Int, same: Int, changed: Int)] = [:]
                for messages in [2, 12] {
                    if messages > 2 { f.app.newChat() }
                    let (w, session, script) = try await rig(f)
                    for i in 0..<messages { session.log.appendUser("message \(i)") }
                    note(f, .claude, [limit("5-hour limit", 42, later)])
                    script.answer([])
                    session.send("go")
                    #expect(await waitUntil { script.sent.count == 1 })
                    @MainActor func word(_ piece: String, percent: Int?) async throws -> Int {
                        let before = session.log.blocks
                        if let percent { note(f, .claude, [limit("5-hour limit", percent, later)]) }
                        script.emit(.text(piece))
                        #expect(await waitUntil { session.log.blocks != before })
                        w.tick()
                        return w.lastFrameWork.elementRequests
                    }
                    for i in 0..<6 { _ = try await word("warm\(i) ", percent: nil) }
                    let plain = try await word("a ", percent: nil)
                    let same = try await word("b ", percent: 42)
                    w.tick()
                    let built = ReplyPiece.buildCount
                    note(f, .claude, [limit("5-hour limit", 55, later)])
                    w.tick()
                    let changed = w.lastFrameWork.elementRequests
                    #expect(ReplyPiece.buildCount == built)
                    #expect(text(w, "status-context") == "5-hour limit 55%")
                    costs[messages] = (plain, same, changed)
                    session.stop()
                    script.emit(.stopped)
                    #expect(await waitUntil { !session.isGenerating })
                    f.app.setAgentsOn(false)
                }
                print("LIMIT-COST \(costs)")
                for cost in costs.values { #expect(cost.same == cost.word) }
                #expect(costs[12]!.changed - costs[2]!.changed <= 8, "\(costs)")
            }
        }

        @Test func typingWithALimitRingStaysInBudget() async throws {
            try await withFixture(withModels: false) { f in
                let (w, _, _) = try await rig(f)
                note(f, .claude, [limit("5-hour limit", 42, later)])
                settle(w)
                try w.typeText("a", into: w.element(identifier: "composer"))
                let first = w.lastFrameWork.elementRequests
                var keys: [Int] = []
                for ch in ["b", "c", "d"] {
                    note(f, .claude, [limit("5-hour limit", 42, later)])
                    w.typeText(ch)
                    keys.append(w.lastFrameWork.elementRequests)
                }
                print("KEYSTROKE-LIMIT first=\(first) later=\(keys)")
                #expect(first <= ComposerKeystrokeCostTests.firstKeyBudget)
                #expect(keys.allSatisfy { $0 <= ComposerKeystrokeCostTests.laterKeyBudget })
            }
        }
    }
}
