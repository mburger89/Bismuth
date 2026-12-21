import Foundation

public struct TaskUpdateError: Error, Equatable {
    public var message: String

    public init(message: String) { self.message = message }
}

/// The `task_update` tool: the model keeps the card's goal, plan, now, next and decisions current.
public enum TaskUpdate {
    static let goalLimit = 300
    static let planItemLimit = 20
    /// The one array parameter the tool-call parser lets through as plain text when it is not JSON.
    static let planParameter = "plan"
    static let planTextLimit = 120
    static let lineLimit = 200
    static let decisionLimit = 50
    public static let earlierLimit = 3

    public static let spec = ToolSpec(
        name: "task_update",
        description: """
            Keep the task card for this chat current. At the start of multi-step work, set the goal and the plan. \
            Tick steps as they finish (send the whole plan again with new statuses) and keep now and next current. \
            Record decisions that later steps depend on, one per call. When the user starts a different task, send a \
            new goal together with a new plan. Keep goals and plans marked as set by the user unless the user asks \
            for a change. The card is shown to you in every prompt, so there is no need to repeat it in your replies.
            """,
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "goal": .object(["type": .string("string"), "description": .string("What the user wants done")]),
                "plan": .object([
                    "type": .string("array"),
                    "description": .string("The whole plan, replacing the old one"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "text": .object(["type": .string("string")]),
                            "status": .object(["type": .string("string"),
                                               "enum": .array([.string("todo"), .string("doing"), .string("done")])]),
                        ]),
                        "required": .array([.string("text"), .string("status")]),
                    ]),
                ]),
                "now": .object(["type": .string("string"), "description": .string("What you are doing now")]),
                "next": .object(["type": .string("string"), "description": .string("What comes next")]),
                "decision": .object(["type": .string("string"),
                                     "description": .string("A decision later steps depend on; appended")]),
            ]),
        ]),
        isReadOnly: true, group: .chat)

    public static let successText = "Task card updated."

    public static func apply(_ arguments: [String: JSONValue], to card: inout TaskCard,
                             at date: Date) -> Result<String, TaskUpdateError> {
        let goal: Field, now: Field, next: Field, decision: Field
        do {
            goal = try field("goal", arguments)
            now = try field("now", arguments)
            next = try field("next", arguments)
            decision = try field("decision", arguments)
        } catch let error as TaskUpdateError {
            return .failure(error)
        } catch { return .failure(TaskUpdateError(message: "Error: bad arguments.")) }
        let newGoal = goal.text, newDecision = decision.text
        let planError = TaskUpdateError(message: "Error: \"plan\" must be a list of {text, status} items.")
        let known = card.plan
        var plan: [PlanItem]?
        switch arguments["plan"] {
        case nil, .null?: break
        case .array(let items)?:
            var parsed: [PlanItem] = []
            for item in items {
                if case .string(let line) = item {
                    // A step written as a bare string; a blank one is skipped.
                    if let step = planStep(line) { parsed.append(planItem(step, known: known)) }
                    continue
                }
                guard case .object(let fields) = item, let itemText = normalized(fields["text"]),
                      case .string(let raw)? = fields["status"],
                      let status = PlanStatus(rawValue: raw.lowercased()) else {
                    return .failure(TaskUpdateError(message: "Error: each plan item needs text and a status of todo, doing or done."))
                }
                parsed.append(PlanItem(text: cut(itemText, planTextLimit), status: status))
            }
            plan = Array(parsed.prefix(planItemLimit))
        case .string(let text)?:
            // The model wrote the plan as a list in plain text, one step a line.
            guard let steps = planSteps(fromText: text) else { return .failure(planError) }
            // One plain sentence, no list mark, is one step, but it does not replace a plan of several steps.
            if steps.count == 1, !steps[0].marked, known.count > 1 { return .failure(planError) }
            plan = Array(steps.map { planItem($0, known: known) }.prefix(planItemLimit))
        default:
            return .failure(planError)
        }
        guard newGoal != nil || plan != nil || !now.isAbsent || !next.isAbsent || newDecision != nil else {
            return .failure(TaskUpdateError(message: "Error: task_update needs at least one of goal, plan, now, next or decision."))
        }

        var updated = card
        if let newGoal, let plan {
            let capped = cut(newGoal, goalLimit)
            let known = Set(updated.plan.map { $0.text.lowercased() })
            let carriesOver = plan.contains { known.contains($0.text.lowercased()) }
            if let old = updated.goal, old.text != capped, !carriesOver, old.by != .app {
                let done = !updated.plan.isEmpty && updated.plan.allSatisfy { $0.status == .done }
                updated.earlier.insert(EarlierGoal(text: old.text, done: done), at: 0)
                updated.earlier = Array(updated.earlier.prefix(earlierLimit))
                updated.now = nil
                updated.next = nil
                updated.decisions = []
            }
            updated.goal = CardLine(text: capped, by: .model)
            updated.plan = plan
            updated.planBy = .model
        } else if let newGoal {
            updated.goal = CardLine(text: cut(newGoal, goalLimit), by: .model)
        } else if let plan {
            updated.plan = plan
            updated.planBy = .model
        }
        if !now.isAbsent { updated.now = now.text.map { CardLine(text: cut($0, lineLimit), by: .model) } }
        if !next.isAbsent { updated.next = next.text.map { CardLine(text: cut($0, lineLimit), by: .model) } }
        if let newDecision {
            let line = CardLine(text: cut(newDecision, lineLimit), by: .model)
            if !updated.decisions.contains(where: { $0.text == line.text }) {
                updated.decisions.append(line)
                if updated.decisions.count > decisionLimit {
                    updated.decisions.removeFirst(updated.decisions.count - decisionLimit)
                }
            }
        }
        updated.updatedAt = date
        updated.updatedBy = .model
        card = updated
        return .success(successText)
    }

    /// A step written as a line of text. `status` is nil when the line gives none (no `[x]` or `[ ]`); `marked` says it had a list
    /// mark or a box, so it is plainly part of a list.
    private struct ParsedStep {
        var text: String
        var status: PlanStatus?
        var marked: Bool
    }

    private static func planStep(_ line: String) -> ParsedStep? {
        var rest = Substring(line.trimmingCharacters(in: .whitespacesAndNewlines))
        var marked = false
        // List mark: "1.", "1)", "-", "*" or a bullet, followed by a space.
        if let mark = rest.firstMatch(of: /^(?:\d+[.)]|[-*•])(?:\s+|$)/) { rest = rest[mark.range.upperBound...]; marked = true }
        var status: PlanStatus?
        if let box = rest.firstMatch(of: /^\[([ xX])\](?:\s+|$)/) {
            status = box.output.1 != " " ? .done : .todo
            rest = rest[box.range.upperBound...]
            marked = true
        }
        guard let text = normalized(.string(String(rest))) else { return nil }
        return ParsedStep(text: cut(text, planTextLimit), status: status, marked: marked)
    }

    /// The plan item for a step: its own status when the line gave one, else the status of the card's step with the same text
    /// (case and extra spaces ignored), else todo, as for a step the model has not started.
    private static func planItem(_ step: ParsedStep, known: [PlanItem]) -> PlanItem {
        func key(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() }
        let status = step.status ?? known.first { key($0.text) == key(step.text) }?.status ?? .todo
        return PlanItem(text: step.text, status: status)
    }

    /// The steps of a plan written as text, one a line. Nil when no line holds a step.
    private static func planSteps(fromText text: String) -> [ParsedStep]? {
        let steps = text.split(whereSeparator: \.isNewline).compactMap { planStep(String($0)) }
        return steps.isEmpty ? nil : steps
    }

    /// A string argument: absent, present but blank (clears now and next), or text.
    private enum Field {
        case absent, blank, text(String)

        var isAbsent: Bool { if case .absent = self { return true } else { return false } }
        /// The text, or nil when absent or blank.
        var text: String? { if case .text(let t) = self { return t } else { return nil } }
    }

    private static func field(_ key: String, _ arguments: [String: JSONValue]) throws -> Field {
        switch arguments[key] {
        case nil, .null?: return .absent
        case .string(let s)?: return normalized(.string(s)).map(Field.text) ?? .blank
        default: throw TaskUpdateError(message: "Error: \"\(key)\" must be a string.")
        }
    }

    /// A non-blank string with whitespace runs, newlines included, collapsed to single spaces.
    private static func normalized(_ value: JSONValue?) -> String? {
        guard case .string(let s)? = value else { return nil }
        let collapsed = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func cut(_ s: String, _ limit: Int) -> String {
        s.count <= limit ? s : String(s.prefix(limit - 1)) + "…"
    }
}
