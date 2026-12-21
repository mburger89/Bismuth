import Foundation

/// The card as the model sees it, in two parts. The live part is plain text inside a wrapper, appended to the
/// newest tool result or user message on every step. The pinned part rides inside the compaction summary message. Each shrinks to its budget.
public enum TaskCardRenderer {
    static let opening = "[Task card — kept by Bismuth for this chat. Not a message from the user.]"
    static let closing = "[End of task card]"
    static let userSuffix = " (set by the user)"

    /// The part sent as the card on every step: goal, plan, now, next, decisions and the newest facts Bismuth
    /// recorded, in the wrapper. Nil when none of them is there. Over budget, done plan items collapse to a count, then the
    /// oldest decisions go, then the oldest of the facts. The goal, open plan items, now and next are never cut.
    /// `recent` is the chat's facts, oldest first; the newest three are shown. `contextUsed`, the tokens the last prompt took,
    /// adds the context line before the closing line, measured against the compaction point (`PromptEstimate.usableLimit`); it never makes a card on its own and is never cut.
    public static func renderLive(_ card: TaskCard, contextLength: Int,
                                  recent: [TaskFact] = [], toolsInUse: [String] = [],
                                  contextUsed: Int? = nil) -> String? {
        let recorded = Array(recent.suffix(recentFacts))
        if card.isLiveEmpty && recorded.isEmpty && toolsInUse.isEmpty { return nil }
        // The context line is never cut: its size comes off the budget, and it is always there.
        let line = contextUsed.map { contextLine(used: $0, of: PromptEstimate.usableLimit(contextLength: contextLength)) }
        let budget = TaskCard.budgetTokens(contextLength: contextLength) * 4 - (line.map { $0.utf8.count + 1 } ?? 0)
        func text(collapseDone: Bool, decisions: Int, facts: Int) -> String {
            liveLines(card, collapseDone: collapseDone, decisions: decisions,
                      recorded: recorded.suffix(facts), toolsInUse: toolsInUse, contextLine: line).joined(separator: "\n")
        }
        let all = recorded.count
        var stages: [(Bool, Int, Int)] = [(false, card.decisions.count, all), (true, card.decisions.count, all)]
        for keep in stride(from: card.decisions.count - 1, through: 0, by: -1) { stages.append((true, keep, all)) }
        for keep in stride(from: all - 1, through: 0, by: -1) { stages.append((true, 0, keep)) }
        for (collapseDone, decisions, facts) in stages {
            let candidate = text(collapseDone: collapseDone, decisions: decisions, facts: facts)
            if candidate.utf8.count <= budget { return candidate }
        }
        return card.isLiveEmpty && toolsInUse.isEmpty ? nil : text(collapseDone: true, decisions: 0, facts: 0)
    }

    /// The newest facts in few tokens: names only, a run of the same tool merged, and an outcome given for a failed item
    /// alone: `read file-03.txt, file-04.txt (error), file-05.txt; ran make (denied)`, or `… (all ok)` when every item worked.
    /// `Context: 18,400 of 32,768 tokens used (56%).` The percent is rounded down and stays within 0 to 100.
    static func contextLine(used: Int, of length: Int) -> String {
        let percent = length > 0 ? min(100, max(0, used * 100 / length)) : 0
        return "Context: \(TaskFact.grouped(used)) of \(TaskFact.grouped(length)) tokens used (\(percent)%)."
    }

    static func recordedText(_ facts: ArraySlice<TaskFact>) -> String {
        var groups: [(verb: String, items: [String], failed: Bool, count: Int)] = []
        for fact in facts {
            let verb = TaskFacts.verb(fact.tool)
            let item = TaskFacts.shortName(fact.target) + (fact.outcome == .ok ? "" : " (\(fact.outcome.rawValue))")
            if let last = groups.last, last.verb == verb {
                groups[groups.count - 1].items.append(item)
                groups[groups.count - 1].failed = last.failed || fact.outcome != .ok
                groups[groups.count - 1].count += 1
            } else {
                groups.append((verb, [item], fact.outcome != .ok, 1))
            }
        }
        return groups.map { group in
            var text = group.verb + " " + group.items.joined(separator: ", ")
            if !group.failed { text += group.count == 1 ? " (ok)" : " (all ok)" }
            return text
        }.joined(separator: "; ")
    }

