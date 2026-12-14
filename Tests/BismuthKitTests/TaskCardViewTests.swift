import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A private host with an editable card, so these tests need no session (and no shared test host).
@MainActor @Observable
private final class CardStubHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    var thinking = false
    let ui = ChatUIState()
    var state = TaskCardState()
    var cleared: TaskCardState?
    var cardFacts: [CardFactRow] = []
    var cardState: TaskCardState { state }
    var canUndoClearTask: Bool { cleared != nil }

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}

    func updateCard(_ change: (inout TaskCard) -> Void) {
        var card = state.current
        let before = card
        change(&card)
        if card.goal != before.goal { card.goal?.by = .user }
        if card.plan != before.plan { card.planBy = .user }
        state.record(card, after: log.blocks.last?.id)
    }
    func clearTask() { cleared = state.clear(after: nil) }
    func undoClearTask() {
        if let cleared { state = cleared }
        cleared = nil
    }
}

/// Hands a window a different host, as switching chats does.
@MainActor @Observable
private final class HostSwitch {
    var host: CardStubHost
    init(_ host: CardStubHost) { self.host = host }
}

@MainActor
@Suite struct TaskCardViewTests {
    private func card() -> TaskCard {
        TaskCard(goal: CardLine(text: "Fix the failing image tests", by: .model),
                 plan: (0..<7).map { PlanItem(text: "step \($0)", status: $0 < 3 ? .done : .todo) },
                 planBy: .model,
                 next: CardLine(text: "rerun ToolTurnTests", by: .model))
    }

    private func window(_ host: CardStubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    @Test func stripAndPanelPaintTheCardFill() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-panel") }
        let fills = window.allRects.map { r -> Rgba in let h = r.background; return Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba() }
        func near(_ a: Rgba, _ b: Rgba) -> Bool { abs(a.r - b.r) < 0.002 && abs(a.g - b.g) < 0.002 && abs(a.b - b.b) < 0.002 && abs(a.a - b.a) < 0.002 }
        #expect(fills.contains { near($0, Rgba(hex: 0xEEF0F4)) }, "the task card paints cardFill")
        #expect(!fills.contains { near($0, Rgba(hex: 0xEFF0F3)) }, "no sidebarFill")
    }

    @Test func stripHiddenForEmptyCard() async throws {
        let host = CardStubHost()
        let window = try window(host)
        #expect(!present(window, id: "task-strip"))
        host.state.record(card(), after: nil)
        try await window.runUntil { present(window, id: "task-strip") }
    }

