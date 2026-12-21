import Foundation

/// What a compaction covers and keeps, decided before the summary is written.
public struct CompactionPlan: Sendable, Equatable {
    /// Everything the chat's compactions cover once this one is made: earlier ranges and the new blocks together.
    public var covered: [BlockRange]
    /// The sendable blocks this compaction newly covers (not those an earlier compaction already covered), in order.
    public var coveredIDs: [String]
    /// The user message being answered; never covered.
    public var requestID: String?
    /// The blocks of the newest replies, kept as they are.
    public var tailIDs: [String]
    /// Tail tool blocks whose result is sent clipped.
    public var clipped: [String]
    /// Tool blocks covered in all, for the divider.
    public var coveredSteps: Int
}

/// Decides which blocks a compaction covers and which stay. A pure function of the blocks, safe to run off the main actor.
public enum CompactionPlanner {
    /// The longest an older tail result goes at, in characters (300 tokens).
    public static let clippedResultChars = 1_200

    /// Tokens the kept tail may take.
    public static func tailBudgetTokens(contextLength: Int) -> Int { contextLength / 5 }

    /// The most tokens a summary may take.
    public static func summaryCapTokens(contextLength: Int) -> Int { min(800, contextLength / 10) }

    public static func clipNotice(step: Int) -> String { "[Clipped — recall step \(step) for the full text.]" }

    /// Tokens for `chars` characters: characters / 4, rounded up.
    public static func tokens(chars: Int) -> Int { (chars + 3) / 4 }

    /// Tokens one message costs: its characters / 4, plus 8 for the message itself.
    public static func messageTokens(chars: Int) -> Int { tokens(chars: chars) + 8 }

    /// Characters of a call's arguments as JSON.
    public static func argumentChars(of call: ToolCall) -> Int {
        (try? JSONEncoder().encode(call.arguments).count) ?? 0
    }

    /// The line before the pinned part in the summary message.
    public static let pinnedHeading = "[Kept by Bismuth for the steps above — a record, not part of the summary.]"