    /// How many of the newest facts the live card shows.
    static let recentFacts = 3
    static let recordedHeading = "Done so far (recorded by Bismuth): "

    /// The part that changes only at a compaction, for the summary message: the record of the compacted steps and the
    /// earlier goals, with no wrapper. Nil when there are neither. Over budget, the oldest facts collapse into one line that
    /// names them by tool, then that line counts the oldest of them, then the earlier goals go.
    /// `toolsInUse` is the MCP tools used in the compacted steps; their line goes last.
    public static func renderPinned(_ card: TaskCard, facts: [TaskFact], contextLength: Int, toolsInUse: [String] = []) -> String? {
        let record = renderPinnedRecord(card, facts: facts, contextLength: contextLength)
        guard let line = toolsInUseLine(toolsInUse) else { return record }
        return record.map { $0 + "\n" + line } ?? line
    }

    static func toolsInUseLine(_ names: [String]) -> String? {
        names.isEmpty ? nil : "Tools in use: " + names.joined(separator: ", ")
    }

    private static func renderPinnedRecord(_ card: TaskCard, facts: [TaskFact], contextLength: Int) -> String? {
        if card.earlier.isEmpty && facts.isEmpty { return nil }
        let budget = TaskCard.pinnedBudgetTokens(contextLength: contextLength) * 4
        let layout = Layout(facts: facts)
        let earlier = card.earlier.isEmpty ? [] : ["Earlier in this chat:"]
            + card.earlier.map { "- " + $0.text + ($0.done ? " (done)" : " (not finished)") }
        let earlierSize = earlier.reduce(0) { $0 + $1.utf8.count + 1 }
        for withEarlier in [true, false] where withEarlier || !earlier.isEmpty {
            let base = withEarlier ? earlierSize : 0
            if let fit = layout.newestFactsThatFit(base: base, budget: budget) {
                let lines = layout.lines(keep: fit.keep, hidden: fit.hidden) + (withEarlier ? earlier : [])
                return lines.isEmpty ? nil : lines.joined(separator: "\n")
            }
        }
        let lines = layout.lines(keep: 0, hidden: facts.count)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func liveLines(_ card: TaskCard, collapseDone: Bool, decisions: Int,
                                  recorded: ArraySlice<TaskFact>, toolsInUse: [String], contextLine: String?) -> [String] {
        func mark(_ line: CardLine) -> String { line.by == .user ? line.text + userSuffix : line.text }
        var out = [opening]
        if let goal = card.goal {
            out.append((goal.by == .app ? "Goal (from your request): " : "Goal: ") + mark(goal))
        }
        if !card.plan.isEmpty {
            out.append(card.planBy == .user ? "Plan:" + userSuffix : "Plan:")
            let done = card.plan.filter { $0.status == .done }.count
            for item in card.plan {
                switch item.status {
                case .done where collapseDone: continue
                case .done: out.append("[x] " + item.text)
                case .doing: out.append("[>] " + item.text)
                case .todo: out.append("[ ] " + item.text)
                }
            }
            if collapseDone && done > 0 { out.append("(\(done) \(done == 1 ? "step" : "steps") done)") }
        }
        if let now = card.now { out.append("Now: " + mark(now)) }
        if let next = card.next { out.append("Next: " + mark(next)) }
        if decisions > 0, !card.decisions.isEmpty {
            out.append("Decisions:")
            for decision in card.decisions.suffix(decisions) { out.append("- " + mark(decision)) }
        }
        if !recorded.isEmpty { out.append(recordedHeading + recordedText(recorded)) }
        if let line = toolsInUseLine(toolsInUse) { out.append(line) }
        if let contextLine { out.append(contextLine) }
        out.append(closing)
        return out
    }

    /// The pinned record: the newest facts as full lines, the older ones in one line by name, grouped by tool.
    private struct Layout {
        let facts: [TaskFact]
        let factLines: [String]
        /// Bytes of the newest `k` fact lines, newline included: `suffix[k]`.
        let suffix: [Int]
        let earlier: EarlierLine

        init(facts: [TaskFact]) {
            self.facts = facts
            factLines = facts.map(\.line)
            var suffix = [0]
            suffix.reserveCapacity(factLines.count + 1)
            for line in factLines.reversed() { suffix.append(suffix[suffix.count - 1] + line.utf8.count + 1) }
            self.suffix = suffix
            earlier = EarlierLine(facts: facts)
        }

        /// The fewest of the oldest facts the earlier line must give as counts when the newest `keep` facts are full lines
        /// beside `base` bytes; nil when it can't fit even with every one counted.
        private func hidden(keep: Int, base: Int, budget: Int) -> Int? {
            let older = facts.count - keep
            var room = budget - base - suffix[keep]
            if !facts.isEmpty { room -= TaskCardRenderer.recordHeader.utf8.count + 1 }
            guard older > 0 else { return room >= 0 ? 0 : nil }
            room -= 1
            guard earlier.size(older: older, hidden: older) <= room else { return nil }
            var low = 0
            var high = older
            while low < high {
                let mid = (low + high) / 2
                if earlier.size(older: older, hidden: mid) <= room { high = mid } else { low = mid + 1 }
            }
            return low
        }

        /// How many of the newest facts go as full lines beside `base` bytes, the rest in the earlier line, and how many of the
        /// oldest that line counts rather than names; nil when even none fit. Every fact is named while that can fit: the most
        /// full lines that leave the earlier line naming all the rest; only when the names alone can't fit are the oldest counted.
        func newestFactsThatFit(base: Int, budget: Int) -> (keep: Int, hidden: Int)? {
            let count = facts.count
            if let hidden = hidden(keep: count, base: base, budget: budget) { return (count, hidden) }
            guard let atZero = hidden(keep: 0, base: base, budget: budget) else { return nil }
            guard atZero == 0 else { return (0, atZero) }
            var low = 0
            var high = count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if hidden(keep: mid, base: base, budget: budget) == 0 { low = mid } else { high = mid - 1 }
            }
            return (low, 0)
        }

        /// The record heading, the earlier line for the older facts and the newest `keep` full lines.
        func lines(keep: Int, hidden: Int) -> [String] {
            guard !facts.isEmpty else { return [] }
            var out = [TaskCardRenderer.recordHeader]
            let older = facts.count - keep
            if older > 0 { out.append(earlier.text(older: older, hidden: hidden)) }
            out.append(contentsOf: factLines[older...])
            return out
        }
    }

