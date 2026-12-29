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
    let ui = ChatUIState()
    var state = TaskCardState()
    var cleared: TaskCardState?
    var cardFacts: [CardFactRow] = []
    var stops = 0
    var working: WorkingState?
    var cardState: TaskCardState { state }
    var canUndoClearTask: Bool { cleared != nil }

    func send(_ text: String) {}
    func stop() { stops += 1 }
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
        // Wider than the message box's plus, which is a control.
        let fills = window.allRects.filter { $0.bounds.size.width > 40 }.map { r -> Rgba in let h = r.background; return Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba() }
        func near(_ a: Rgba, _ b: Rgba) -> Bool { abs(a.r - b.r) < 0.002 && abs(a.g - b.g) < 0.002 && abs(a.b - b.b) < 0.002 && abs(a.a - b.a) < 0.002 }
        #expect(fills.contains { near($0, Rgba(hex: 0xE6E8ED)) }, "the task card paints cardFill")
        #expect(!fills.contains { near($0, Rgba(hex: 0xE3E6EC)) }, "no sidebarFill")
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
        #expect((try? window.element(label: "Task  Fix the failing image tests · 3 of 7 done · next: rerun ToolTurnTests")) != nil)
        #expect(TaskStrip.text(TaskCard(goal: CardLine(text: "G", by: .model))) == "Task  G")
        #expect(TaskStrip.text(TaskCard(next: CardLine(text: "N", by: .model))) == "Task  next: N")
    }

    @Test func nowAndNextAreNamedForVoiceOver() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        host.ui.cardEditing = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-now") }
        #expect(try window.element(identifier: "task-now").label == "Now")
        #expect(try window.element(identifier: "task-next").label == "Next")
        host.updateCard { $0.plan.append(PlanItem(text: "x", status: .todo)) }
        try await window.runUntil { (try? window.element(label: "Plan edited by you")) != nil }
    }

    @Test func theCardStandsInTheTranscriptBeforeTheWorkingRow() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.log.appendUser("go")
        host.working = WorkingState(wait: .reading, since: Date())
        let window = try window(host)
        for open in [false, true] {
            host.ui.cardExpanded = open
            let id = open ? "task-panel" : "task-strip-toggle"
            try await window.waitWhilePulsing { present(window, id: id) && present(window, id: "working") }
            let chip = try window.element(identifier: id).frame
            let transcript = try window.element(identifier: "transcript").frame
            #expect(chip.maxY.value <= (try window.element(identifier: "working")).frame.minY.value)
            #expect(chip.minY.value >= (try window.element(label: "go")).frame.maxY.value)
            #expect(chip.minX.value >= transcript.minX.value)
        }
    }

    @Test func aHalfTypedFieldSurvivesBeingScrolledAway() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        host.ui.cardExpanded = true
        host.ui.cardEditing = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-goal") }
        try window.typeText("!", into: window.element(identifier: "task-goal"))
        try window.click(window.element(identifier: "task-plan-add"))
        try await window.runUntil { present(window, id: "task-plan-new") }
        try window.typeText("half", into: window.element(identifier: "task-plan-new"))
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 400)
            window.tick()
        }
        #expect(!present(window, id: "task-goal"), "scrolled out of the list")
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: -400)
            window.tick()
        }
        try await window.runUntil { present(window, id: "task-goal") }
        // What was typed is in the card or still in the field, never lost.
        #expect(try window.element(identifier: "task-goal").value == "G!")
        #expect(host.state.current.plan.map(\.text) == ["half"]
                || (try? window.element(identifier: "task-plan-new"))?.value == "half")
    }

    // MARK: - The calm card

    private func full() -> TaskCard {
        var card = card()
        card.now = CardLine(text: "reading ToolTurn", by: .model)
        card.decisions = (0..<4).map { CardLine(text: "decision \($0)", by: .model) }
        card.earlier = [EarlierGoal(text: "An older goal", done: true)]
        return card
    }

    private func open(_ host: CardStubHost, _ width: Float = 800, _ height: Float = 600) async throws -> TestWindow {
        host.ui.cardExpanded = true
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        return window
    }

    private static let editingOnly = ["task-plan-add", "task-decision-add", "task-facts-words", "task-earlier"]

    @Test func theCalmCardLeavesOutWhatIsEmptyUntilEditIsPressed() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model), plan: [PlanItem(text: "a", status: .todo), PlanItem(text: "b", status: .todo)]), after: nil)
        host.cardFacts = [CardFactRow(id: 1, text: "a fact")]
        let window = try await open(host)
        for id in Self.editingOnly + ["task-now", "task-next", "task-facts"] { #expect(!present(window, id: id), "\(id)") }
        // The steps stand 20 points apart.
        let a = try window.element(identifier: "task-plan-text-0").frame, b = try window.element(identifier: "task-plan-text-1").frame
        #expect(b.minY.value - a.minY.value == 20)
        let edit = try window.element(identifier: "task-edit")
        #expect(edit.label == "Edit the task")
        try window.click(edit)
        try await window.runUntil { present(window, id: "task-next") }
        for id in ["task-now", "task-plan-add", "task-decision-add", "task-facts"] { #expect(present(window, id: id), "\(id)") }
        // Nothing but the button changes it.
        window.hover(at: Point(x: Pixels(790), y: Pixels(10)))
        host.updateCard { $0.goal = CardLine(text: "H", by: .user) }
        window.tick()
        #expect(present(window, id: "task-plan-add"))
        try window.click(window.element(identifier: "task-edit"))
        try await window.runUntil { !present(window, id: "task-next") }
        #expect(!present(window, id: "task-plan-add"))
        // Each chat its own.
        #expect(!CardStubHost().ui.cardEditing)
    }

    @Test func aValueOrADraftStaysVisibleWithoutEditing() async throws {
        let host = CardStubHost()
        host.state.record(full(), after: nil)
        let window = try await open(host)
        #expect(present(window, id: "task-now") && present(window, id: "task-next"))
        #expect((try? window.element(label: "- An older goal (done)")) == nil)
        try window.click(window.element(identifier: "task-edit"))
        try await window.runUntil { (try? window.element(label: "- An older goal (done)")) != nil }
        for _ in 0..<10 {
            try window.scroll(window.element(identifier: "task-panel"), byDeltaX: 0, deltaY: -200)
            window.tick()
        }
        try window.click(window.element(identifier: "task-decision-add"))
        try await window.runUntil { present(window, id: "task-decision-new") }
        try window.typeText("half", into: window.element(identifier: "task-decision-new"))
        try window.click(window.element(identifier: "task-edit"))
        window.tick()
        #expect(present(window, id: "task-decision-new"), "a field with a draft stays")
    }

    @Test func aFullCardFitsTheChatAndScrollsInside() async throws {
        let host = CardStubHost()
        host.state.record(full(), after: nil)
        host.log.appendUser("go")
        host.ui.cardEditing = true
        // Low enough that the card's own limit of 288 would not fit.
        let window = try await open(host, 700, 330)
        let panel = try window.element(identifier: "task-panel").frame
        let toggle = try window.element(identifier: "task-strip-toggle").frame
        #expect(panel.maxY.value - toggle.minY.value <= Float(host.ui.chatHeight))
        #expect(host.ui.chatHeight > 150 && host.ui.chatHeight < 300, "\(host.ui.chatHeight)")
    }

    // MARK: - Drafts

    @Test func aDraftForARewordedStepIsOfferedInAddStep() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: ["a", "b"].map { PlanItem(text: $0, status: .todo) }, planBy: .model,
                                   decisions: [CardLine(text: "d", by: .model)]), after: nil)
        let window = try await open(host)
        try window.typeText("!", into: window.element(identifier: "task-plan-text-1"))
        host.state.record(TaskCard(plan: ["a", "c"].map { PlanItem(text: $0, status: .todo) }, planBy: .model,
                                   decisions: [CardLine(text: "d", by: .model)]), after: nil)
        try await window.runUntil { (try? window.element(identifier: "task-plan-new"))?.value == "b!" }
        try window.typeText("?", into: window.element(identifier: "task-decision-0"))
        host.state.record(TaskCard(plan: ["a", "c"].map { PlanItem(text: $0, status: .todo) }, planBy: .model,
                                   decisions: [CardLine(text: "e", by: .model)]), after: nil)
        try await window.runUntil { (try? window.element(identifier: "task-decision-new"))?.value == "d?" }
        #expect(host.state.current.plan.map(\.text) == ["a", "c"])
        #expect(host.state.current.decisions.map(\.text) == ["e"])
    }

    @Test func aDraftLeftByScrollingAwayIsMarkedAsNotSaved() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        host.log.appendUser("last")
        let window = try await open(host)
        try window.typeText("!", into: window.element(identifier: "task-goal"))
        window.tick()
        #expect((try? window.element(label: "not saved")) == nil, "not while it is being typed")
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 400)
            window.tick()
        }
        #expect(!present(window, id: "task-goal"))
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: -400)
            window.tick()
        }
        try await window.runUntil { (try? window.element(label: "not saved")) != nil }
        #expect(try window.element(identifier: "task-goal").value == "G!")
        // Closed, the chip says so too.
        try window.click(window.element(identifier: "task-close"))
        try await window.runUntil { present(window, id: "task-strip-toggle") && !present(window, id: "task-panel") }
        #expect(try window.element(identifier: "task-strip-toggle").label?.hasSuffix("not saved") == true)
        // Quitting takes the window away: nothing is written.
        window.close()
        #expect(host.state.current.goal?.text == "G")
        #expect(host.state.history.count == 1)
    }

    @Test func anEmptyAdderClosesWhenItLeavesTheScreen() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        host.ui.cardEditing = true
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-add"))
        try await window.runUntil { present(window, id: "task-plan-new") }
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 400)
            window.tick()
        }
        try await window.runUntil { host.ui.cardAdding.isEmpty }
    }

    @Test func aKeyInOneFieldBuildsOnlyThatField() async throws {
        let host = CardStubHost()
        host.state.record(full(), after: nil)
        let window = try await open(host)
        try window.typeText("a", into: window.element(identifier: "task-goal"))
        window.tick()
        func count(_ id: String) -> Int { CardFieldBuilds.counts[ToolBlockView.key(id, host.ui), default: 0] }
        let others = ["task-plan-text-0", "task-plan-text-5", "task-now", "task-next", "task-decision-0"]
        let before = others.map(count), goal = count("task-goal")
        window.typeText("b")
        window.tick()
        #expect(count("task-goal") > goal)
        #expect(others.map(count) == before)
        print("MEASURE card key requests", window.lastFrameWork.elementRequests)
    }

    @Test func askingForTheCardShowsItFromAnywhereInTheChat() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip-toggle") }
        for _ in 0..<40 {
            try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 400)
            window.tick()
        }
        #expect(!present(window, id: "task-strip-toggle"))
        host.ui.cardExpanded = true
        host.ui.cardReveal += 1
        try await window.runUntil { present(window, id: "task-panel") }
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
        try await window.runUntil { (try? window.element(label: "Goal edited by you")) != nil }
    }

    @Test func planStatusCycles() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: (0..<4).map { PlanItem(text: "step \($0)", status: .todo) }), after: nil)
        host.ui.cardExpanded = true
        host.ui.cardEditing = true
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
        host.ui.cardEditing = true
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
        host.ui.cardEditing = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-text-1") }
        try window.typeText("!", into: window.element(identifier: "task-plan-text-1"))
        host.state.record(TaskCard(plan: ["a", "c"].map { PlanItem(text: $0, status: .todo) }, planBy: .model), after: nil)
        try await window.runUntil { !present(window, id: "task-plan-text-2") }
        try window.focus(window.element(identifier: "task-next"))
        window.tick()
        // Text whose line went away is added by Return alone: leaving keeps it.
        #expect(host.state.current.plan.map(\.text) == ["a", "c"])
        #expect(try window.element(identifier: "task-plan-new").value == "b!")
        #expect((try? window.element(label: "not saved")) != nil)
        try window.click(window.element(identifier: "task-plan-new"))
        window.tick()
        window.typeKey(.return)
        try await window.runUntil { host.state.current.plan.map(\.text) == ["a", "c", "b!"] }
    }

    @Test func escapeKeepsTextWhoseLineWentAway() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-text-0") }
        try window.typeText("!", into: window.element(identifier: "task-plan-text-0"))
        host.state.record(TaskCard(plan: [PlanItem(text: "b", status: .todo)], planBy: .model), after: nil)
        try await window.runUntil { present(window, id: "task-plan-new") }
        window.tick()
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
        #expect(host.state.current.plan.map(\.text) == ["b"])
        try window.click(window.element(identifier: "task-strip-toggle"))
        try await window.runUntil { present(window, id: "task-plan-new") }
        #expect(try window.element(identifier: "task-plan-new").value == "a!")
        #expect((try? window.element(label: "not saved")) != nil)
        #expect(host.state.current.plan.map(\.text) == ["b"])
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

    @Test func closeButtonClosesTheCardAndSitsAboveTheScrolledContent() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip") }
        #expect(!present(window, id: "task-close"), "nothing to close while the card is shut")
        host.ui.cardExpanded = true
        try await window.runUntil { present(window, id: "task-close") && present(window, id: "task-panel") }
        let close = try window.element(identifier: "task-close")
        #expect(close.label == "Close task")
        let strip = try window.element(identifier: "task-strip").frame
        #expect(close.frame.maxY.value <= (try window.element(identifier: "task-panel")).frame.minY.value + 0.5,
                "above the scrolled content, so it is always in view")
        #expect(strip.maxX.value - close.frame.maxX.value <= 20, "at the right end")
        let toggle = try window.element(identifier: "task-strip-toggle").frame
        #expect(toggle.size.height.value == strip.size.height.value, "the toggle fills the strip beside the x")
        try window.click(close)
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
    }

    @Test func emptySpaceOfTheOpenCardHeaderClosesIt() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        host.ui.cardExpanded = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip") }
        let strip = try window.element(identifier: "task-strip").frame
        window.click(at: Point(x: Pixels(strip.minX.value + 200), y: Pixels(strip.minY.value + 3)))
        #expect(!host.ui.cardExpanded)
    }

    @Test func theClosedCardIsAChipWithTheCount() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-strip-toggle") }
        #expect(TaskStrip.short(card()) == "3 of 7")
        #expect(TaskStrip.short(TaskCard(goal: CardLine(text: "G", by: .model))) == "Task")
        let chip = try window.element(identifier: "task-strip-toggle").frame
        let composer = try window.element(identifier: "composer.bar").frame
        #expect(chip.size.width.value < 120)
        #expect(chip.maxY.value <= composer.minY.value)
        try window.click(window.element(identifier: "task-strip-toggle"))
        try await window.runUntil { present(window, id: "task-panel") }
        let panel = try window.element(identifier: "task-panel").frame
        #expect(panel.size.width.value <= 400)
        #expect(panel.maxY.value <= composer.minY.value)
    }

    @Test func escapeInACardFieldClosesKeepingTheTextAndLeavesTheReplyRunning() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        host.isGenerating = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-goal") }
        try window.typeText("!", into: window.element(identifier: "task-goal"))
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
        #expect(host.state.current.goal?.text == "Fix the failing image tests!")
        #expect(host.state.current.goal?.by == .user)
        #expect(host.stops == 0)
        // Ready to type, or to stop the reply with a second Escape.
        try await window.runUntil { host.ui.composer.hasFocus }
    }

    @Test func escapeInAnAddFieldKeepsTheNewStep() async throws {
        let host = CardStubHost()
        // A short card, so the add button is in the panel's view.
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        host.ui.cardExpanded = true
        host.ui.cardEditing = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "task-plan-add") }
        try window.click(window.element(identifier: "task-plan-add"))
        try await window.runUntil { present(window, id: "task-plan-new") }
        try window.typeText("write docs", into: window.element(identifier: "task-plan-new"))
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded }
        #expect(host.state.current.plan.map(\.text) == ["write docs"])
        host.ui.cardExpanded = true
        try await window.runUntil { present(window, id: "task-plan-add") }
        #expect(!present(window, id: "task-plan-new"), "the card reopens without the add field")
    }

    @Test func escapeInTheComposerClosesTheCardBeforeItStopsTheReply() async throws {
        let host = CardStubHost()
        host.state.record(card(), after: nil)
        host.ui.cardExpanded = true
        host.isGenerating = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "composer") }
        try window.typeText("x", into: window.element(identifier: "composer"))
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
        #expect(host.stops == 0)
        window.typeKey(.escape)
        try await window.runUntil { host.stops == 1 }
        #expect(host.ui.composer.draft == "x")
    }

    @Test func escapeStopsTheReplyWhenTheOpenCardHasNothingToShow() async throws {
        let host = CardStubHost()
        host.ui.cardExpanded = true
        host.isGenerating = true
        let window = try window(host)
        try await window.runUntil { present(window, id: "composer") }
        #expect(!present(window, id: "task-panel"))
        try window.typeText("x", into: window.element(identifier: "composer"))
        window.typeKey(.escape)
        try await window.runUntil { host.stops == 1 }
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

    @Test func sessionKeepsFactRowsOnlyWhenToolBlocksChange() async throws {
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
        await f.tearDown()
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

/// A line of the card is text in a button until it is pressed, and a field only while it is in use.
extension TaskCardViewTests {
    private static let lines = ["task-goal", "task-plan-text-0", "task-now", "task-next", "task-decision-0"]

    private func lineCard() -> CardStubHost {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "goal", by: .model), plan: [PlanItem(text: "step", status: .todo)],
                                   planBy: .model, now: CardLine(text: "now", by: .model),
                                   next: CardLine(text: "next", by: .model),
                                   decisions: [CardLine(text: "decided", by: .model)]), after: nil)
        return host
    }

    private func isField(_ window: TestWindow, _ id: String) throws -> Bool {
        try window.element(identifier: id).role == .textField
    }

    private func settle(_ window: TestWindow) async throws {
        for _ in 0..<4 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func everyLineIsAButtonUntilPressedAndAgainOnceLeft() async throws {
        let host = lineCard()
        let window = try await open(host)
        for id in Self.lines {
            #expect(try !isField(window, id), "\(id)")
            let before = try window.element(identifier: id).frame
            try window.click(window.element(identifier: id))
            try await settle(window)
            #expect(try isField(window, id), "\(id)")
            #expect(try window.element(identifier: id).isFocused, "\(id)")
            // Nothing below it moves.
            #expect(try window.element(identifier: id).frame.size.height == before.size.height, "\(id)")
            #expect(try window.element(identifier: id).frame.minY == before.minY, "\(id)")
        }
        #expect(try !isField(window, "task-goal"), "left with nothing typed")
    }

    @Test(arguments: [KeyEquivalent.space, .return]) func theKeyboardOpensALineAndTypesAtItsEnd(key: KeyEquivalent) async throws {
        let host = lineCard()
        let window = try await open(host)
        try window.focus(window.element(identifier: "task-now"))
        window.typeKey(key)
        try await settle(window)
        #expect(try window.element(identifier: "task-now").isFocused)
        window.typeText("!")
        window.typeKey(.return)
        try await window.runUntil { host.state.current.now?.text == "now!" }
        // Return leaves the keyboard in the line.
        #expect(try isField(window, "task-now"))
        window.typeKey(.tab)
        try await settle(window)
        #expect(try !isField(window, "task-now"))
        #expect((try? window.elements(role: .button))?.contains { $0.isFocused } == true, "Tab moves on")
    }

    @Test func voiceOverReadsTheLineAndItsPressOpensIt() async throws {
        let host = lineCard()
        let window = try await open(host)
        let line = try window.element(identifier: "task-goal")
        #expect(line.role == .button && line.label == "Goal" && line.value == "goal")
        #expect(try window.performAccessibilityAction(.press, on: line))
        try await settle(window)
        #expect(try window.element(identifier: "task-goal").isFocused)
    }

    @Test func aDraftEqualToItsLineIsNone() async throws {
        let host = lineCard()
        let window = try await open(host)
        try window.click(window.element(identifier: "task-goal"))
        try await settle(window)
        window.typeText("!")
        #expect(!host.ui.cardDraftKeys.isEmpty)
        window.typeKey(.delete)
        window.tick()
        #expect(host.ui.cardDraftKeys.isEmpty)
        #expect(try isField(window, "task-goal"), "still being typed in")
    }

    @Test func anEmptiedFieldLeftByScrollingSaysNotSaved() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        host.log.appendUser("last")
        let window = try await open(host)
        try window.click(window.element(identifier: "task-goal"))
        try await settle(window)
        window.typeKey(.delete)
        for delta: Float in [400, -400] {
            for _ in 0..<40 {
                try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: Pixels(delta).value)
                window.tick()
            }
        }
        try await window.runUntil { (try? window.element(label: "not saved")) != nil }
    }

    @Test func theAdderThatTakesARewordedStepTakesTheKeyboard() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-text-0"))
        try await settle(window)
        // The step's text is replaced by what is typed.
        window.typeKey(.delete)
        window.typeText("x")
        host.state.record(TaskCard(plan: [PlanItem(text: "b", status: .todo)], planBy: .model), after: nil)
        try await window.runUntil { present(window, id: "task-plan-new") }
        try await settle(window)
        window.typeText("yz")
        #expect(try window.element(identifier: "task-plan-new").value == "xyz")
    }

    @Test func editTheTaskSaysItIsOn() async throws {
        let host = lineCard()
        let window = try await open(host)
        #expect(try window.element(identifier: "task-edit").label == "Edit the task")
        try window.click(window.element(identifier: "task-edit"))
        try await settle(window)
        #expect(try window.element(identifier: "task-edit").label == "Stop editing the task")
    }
}

