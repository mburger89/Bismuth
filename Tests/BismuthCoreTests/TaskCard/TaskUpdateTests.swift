import Testing
import Foundation
@testable import BismuthCore

@Suite struct TaskUpdateTests {
    private let at = Date(timeIntervalSince1970: 1_000)

    private func item(_ text: String, _ status: String) -> JSONValue {
        .object(["text": .string(text), "status": .string(status)])
    }

    private func apply(_ args: [String: JSONValue], to card: inout TaskCard) -> Result<String, TaskUpdateError> {
        TaskUpdate.apply(args, to: &card, at: at)
    }

    @Test func specShape() {
        #expect(TaskUpdate.spec.name == "task_update")
        #expect(TaskUpdate.spec.group == .chat)
        #expect(TaskUpdate.spec.isReadOnly)
    }

    @Test func setsGoalAndPlan() {
        var card = TaskCard()
        let result = apply(["goal": .string("Ship it"), "plan": .array([item("a", "doing"), item("b", "todo")])],
                           to: &card)
        #expect(result == .success("Task card updated."))
        #expect(card.goal == CardLine(text: "Ship it", by: .model))
        #expect(card.plan == [PlanItem(text: "a", status: .doing), PlanItem(text: "b", status: .todo)])
        #expect(card.planBy == .model)
        #expect(card.updatedAt == at)
        #expect(card.updatedBy == .model)
    }

    @Test func ticksPlanItem() {
        var card = TaskCard(goal: CardLine(text: "G", by: .model),
                            plan: [PlanItem(text: "a", status: .doing), PlanItem(text: "b", status: .todo)])
        _ = apply(["plan": .array([item("a", "done"), item("b", "doing")]), "now": .string("on b")], to: &card)
        #expect(card.plan.map(\.status) == [.done, .doing])
        #expect(card.now == CardLine(text: "on b", by: .model))
        #expect(card.goal?.text == "G")
    }

    @Test func appendsDecision() {
        var card = TaskCard(decisions: [CardLine(text: "one", by: .user)])
        _ = apply(["decision": .string("two")], to: &card)
        #expect(card.decisions == [CardLine(text: "one", by: .user), CardLine(text: "two", by: .model)])
    }