    static let recordHeader = "Done so far (Bismuth's record):"

    /// `Earlier: read file-01.txt, file-02.txt (all ok); listed notes (all ok); failed: read gone.txt (error)` for the oldest
    /// facts: names grouped by tool, in the order each tool was first used, failures named apart. Over its room, the oldest
    /// facts are given as a count instead (`read 9 files, then file-10.txt (all ok)`). Sizes come from running sums, so
    /// finding the fit never builds the text.
    struct EarlierLine {
        private let facts: [TaskFact]
        /// Tools in the order they were first used.
        private let tools: [String]
        private let tool: [Int]
        private let names: [String]
        /// Per tool, over `facts[0..<i]`: ok facts, bytes of their names each with ", ", and failures.
        private let okCount: [[Int]]
        private let okBytes: [[Int]]
        private let failedOfTool: [[Int]]
        /// Over `facts[0..<i]`: failures, and bytes of each failure's text with ", ".
        private let failCount: [Int]
        private let failBytes: [Int]

        init(facts: [TaskFact]) {
            self.facts = facts
            var tools: [String] = []
            var index: [String: Int] = [:]
            var tool: [Int] = []
            for fact in facts {
                if index[fact.tool] == nil { index[fact.tool] = tools.count; tools.append(fact.tool) }
                tool.append(index[fact.tool] ?? 0)
            }
            self.tools = tools
            self.tool = tool
            names = facts.map { TaskFacts.shortName($0.target) }
            var okCount = [[Int]](repeating: [0], count: tools.count)
            var okBytes = okCount
            var failedOfTool = okCount
            var failCount = [0]
            var failBytes = [0]
            for (i, fact) in facts.enumerated() {
                for t in tools.indices {
                    let ok = t == tool[i] && fact.outcome == .ok
                    let failed = t == tool[i] && fact.outcome != .ok
                    okCount[t].append(okCount[t][i] + (ok ? 1 : 0))
                    okBytes[t].append(okBytes[t][i] + (ok ? names[i].utf8.count + 2 : 0))
                    failedOfTool[t].append(failedOfTool[t][i] + (failed ? 1 : 0))
                }
                let failed = fact.outcome != .ok
                failCount.append(failCount[i] + (failed ? 1 : 0))
                failBytes.append(failBytes[i] + (failed ? Self.failure(fact, name: names[i]).utf8.count + 2 : 0))
            }
            self.okCount = okCount
            self.okBytes = okBytes
            self.failedOfTool = failedOfTool
            self.failCount = failCount
            self.failBytes = failBytes
        }