/// The card's height cap follows what the message box leaves of the chat.
extension TaskCardViewTests {
    @Test func theCardShrinksWhenTheMessageBoxGrows() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model),
                                   plan: (0..<14).map { PlanItem(text: "step \($0)", status: .todo) }), after: nil)
        host.ui.cardExpanded = true
        let window = try TestWindow(size: Size(width: Pixels(700), height: Pixels(450))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        let before = host.ui.chatHeight
        let panel = try window.element(identifier: "task-panel").frame.size.height.value
        try window.typeText("a", into: window.element(identifier: "composer"))
        for i in 1...7 {
            window.typeKey(.return, modifierFlags: .shift)
            window.typeText("line \(i)")
        }
        for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(host.ui.chatHeight < before - 80, "\(before) \(host.ui.chatHeight)")
        #expect(try window.element(identifier: "task-panel").frame.size.height.value < panel)
    }
}

/// Which field, if any, the adder takes the keyboard from.
extension TaskCardViewTests {
    private func frames(_ window: TestWindow) async throws {
        for _ in 0..<5 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
    }

    private func reword(_ host: CardStubHost) {
        host.state.record(TaskCard(plan: [PlanItem(text: "b", status: .todo)], planBy: .model), after: host.log.blocks.last?.id)
    }

    @Test(arguments: [false, true]) func theCardNeverTakesTheKeyboardFromTheMessageBox(closed: Bool) async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        let window = try await open(host)
        func scroll(_ delta: Float) throws {
            for _ in 0..<40 {
                try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: Pixels(delta).value)
                window.tick()
            }
        }
        try window.click(window.element(identifier: "task-plan-text-0"))
        try await frames(window)
        window.typeText("!")
        if closed {
            try window.click(window.element(identifier: "task-close"))
        } else {
            try scroll(400)
        }
        try await frames(window)
        #expect(!present(window, id: "task-plan-text-0"))
        try window.click(window.element(identifier: "composer"))
        window.typeText("hel")
        reword(host)
        try await frames(window)
        if closed {
            try window.click(window.element(identifier: "task-strip-toggle"))
        } else {
            try scroll(-400)
        }
        try await window.runUntil { present(window, id: "task-plan-new") }
        try await frames(window)
        window.typeText("lo")
        #expect(try window.element(identifier: "composer").value == "hello")
        #expect(try window.element(identifier: "task-plan-new").value == "a!")
        #expect((try? window.element(label: "not saved")) != nil)
    }

    /// "Answer again" rolls the card back to nothing, so the whole panel goes and a later one appears.
    @Test(arguments: [true, false]) func aCardRolledBackToNothingLeavesTheMessageBoxTheKeyboard(typed: Bool) async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-text-0"))
        try await frames(window)
        if typed { window.typeText("!") }
        host.state.record(TaskCard(), after: nil)
        try await window.runUntil { !present(window, id: "task-panel") }
        try window.click(window.element(identifier: "composer"))
        window.typeText("hel")
        reword(host)
        try await window.runUntil { present(window, id: "task-panel") }
        try await frames(window)
        window.typeText("lo")
        #expect(try window.element(identifier: "composer").value == "hello")
        if typed {
            #expect(try window.element(identifier: "task-plan-new").value == "a!")
            #expect((try? window.element(label: "not saved")) != nil)
        } else {
            #expect(!present(window, id: "task-plan-new"))
        }
    }

    @Test func removingATwinStepOpensNoAdder() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: ["a", "a"].map { PlanItem(text: $0, status: .todo) }, planBy: .model), after: nil)
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-text-1"))
        try await frames(window)
        try window.click(window.element(identifier: "task-plan-remove-0"))
        try await frames(window)
        #expect(host.state.current.plan.map(\.text) == ["a"])
        #expect(!present(window, id: "task-plan-new"))
    }

    @Test func escapeKeepsTheAddersOwnTextAndTheGoneLines() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        host.ui.cardEditing = true
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-add"))
        try await frames(window)
        window.typeText("mine")
        // Closing the card leaves the adder's text unsaved.
        try window.click(window.element(identifier: "task-close"))
        try await frames(window)
        try window.click(window.element(identifier: "task-strip-toggle"))
        try await frames(window)
        try window.click(window.element(identifier: "task-plan-text-0"))
        try await frames(window)
        window.typeText("!")
        reword(host)
        try await frames(window)
        #expect(try window.element(identifier: "task-plan-new").value == "mine a!")
        window.typeKey(.escape)
        try await window.runUntil { !present(window, id: "task-panel") }
        #expect(host.ui.cardDraft("task-plan-new") == "mine a!")
        #expect(host.state.current.plan.map(\.text) == ["b"])
    }

    @Test(arguments: [false, true]) func noKeysAreLostWhenAnUntypedOrEmptiedLineIsReworded(emptied: Bool) async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(plan: [PlanItem(text: "a", status: .todo)], planBy: .model), after: nil)
        let window = try await open(host)
        try window.click(window.element(identifier: "task-plan-text-0"))
        try await frames(window)
        if emptied { window.typeKey(.delete) }
        reword(host)
        try await frames(window)
        window.typeText("yz")
        #expect(try window.element(identifier: "task-plan-new").value == "yz")
        #expect(!host.ui.cardDrafts("task-plan-new").wantsKeyboard)
    }

    @Test func escapeOnALineButtonClosesTheCardAndLeavesTheReplyRunning() async throws {
        let host = CardStubHost()
        host.state.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        host.isGenerating = true
        let window = try await open(host)
        try window.focus(window.element(identifier: "task-goal"))
        window.typeKey(.escape)
        try await window.runUntil { !host.ui.cardExpanded && !present(window, id: "task-panel") }
        #expect(host.stops == 0)
        try await window.runUntil { host.ui.composer.hasFocus }
    }
}