    @Test func badStatusIsError() {
        var card = TaskCard()
        let message = "Error: each plan item needs text and a status of todo, doing or done."
        #expect(apply(["plan": .array([item("a", "finished")])], to: &card) == .failure(TaskUpdateError(message: message)))
        #expect(apply(["plan": .array([.object(["status": .string("todo")])])], to: &card)
                == .failure(TaskUpdateError(message: message)))
        #expect(card.isEmpty)
    }

    @Test func emptyArgumentsIsError() {
        var card = TaskCard()
        let message = "Error: task_update needs at least one of goal, plan, now, next or decision."
        #expect(apply([:], to: &card) == .failure(TaskUpdateError(message: message)))
        #expect(card.isEmpty)
    }

    @Test func newTaskMovesGoalToEarlier() {
        var card = TaskCard()
        for index in 1...5 {
            let status = index == 2 ? "doing" : "done"
            _ = apply(["goal": .string("goal \(index)"), "plan": .array([item("p\(index)", status)]),
                       "now": .string("now \(index)"), "decision": .string("d\(index)")], to: &card)
        }
        #expect(card.goal?.text == "goal 5")
        #expect(card.earlier == [EarlierGoal(text: "goal 4", done: true), EarlierGoal(text: "goal 3", done: true),
                                 EarlierGoal(text: "goal 2", done: false)])
        // Now, next and decisions cleared by the move, then set from the same call.
        #expect(card.now?.text == "now 5")
        #expect(card.decisions.map(\.text) == ["d5"])
    }

    @Test func newTaskWithoutPlanDoneIsNotDone() {
        var card = TaskCard(goal: CardLine(text: "old", by: .user), next: CardLine(text: "n", by: .model))
        _ = apply(["goal": .string("new"), "plan": .array([item("p", "todo")])], to: &card)
        #expect(card.earlier == [EarlierGoal(text: "old", done: false)])
        #expect(card.next == nil)
    }

    @Test func rewordingKeepsPlan() {
        var card = TaskCard(goal: CardLine(text: "old", by: .model), plan: [PlanItem(text: "a", status: .done)],
                            now: CardLine(text: "n", by: .model), decisions: [CardLine(text: "d", by: .model)])
        _ = apply(["goal": .string("reworded")], to: &card)
        #expect(card.goal?.text == "reworded")
        #expect(card.plan.count == 1)
        #expect(card.now != nil)
        #expect(card.decisions.count == 1)
        #expect(card.earlier.isEmpty)
    }

    @Test func longFieldsCapped() {
        var card = TaskCard()
        let long = { (n: Int) in String(repeating: "x", count: n) }
        let plan = (0..<25).map { _ in item(long(500), "todo") }
        _ = apply(["goal": .string(long(500)), "plan": .array(plan), "now": .string(long(500)),
                   "next": .string(long(500)), "decision": .string(long(500))], to: &card)
        #expect(card.goal?.text.count == 300)
        #expect(card.goal?.text.hasSuffix("…") == true)
        #expect(card.plan.count == 20)
        #expect(card.plan.allSatisfy { $0.text.count == 120 })
        #expect(card.now?.text.count == 200)
        #expect(card.next?.text.count == 200)
        #expect(card.decisions.first?.text.count == 200)
        for index in 0..<60 { _ = apply(["decision": .string("d\(index)")], to: &card) }
        #expect(card.decisions.count == 50)
        #expect(card.decisions.last?.text == "d59")
        #expect(card.decisions.first?.text == "d10")
    }

    @Test func userGoalReplacedBecomesModel() {
        var card = TaskCard(goal: CardLine(text: "mine", by: .user))
        _ = apply(["goal": .string("changed")], to: &card)
        #expect(card.goal?.by == .model)
    }

    @Test func wrongTypesAreErrorsAndLeaveCardUntouched() {
        var card = TaskCard(goal: CardLine(text: "G", by: .model))
        let before = card
        #expect(apply(["plan": .number(3)], to: &card)
                == .failure(TaskUpdateError(message: "Error: \"plan\" must be a list of {text, status} items.")))
        #expect(apply(["goal": .string("X"), "now": .number(3)], to: &card)
                == .failure(TaskUpdateError(message: "Error: \"now\" must be a string.")))
        #expect(card == before)
    }

    @Test func blankNowAndNextClear() {
        var card = TaskCard(now: CardLine(text: "n", by: .model), next: CardLine(text: "x", by: .model))
        #expect(apply(["now": .string("  ")], to: &card) == .success("Task card updated."))
        #expect(card.now == nil)
        #expect(card.next != nil)
        _ = apply(["next": .string("")], to: &card)
        #expect(card.next == nil)
        // A blank goal or decision is absent.
        #expect(apply(["goal": .string(" "), "decision": .string("")], to: &card)
                == .failure(TaskUpdateError(message: "Error: task_update needs at least one of goal, plan, now, next or decision.")))
    }

    @Test func slightlyChangedGoalWithSharedPlanItemIsNotNewTask() {
        var card = TaskCard(goal: CardLine(text: "Ship the app", by: .model),
                            plan: [PlanItem(text: "Write tests", status: .doing)],
                            now: CardLine(text: "n", by: .model), decisions: [CardLine(text: "d", by: .model)])
        _ = apply(["goal": .string("Ship the app today"),
                   "plan": .array([item("write  TESTS", "done"), item("Release", "todo")])], to: &card)
        #expect(card.earlier.isEmpty)
        #expect(card.now != nil)
        #expect(card.decisions.count == 1)
        #expect(card.goal?.text == "Ship the app today")
        #expect(card.plan.count == 2)
    }

    @Test func minorsStatusCaseNewlinesDuplicateDecisions() {
        var card = TaskCard()
        _ = apply(["plan": .array([item("a\nb  c", "Done")]), "decision": .string("use X")], to: &card)
        #expect(card.plan == [PlanItem(text: "a b c", status: .done)])
        _ = apply(["decision": .string("use  X")], to: &card)
        #expect(card.decisions.count == 1)
    }

    private func card(_ name: String) -> TaskCard { TaskCard(goal: CardLine(text: name, by: .model)) }

    @Test func historyOneEntryPerAnchor() {
        var state = TaskCardState()
        state.record(card("a"), after: "k3")
        state.record(card("b"), after: "k3")
        state.record(card("c"), after: "k5")
        #expect(state.history.count == 2)
        #expect(state.history[0].card.goal?.text == "b")
        #expect(state.current.goal?.text == "c")
    }

    @Test func rollBackToEditPoint() {
        var state = TaskCardState()
        state.record(card("a"), after: "k3")
        state.record(card("b"), after: "k5")
        state.record(card("c"), after: "k9")
        state.rollBack(keeping: ["k1", "k3", "k4", "k5"])
        #expect(state.history.count == 2)
        #expect(state.current == state.history[1].card)
        #expect(state.current.goal?.text == "b")
    }

    @Test func rollBackPastFirstIsEmpty() {
        var state = TaskCardState()
        state.record(card("a"), after: "k3")
        state.rollBack(keeping: ["k1"])
        #expect(state.history.isEmpty)
        #expect(state.current.isEmpty)
    }

    @Test func clearReturnsPreviousForUndo() {
        var state = TaskCardState()
        state.record(card("a"), after: "k3")
        let before = state.clear(after: "k4")
        #expect(state.current.isEmpty)
        #expect(state.history.count == 2)
        #expect(before.current.goal?.text == "a")
        #expect(before.history.count == 1)
        state = before
        #expect(state.current.goal?.text == "a")
    }

    // MARK: A plan written as plain text or as strings

    @Test func numberedTextBecomesSteps() {
        var card = TaskCard()
        let text = "1. Analyze the provided image.\n2) Identify the color.\n\n  - Say it.\n* [x] Done already\n3. [ ] Check\n-\n"
        #expect(apply(["plan": .string(text)], to: &card) == .success("Task card updated."))
        #expect(card.plan == [PlanItem(text: "Analyze the provided image.", status: .todo),
                              PlanItem(text: "Identify the color.", status: .todo),
                              PlanItem(text: "Say it.", status: .todo),
                              PlanItem(text: "Done already", status: .done),
                              PlanItem(text: "Check", status: .todo)])
        #expect(card.planBy == .model)
    }

    @Test func checkboxesAndPlainLines() {
        var card = TaskCard()
        _ = apply(["plan": .string("[X] first\n[ ] second\nthird\n- [x] fourth\n-5 degrees\n1.5 litres")], to: &card)
        #expect(card.plan == [PlanItem(text: "first", status: .done), PlanItem(text: "second", status: .todo),
                              PlanItem(text: "third", status: .todo), PlanItem(text: "fourth", status: .done),
                              PlanItem(text: "-5 degrees", status: .todo), PlanItem(text: "1.5 litres", status: .todo)])
    }

    @Test func arrayOfStringsBecomesSteps() {
        var card = TaskCard()
        _ = apply(["plan": .array([.string("Observe the image."), .string("2. Answer"), .string("[x] Look"), .string("  ")])],
                  to: &card)
        #expect(card.plan == [PlanItem(text: "Observe the image.", status: .todo), PlanItem(text: "Answer", status: .todo),
                              PlanItem(text: "Look", status: .done)])
    }

    @Test func textPlanKeepsTheLimits() {
        var card = TaskCard()
        let lines = (0..<25).map { "\($0 + 1). " + String(repeating: "x", count: 500) }.joined(separator: "\n")
        _ = apply(["plan": .string(lines)], to: &card)
        #expect(card.plan.count == 20)
        #expect(card.plan.allSatisfy { $0.text.count == 120 })
    }

    @Test func aBlankTextPlanIsStillAnError() {
        var card = TaskCard(plan: [PlanItem(text: "keep", status: .todo)])
        let before = card
        #expect(apply(["plan": .string(" \n - \n")], to: &card)
                == .failure(TaskUpdateError(message: "Error: \"plan\" must be a list of {text, status} items.")))
        #expect(card == before)
    }

    @Test func objectPlansAreHandledAsBefore() {
        var card = TaskCard()
        let message = "Error: each plan item needs text and a status of todo, doing or done."
        #expect(apply(["plan": .array([item("a", "doing"), .string("b")])], to: &card) == .success("Task card updated."))
        #expect(card.plan == [PlanItem(text: "a", status: .doing), PlanItem(text: "b", status: .todo)])
        #expect(apply(["plan": .array([item("a", "finished")])], to: &card) == .failure(TaskUpdateError(message: message)))
        #expect(apply(["plan": .array([.number(1)])], to: &card) == .failure(TaskUpdateError(message: message)))
    }

    // MARK: Steps repeated without a status keep the one they have

    @Test func bareStringsKeepTheStatusOfStepsTheCardHas() {
        var card = TaskCard(plan: [PlanItem(text: "Read the file", status: .done), PlanItem(text: "Fix the bug", status: .doing),
                                   PlanItem(text: "Run tests", status: .todo)])
        _ = apply(["plan": .array([.string("read  the FILE"), .string("2. fix the bug"), .string("Run tests"), .string("New step")])], to: &card)
        #expect(card.plan == [PlanItem(text: "read the FILE", status: .done), PlanItem(text: "fix the bug", status: .doing),
                              PlanItem(text: "Run tests", status: .todo), PlanItem(text: "New step", status: .todo)])
    }

    @Test func textLinesKeepStatusToo_andAGivenCheckboxWins() {
        var card = TaskCard(plan: [PlanItem(text: "one", status: .done), PlanItem(text: "two", status: .doing), PlanItem(text: "three", status: .done)])
        _ = apply(["plan": .string("1. One\n2. Two\n3. [ ] Three")], to: &card)
        #expect(card.plan.map(\.status) == [.done, .doing, .todo])
    }

    @Test func oneBarePlainSentenceIsOneStepOnASmallCard() {
        var card = TaskCard(plan: [PlanItem(text: "only", status: .doing)])
        #expect(apply(["plan": .string("Look at the picture and answer")], to: &card) == .success("Task card updated."))
        #expect(card.plan == [PlanItem(text: "Look at the picture and answer", status: .todo)])
        var empty = TaskCard()
        #expect(apply(["plan": .string("Just answer")], to: &empty) == .success("Task card updated."))
        #expect(empty.plan == [PlanItem(text: "Just answer", status: .todo)])
    }

    @Test func oneBarePlainSentenceCannotReplaceALongerPlan() {
        var card = TaskCard(plan: [PlanItem(text: "a", status: .done), PlanItem(text: "b", status: .todo)])
        let before = card
        #expect(apply(["plan": .string("Look at the picture and answer")], to: &card)
                == .failure(TaskUpdateError(message: "Error: \"plan\" must be a list of {text, status} items.")))
        #expect(card == before)
        // With a list mark it is a list, and goes through.
        #expect(apply(["plan": .string("1. Look at the picture")], to: &card) == .success("Task card updated."))
        #expect(card.plan == [PlanItem(text: "Look at the picture", status: .todo)])
    }
}