    @Test func stripShowsGoalProgressNext() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip") }
        #expect((try? window.element(label: "Task ▾  Fix the failing image tests · 3 of 7 done · next: rerun ToolTurnTests")) != nil)
        #expect(TaskStrip.text(TaskCard(goal: CardLine(text: "G", by: .model))) == "Task ▾  G")
        #expect(TaskStrip.text(TaskCard(next: CardLine(text: "N", by: .model))) == "Task ▾  next: N")
    }

    @Test func toggleExpandsPanel() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip-toggle") }
        #expect(!present(window, id: "task-panel"))
        try window.click(window.element(identifier: "task-strip-toggle"))
        try await window.runUntil { host.ui.cardExpanded && present(window, id: "task-panel") }
        try window.click(window.element(identifier: "task-strip-toggle"))
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
    }

    @Test func editGoalUpdatesCardAsUser() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-goal") }
        try window.typeText("!", into: window.element(identifier: "task-goal"))
        window.typeKey(.return)
        try await window.runUntil { host.state.current.goal?.text == "Fix the failing image tests!" }
        #expect(host.state.current.goal?.by == .user)
        try await window.runUntil { (try? window.element(label: "edited by you")) != nil }
    }

    @Test func planStatusCycles() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: (0..<4).map { PlanItem(text: "step \($0)", status: .todo) }), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-status-3") }
        for expected in [PlanStatus.doing, .done, .todo] {
            try window.click(window.element(identifier: "task-plan-status-3"))
            try await window.runUntil { host.state.current.plan[3].status == expected }
        }
        #expect(host.state.current.planBy == .user)
        try window.click(window.element(identifier: "task-plan-add"))
        try await window.runUntil { present(window, id: "task-plan-new") }
        #expect(host.state.current.plan.count == 4, "nothing is stored before the step has text")
        try window.typeText("write docs", into: window.element(identifier: "task-plan-new"))
        window.typeKey(.return)
        try await window.runUntil { host.state.current.plan.count == 5 }
        #expect(host.state.current.plan[4] == PlanItem(text: "write docs", status: .todo))
        #expect((try? window.element(label: "Mark step 0 in progress")) != nil)
    }

    @Test func factsListed() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let a = host.log.appendToolCall(ToolCall(id: "a", name: "read_file", arguments: ["path": .string("/a.txt")]))
        host.log.updateTool(a) { $0.status = .done; $0.result = "abc" }
        let b = host.log.appendToolCall(ToolCall(id: "b", name: "list_directory", arguments: ["path": .string("/dir")]))
        host.log.updateTool(b) { $0.status = .done; $0.result = "x" }
        host.cardFacts = CardFactRows.rows(facts: TaskFacts.facts(from: host.log.blocks, covering: nil))
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-facts") }
        let facts = TaskFacts.facts(from: host.log.blocks, covering: nil)
        #expect(facts.count == 2)
        #expect((try? window.element(label: facts[1].line)) != nil)
        #expect((try? window.element(label: facts[0].line)) != nil)
        #expect(CardFactRows.rows(facts: facts).first?.text == facts[1].line)
    }

    @Test func undoClearRestores() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "Fix the failing image tests", by: .model)), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-panel") }
        #expect(!present(window, id: "task-undo-clear"))
        host.clearTask()
        try await window.runUntil { present(window, id: "task-undo-clear") }
        try window.click(window.element(identifier: "task-undo-clear"))
        try await window.runUntil { host.state.current.goal?.text == "Fix the failing image tests" && !present(window, id: "task-undo-clear") }
    }

    @Test func focusLossCommits() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-goal") }
        try window.typeText("?", into: window.element(identifier: "task-goal"))
        #expect(host.state.current.goal?.text == "Fix the failing image tests", "typing alone commits nothing")
        try window.focus(window.element(identifier: "task-next"))
        try await window.runUntil { host.state.current.goal?.text == "Fix the failing image tests?" }
        #expect(host.state.current.goal?.by == .user)
    }

    @Test func untouchedFieldFollowsModelUpdate() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-goal") }
        var updated = card()
        updated.goal = CardLine(text: "Ship it", by: .model)
        host.state.record(updated, after: "b1")
        try await window.runUntil { (try? window.element(identifier: "task-goal"))?.value == "Ship it" }
    }

    @Test func switchingChatsMidEditWritesNothingToTheNewChat() async throws {
        let first = CardStubHost(), second = CardStubHost()
        first.state.record(card(), after: nil)
        var other = card()
        other.goal = CardLine(text: "Other chat", by: .model)
        second.state.record(other, after: nil)
        first.ui.cardExpanded = true
        second.ui.cardExpanded = true
        let switcher = HostSwitch(first)
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: switcher.host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        try await window.runUntil { present(window, id: "task-goal") }
        try window.typeText("!!", into: window.element(identifier: "task-goal"))
        switcher.host = second
        try await window.runUntil { (try? window.element(identifier: "task-goal"))?.value == "Other chat" }
        try window.focus(window.element(identifier: "task-next"))
        window.tick()
        #expect(second.state.current.goal?.text == "Other chat")
        #expect(second.state.history.count == 1)
    }

    @Test func rollbackMidEditWritesNothingToAShiftedStep() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: ["a", "b", "c"].map { PlanItem(text: $0, status: .todo) }, planBy: .model), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-text-1") }
        try window.typeText("!", into: window.element(identifier: "task-plan-text-1"))
        host.state.record(TaskCard(plan: ["a", "c"].map { PlanItem(text: $0, status: .todo) }, planBy: .model), after: nil)
        try await window.runUntil { !present(window, id: "task-plan-text-2") }
        try window.focus(window.element(identifier: "task-next"))
        window.tick()
        #expect(host.state.current.plan.map(\.text) == ["a", "c"])
    }

    @Test func removeButtonsAreLabelled() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-remove-0") }
        #expect((try? window.element(label: "Remove step 0")) != nil)
        #expect((try? window.element(label: "Mark step 3 in progress")) != nil)
        #expect((try? window.element(label: "Mark step 0 not done")) != nil)
        try window.click(window.element(identifier: "task-plan-remove-0"))
        try await window.runUntil { host.state.current.plan.count == 6 && host.state.current.plan[0].text == "step 1" }
    }

    @Test func undoClearReachableFromCollapsedStrip() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        let window = try window(host)
        host.clearTask()
        try await window.runUntil { present(window, id: "task-undo-clear") }
        #expect(!host.ui.cardExpanded)
        try window.click(window.element(identifier: "task-undo-clear"))
        try await window.runUntil { host.state.current.goal != nil }
    }

    @Test func factRowsAreCappedNewestFirst() {
        let facts = (1...250).map { TaskFact(step: $0, tool: "read_file", target: "/f\($0)", outcome: .ok) }
        let rows = CardFactRows.rows(facts: facts)
        #expect(rows.count == 200)
        #expect(rows.first?.id == 250 && rows.last?.id == 51)
    }

    @Test func sessionKeepsFactRowsOnlyWhenToolBlocksChange() throws {
        let f = try AppFixture()
        let session = ChatSession(app: f.app)
        session.log.appendUser("go")
        session.log.beginReply(modelName: "m")
        #expect(session.cardFacts.isEmpty)
        let id = session.log.appendToolCall(ToolCall(id: "c", name: "read_file", arguments: ["path": .string("/a")]))
        #expect(session.cardFacts.isEmpty, "a running call is not a fact yet")
        session.log.updateTool(id) { $0.status = .done; $0.result = "x" }
        #expect(session.cardFacts.count == 1)
        let rows = session.cardFacts
        let revision = session.log.toolRevision
        for i in 0..<50 { session.log.applyPiece("w\(i) ") }
        #expect(session.log.toolRevision == revision, "streamed text does not touch the tool revision")
        #expect(session.cardFacts == rows)
        session.log.updateTool(id) { $0.status = .failed }
        #expect(session.cardFacts.first?.text.contains("error") == true || session.cardFacts != rows, "an outcome change with the same count shows")
        session.log.truncate(after: session.log.blocks[0].id)
        #expect(session.cardFacts.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func stripUpdateKeepsFrames() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        let window = try window(host)
        var frames: [Double] = []
        let clock = ContinuousClock()
        for i in 0..<200 {
            host.log.applyPiece("word\(i) ")
            if i % 10 == 0 {
                host.updateCard { $0.now = CardLine(text: "step \(i)", by: .model) }
            }
            let t = clock.now
            window.tick()
            let d = clock.now - t
            frames.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        let worst = frames.max() ?? 0
        print(String(format: "PERF strip-update frames=%d worst=%.2f ms median=%.2f ms", frames.count, worst, frames.sorted()[frames.count / 2]))
        #expect(worst < 16.7, "no frame over the 60 Hz budget; worst \(worst) ms")
    }

    /// Frame times (ms) for 200 streamed pieces over a log of 300 finished tool calls, the card changing every 10th frame.
    private func streamingFrames(panelOpen: Bool) throws -> [Double] {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = panelOpen
        for i in 0..<300 {
            let id = host.log.appendToolCall(ToolCall(id: "c\(i)", name: "read_file", arguments: ["path": .string("/f\(i)")]))
            host.log.updateTool(id) { $0.status = .done; $0.result = "x" }
        }
        host.cardFacts = CardFactRows.rows(facts: TaskFacts.facts(from: host.log.blocks, covering: nil))
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        let window = try window(host)
        var frames: [Double] = []
        let clock = ContinuousClock()
        for i in 0..<200 {
            host.log.applyPiece("word\(i) ")
            if i % 10 == 0 { host.updateCard { $0.now = CardLine(text: "step \(i)", by: .model) } }
            let t = clock.now
            window.tick()
            let d = clock.now - t
            frames.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        return frames
    }

    /// The transcript of 300 tool blocks costs frames by itself; the open panel with 200 fact rows must add next to nothing to it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func openPanelKeepsFramesWhileStreaming() throws {
        let closed = try streamingFrames(panelOpen: false)
        let open = try streamingFrames(panelOpen: true)
        func median(_ f: [Double]) -> Double { f.sorted()[f.count / 2] }
        print(String(format: "PERF panel-open-streaming open worst=%.2f ms median=%.2f ms; closed worst=%.2f ms median=%.2f ms",
                     open.max() ?? 0, median(open), closed.max() ?? 0, median(closed)))
        #expect(median(open) < median(closed) + 2, "the open panel adds under 2 ms to the median frame")
        #expect((open.max() ?? 0) < max(closed.max() ?? 0, 16.7) + 4, "and no new slow frames")
    }
}