        private static func failure(_ fact: TaskFact, name: String) -> String {
            "\(TaskFacts.verb(fact.tool)) \(name) (\(fact.outcome.rawValue))"
        }

        private static let lead = "Earlier: "
        private static let failedLead = "failed: "

        private func digits(_ number: Int) -> Int { String(number).utf8.count }

        /// Bytes of `text(older:hidden:)`.
        func size(older: Int, hidden: Int) -> Int {
            let hidden = min(hidden, older)
            var parts = 0
            var total = Self.lead.utf8.count
            for t in tools.indices where okCount[t][older] > 0 {
                let counted = okCount[t][hidden]
                let named = okCount[t][older] - counted
                var part = TaskFacts.verb(tools[t]).utf8.count + 1
                if counted > 0 {
                    let noun = TaskFacts.noun(tools[t])
                    part += digits(counted) + 1 + (counted == 1 ? noun.one : noun.many).utf8.count
                    if named > 0 { part += ", then ".utf8.count }
                }
                if named > 0 { part += okBytes[t][older] - okBytes[t][hidden] - 2 }
                part += failedOfTool[t][older] > 0 ? " (ok)".utf8.count : " (all ok)".utf8.count
                total += part
                parts += 1
            }
            if failCount[older] > 0 {
                let counted = failCount[hidden]
                let named = failCount[older] - counted
                var part = Self.failedLead.utf8.count
                if counted > 0 { part += digits(counted) + " earlier".utf8.count + (named > 0 ? 2 : 0) }
                if named > 0 { part += failBytes[older] - failBytes[hidden] - 2 }
                total += part
                parts += 1
            }
            return total + max(0, parts - 1) * 2
        }

        /// The line for `facts[0..<older]`, the oldest `hidden` of them as counts.
        func text(older: Int, hidden: Int) -> String {
            let hidden = min(hidden, older)
            var parts: [String] = []
            for t in tools.indices where okCount[t][older] > 0 {
                let counted = okCount[t][hidden]
                var shown: [String] = []
                for i in hidden..<older where tool[i] == t && facts[i].outcome == .ok { shown.append(names[i]) }
                var part = TaskFacts.verb(tools[t]) + " "
                if counted > 0 {
                    let noun = TaskFacts.noun(tools[t])
                    part += "\(counted) \(counted == 1 ? noun.one : noun.many)"
                    if !shown.isEmpty { part += ", then " }
                }
                part += shown.joined(separator: ", ")
                part += failedOfTool[t][older] > 0 ? " (ok)" : " (all ok)"
                parts.append(part)
            }
            if failCount[older] > 0 {
                let counted = failCount[hidden]
                var shown: [String] = []
                for i in hidden..<older where facts[i].outcome != .ok { shown.append(Self.failure(facts[i], name: names[i])) }
                var part = Self.failedLead
                if counted > 0 { part += "\(counted) earlier" + (shown.isEmpty ? "" : ", ") }
                part += shown.joined(separator: ", ")
                parts.append(part)
            }
            return Self.lead + parts.joined(separator: "; ")
        }
    }
}
