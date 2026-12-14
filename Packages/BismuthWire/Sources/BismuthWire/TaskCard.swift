import Foundation

/// Who wrote a line of the task card.
public enum CardAuthor: String, Codable, Sendable { case model, user, app }

public struct CardLine: Codable, Sendable, Equatable {
    public var text: String
    public var by: CardAuthor

    public init(text: String, by: CardAuthor) {
        self.text = text
        self.by = by
    }
}

public enum PlanStatus: String, Codable, Sendable { case todo, doing, done }

public struct PlanItem: Codable, Sendable, Equatable {
    public var text: String
    public var status: PlanStatus

    public init(text: String, status: PlanStatus) {
        self.text = text
        self.status = status
    }
}

/// A goal the chat has moved on from, kept for context.
public struct EarlierGoal: Codable, Sendable, Equatable {
    public var text: String
    public var done: Bool

    public init(text: String, done: Bool) {
        self.text = text
        self.done = done
    }
}

/// The short working notes Bismuth keeps for a chat and sends at the end of every request. Data only; the logic
/// that edits and renders it lives elsewhere.
public struct TaskCard: Codable, Sendable, Equatable {
    public var goal: CardLine?
    public var plan: [PlanItem]
    public var planBy: CardAuthor?
    public var now: CardLine?
    public var next: CardLine?
    public var decisions: [CardLine]
    public var earlier: [EarlierGoal]
    public var updatedAt: Date?
    public var updatedBy: CardAuthor?

    public init(goal: CardLine? = nil, plan: [PlanItem] = [], planBy: CardAuthor? = nil, now: CardLine? = nil,
                next: CardLine? = nil, decisions: [CardLine] = [], earlier: [EarlierGoal] = [],
                updatedAt: Date? = nil, updatedBy: CardAuthor? = nil) {
        self.goal = goal
        self.plan = plan
        self.planBy = planBy
        self.now = now
        self.next = next
        self.decisions = decisions
        self.earlier = earlier
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
    }

    /// True when nothing is written on the card.
    public var isEmpty: Bool {
        goal == nil && plan.isEmpty && now == nil && next == nil && decisions.isEmpty && earlier.isEmpty
    }

    /// The most tokens the live part of the card (goal, plan, now, next, decisions) may take as sent, which is every step.
    public static func budgetTokens(contextLength: Int) -> Int { min(400, contextLength / 20) }

    /// The most tokens the pinned part (facts of compacted steps, earlier goals) may take inside the summary message: the whole
    /// card's cap less the live cap, so both parts together never pass the whole cap.
    public static func pinnedBudgetTokens(contextLength: Int) -> Int {
        wholeBudgetTokens(contextLength: contextLength) - budgetTokens(contextLength: contextLength)
    }

    /// The most tokens both parts take together, as a summary request reads the whole card.
    public static func wholeBudgetTokens(contextLength: Int) -> Int { min(1_200, contextLength / 10) }

    /// The most characters of an app-set goal.
    public static let requestGoalLimit = 200

    /// A goal from the user's request: its first 200 characters, cut at the last sentence end within them if there is one,
    /// else at a word boundary with an ellipsis. Nil for a blank request.
    public static func goalText(fromRequest request: String) -> String? {
        let text = request.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        guard text.count > requestGoalLimit else { return text }
        let head = String(text.prefix(requestGoalLimit))
        let rest = text.dropFirst(requestGoalLimit)
        var end: String.Index?
        for index in head.indices where ".!?".contains(head[index]) {
            let next = head.index(after: index)
            if next == head.endIndex ? (rest.first?.isWhitespace ?? true) : head[next] == " " { end = next }
        }
        if let end { return String(head[..<end]) }
        if rest.first == " ", !head.isEmpty { return head + "…" }
        if let space = head.lastIndex(of: " ") { return String(head[..<space]) + "…" }
        return head + "…"
    }

    /// True when the live part has nothing to say.
    public var isLiveEmpty: Bool { goal == nil && plan.isEmpty && now == nil && next == nil && decisions.isEmpty }
}

/// The card as it stood after one block, so a truncated chat can bring the card back.
public struct TaskCardSnapshot: Codable, Sendable, Equatable {
    /// The block the card follows; nil is the start of the chat.
    public var afterBlockID: String?
    public var card: TaskCard

    public init(afterBlockID: String?, card: TaskCard) {
        self.afterBlockID = afterBlockID
        self.card = card
    }
}

public struct TaskCardState: Codable, Sendable, Equatable {
    public var current: TaskCard
    public var history: [TaskCardSnapshot]

    public init(current: TaskCard = TaskCard(), history: [TaskCardSnapshot] = []) {
        self.current = current
        self.history = history
    }
}

extension TaskCardState {
    /// Sets the current card. A snapshot with the same anchor as the last one is replaced, so a block has at most one.
    public mutating func record(_ card: TaskCard, after blockID: String?) {
        current = card
        let snapshot = TaskCardSnapshot(afterBlockID: blockID, card: card)
        if let last = history.last, last.afterBlockID == blockID {
            history[history.count - 1] = snapshot
        } else {
            history.append(snapshot)
        }
    }

    /// Drops the snapshots that follow blocks no longer in the chat; the card goes back to the last one left.
    public mutating func rollBack(keeping blockIDs: Set<String>) {
        history.removeAll { snapshot in
            guard let id = snapshot.afterBlockID else { return false }
            return !blockIDs.contains(id)
        }
        current = history.last?.card ?? TaskCard()
    }

    /// Empties the card and returns the state from before, which the app keeps for undo.
    public mutating func clear(after blockID: String?) -> TaskCardState {
        let before = self
        record(TaskCard(), after: blockID)
        return before
    }
}