    /// The summary as the model reads it, a user message. `pinned` is the card's pinned part (facts of the compacted
    /// steps, earlier goals); it goes after the summary text under a short heading. Kept in one place so how it is sent
    /// can change in one edit.
    public static func summaryMessage(_ summary: String, pinned: String? = nil) -> WireMessage {
        var content = "[Summary of earlier work in this chat and on this request so far — written by the model, not the user.]\n"
            + summary
        if let pinned, !pinned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content += "\n\n" + pinnedHeading + "\n" + pinned
        }
        return WireMessage(role: "user", content: content)
    }

    /// The ids of every block inside `ranges`, found in one pass.
    public static func coveredIDs(of ranges: [BlockRange], in blocks: [ChatBlock]) -> Set<String> {
        guard !ranges.isEmpty else { return [] }
        var ids: Set<String> = []
        var next = 0
        var inside = false
        for block in blocks {
            guard next < ranges.count else { break }
            if !inside, block.id == ranges[next].first { inside = true }
            guard inside else { continue }
            ids.insert(block.id)
            if block.id == ranges[next].last { inside = false; next += 1 }
        }
        return ids
    }

    /// Tool steps the compaction block `id` newly covers: those in its ranges that the compaction before it did not cover.
    /// This is the N of the divider; `CompactionRecord.coveredSteps` counts them cumulatively.
    public static func newSteps(ofCompaction id: String, in blocks: [ChatBlock]) -> Int {
        guard let at = blocks.firstIndex(where: { $0.id == id }), case .compaction(_, let record) = blocks[at] else { return 0 }
        var earlier: Set<String> = []
        for block in blocks[..<at].reversed() {
            if case .compaction(_, let previous) = block {
                earlier = coveredIDs(of: previous.covered, in: blocks)
                break
            }
        }
        let now = coveredIDs(of: record.covered, in: blocks)
        return blocks.reduce(0) { count, block in
            if case .tool(let toolID, _) = block, now.contains(toolID), !earlier.contains(toolID) { count + 1 } else { count }
        }
    }

    /// The newest compaction block's record.
    static func newestRecord(in blocks: [ChatBlock]) -> CompactionRecord? {
        for block in blocks.reversed() {
            if case .compaction(_, let record) = block { return record }
        }
        return nil
    }

    struct Unit {
        var indices: [Int] = []
        var hasText = false
        var hasTool = false
    }

    /// The units among `range`: a reply's text and thinking with the tool call that follows (or each call alone). Blocks in `skip` belong to none.
    static func units(in blocks: [ChatBlock], range: Range<Int>, skip: Set<String>) -> [Unit] {
        var result: [Unit] = []
        var current = Unit()
        func close() {
            if current.hasText || current.hasTool { result.append(current) }
            current = Unit()
        }
        for i in range where !skip.contains(blocks[i].id) {
            switch blocks[i] {
            case .assistantText(_, let text, _) where text.allSatisfy(\.isWhitespace):
                // A reply of only whitespace (some models send "\n" after a call) is no unit: it rides with the step before it.
                current.indices.append(i)
            case .assistantText, .thinking:
                if current.hasTool { close() }
                current.indices.append(i)
                if case .assistantText = blocks[i] { current.hasText = true }
            case .tool:
                // Each call with its result is a unit of its own, so replies that are only a call stay apart.
                if current.hasTool { close() }
                current.indices.append(i)
                current.hasTool = true
            case .user, .notice, .compaction:
                break
            }
        }
        close()
        return result
    }

    /// Tokens a unit costs, counted the way `PromptEstimate` counts a prompt: the assistant message with its call names and
    /// arguments, and each result, at the content margin, plus 8 a message and 24 a call. An older unit's long results count
    /// as clipped.
    static func cost(of unit: Unit, in blocks: [ChatBlock], newest: Bool, turnStart: Int = .max,
                     pictureCost: ((ChatBlock) -> Int)? = nil) -> Int {
        var assistantChars = 0
        var reasoningChars = 0
        var assistantMessage = false
        var calls = 0
        var total = 0
        for i in unit.indices {
            switch blocks[i] {
            case .assistantText(_, let text, _):
                assistantChars += text.count
                assistantMessage = true
            case .tool(_, let record):
                assistantChars += record.call.name.count + argumentChars(of: record.call)
                assistantMessage = true
                calls += 1
                total += pictureCost?(blocks[i]) ?? 0
                let length = ChatLog.toolContent(record).count
                total += PromptEstimate.messageTokens(chars: newest || length <= clippedResultChars
                    ? length : clippedResultChars + clipNotice(step: 1_000).count + 1)
            case .thinking(_, let text) where i > turnStart:
                // The current turn's thinking goes back as reasoning (`ChatLog.wireMessages`), and counts as message text.
                reasoningChars += text.trimmingCharacters(in: .whitespacesAndNewlines).count
            default:
                break
            }
        }
        return total + (assistantMessage ? PromptEstimate.messageTokens(chars: assistantChars + reasoningChars, calls: calls) : 0)
    }

    /// The most tokens the prompt right after a compaction should take: 55% of the context, leaving room for the next steps.
    public static func targetTokens(contextLength: Int) -> Int { contextLength * 55 / 100 }

    /// Tokens the prompt after a compaction is projected to take besides the kept tail: `fixedTokens` (tools, system prompt,
    /// live card), the request, and the summary message at its cap with the pinned card at its cap.
    static func projectedBase(request: ChatBlock, contextLength: Int, fixedTokens: Int,
                              pictureCost: ((ChatBlock) -> Int)? = nil) -> Int {
        var requestChars = 0
        if case .user(_, let text, _) = request { requestChars = text.count }
        return fixedTokens + PromptEstimate.messageTokens(chars: requestChars) + (pictureCost?(request) ?? 0)
            + summaryCapTokens(contextLength: contextLength) + TaskCard.pinnedBudgetTokens(contextLength: contextLength)
            + PromptEstimate.messageTokens(chars: 0)
    }

    /// `pictureCost` is what a block's pictures cost when sent (``ImagePolicy/blockCost(_:_:)``), so the plan agrees with the
    /// send-time estimate; without it pictures count nothing.
    /// The plan for compacting `blocks` at `contextLength`, or nil when there is no request or nothing would be covered.
    /// The kept tail takes at most 20% of the context by the estimate. When the projected prompt after the compaction
    /// (`fixedTokens` for the tools, system prompt and live card, plus the request, summary, pinned card and tail) would
    /// pass 55% of the context, the oldest tail steps are covered too, down to the newest step alone.
    public static func plan(blocks: [ChatBlock], contextLength: Int, fixedTokens: Int = 0,
                            pictureCost: ((ChatBlock) -> Int)? = nil) -> CompactionPlan? {
        guard let requestIndex = blocks.lastIndex(where: { if case .user = $0 { true } else { false } }) else { return nil }
        let prior = newestRecord(in: blocks).map { coveredIDs(of: $0.covered, in: blocks) } ?? []

        // Replies after the request; when there are none, the replies just before it (compaction at send time).
        var units = units(in: blocks, range: (requestIndex + 1)..<blocks.count, skip: prior)
        if units.isEmpty {
            let before = blocks[..<requestIndex].lastIndex(where: { if case .user = $0 { true } else { false } }).map { $0 + 1 } ?? 0
            units = Self.units(in: blocks, range: before..<requestIndex, skip: prior)
        }

        var tail: [Unit] = []
        var costs: [Int] = []
        var used = 0
        let budget = tailBudgetTokens(contextLength: contextLength)
        for (n, unit) in units.reversed().enumerated() {
            let cost = cost(of: unit, in: blocks, newest: n == 0, turnStart: requestIndex, pictureCost: pictureCost)
            if n > 0, used + cost > budget { break }
            used += cost
            tail.insert(unit, at: 0)
            costs.insert(cost, at: 0)
        }
        // Over the post-compaction target, cover the oldest kept steps too; the newest always stays.
        let base = projectedBase(request: blocks[requestIndex], contextLength: contextLength, fixedTokens: fixedTokens,
                                 pictureCost: pictureCost)
        while tail.count > 1, base + used > targetTokens(contextLength: contextLength) {
            used -= costs.removeFirst()
            tail.removeFirst()
        }
        let tailIndices = Set(tail.flatMap(\.indices))
        let newestStart = units.last?.indices.first ?? requestIndex

        var newIDs: [String] = []
        for i in 0..<newestStart where i != requestIndex && !tailIndices.contains(i) && !prior.contains(blocks[i].id) {
            switch blocks[i] {
            case .user, .assistantText, .tool: newIDs.append(blocks[i].id)
            case .thinking, .notice, .compaction: break
            }
        }
        guard !newIDs.isEmpty else { return nil }
        // A covered reply's thinking is covered with it (the ranges say so); the summary reads it, as it holds what the model
        // found between its steps. Ids stay in chat order.
        let withReplies = Set(newIDs)
        let coveredRanges = ranges(covering: prior.union(withReplies), in: blocks)
        let inRanges = coveredIDs(of: coveredRanges, in: blocks)
        newIDs = blocks.compactMap { block in
            switch block {
            case .user, .assistantText, .tool: withReplies.contains(block.id) ? block.id : nil
            case .thinking: inRanges.contains(block.id) && !prior.contains(block.id) ? block.id : nil
            case .notice, .compaction: nil
            }
        }

        var clipped: [String] = []
        for unit in tail.dropLast() {
            for i in unit.indices {
                if case .tool(let id, let record) = blocks[i], ChatLog.toolContent(record).count > clippedResultChars { clipped.append(id) }
            }
        }
        let all = prior.union(withReplies)
        return CompactionPlan(
            covered: coveredRanges, coveredIDs: newIDs, requestID: blocks[requestIndex].id,
            tailIDs: tail.flatMap { $0.indices.map { blocks[$0].id } }, clipped: clipped,
            coveredSteps: blocks.reduce(0) { count, block in
                if case .tool(let id, _) = block, all.contains(id) { count + 1 } else { count }
            })
    }

    /// Contiguous runs of the covered blocks as id ranges. A thinking block goes with the reply that follows it; notices and
    /// compaction blocks sit inside a range but never start or end one.
    static func ranges(covering ids: Set<String>, in blocks: [ChatBlock]) -> [BlockRange] {
        var flags = [Int8](repeating: 0, count: blocks.count)   // 1 covered, -1 not, 0 neutral
        var nextCovered = false
        for i in blocks.indices.reversed() {
            switch blocks[i] {
            case .user, .assistantText, .tool:
                nextCovered = ids.contains(blocks[i].id)
                flags[i] = nextCovered ? 1 : -1
            case .thinking: flags[i] = nextCovered ? 1 : -1
            case .notice, .compaction: break
            }
        }
        var result: [BlockRange] = []
        var first: String?
        var last: String?
        for i in blocks.indices {
            switch flags[i] {
            case 1:
                if first == nil { first = blocks[i].id }
                last = blocks[i].id
            case -1:
                if let a = first, let b = last { result.append(BlockRange(first: a, last: b)) }
                first = nil
                last = nil
            default: break
            }
        }
        if let a = first, let b = last { result.append(BlockRange(first: a, last: b)) }
        return result
    }
}
