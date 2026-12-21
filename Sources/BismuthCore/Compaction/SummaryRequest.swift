import Foundation

/// The request that has the model write a summary of the part of a chat being compacted. Pure functions of their inputs,
/// safe to run off the main actor.
public enum SummaryRequest {
    /// The summary used when the model's own is missing or unusable.
    public static let standIn = "Earlier messages are not shown. The task card lists what was done; use recall to look up details."

    /// The longest a covered thinking block goes into the summary request whole. A longer one keeps its first and last half of
    /// this many characters: the model often states a finding at either end, and the middle is the part that repeats itself.
    static let thinkingNoteLimit = 800

    /// The most chunks one compaction sends; when there are more, the oldest are left out.
    static let maxChunks = 4

    /// Tokens of transcript one summary request may carry: the context less two summaries (the previous one in, the new one
    /// out), the card and 256 for the instruction, less 25% slack for text that tokenizes worse than 4 characters a token
    /// (about 3 for code and digits). 4,137 at 8K.
    public static func chunkBudgetTokens(contextLength: Int) -> Int {
        max(256, (contextLength - 2 * CompactionPlanner.summaryCapTokens(contextLength: contextLength)
            - TaskCard.wholeBudgetTokens(contextLength: contextLength) - 256) * 3 / 4)
    }

    /// The summary a failed compaction keeps: the last good text with the stand-in sentence after it, or the stand-in alone.
    public static func failedSummary(keeping lastGood: String?) -> String {
        guard let lastGood, !lastGood.isEmpty, lastGood != standIn else { return standIn }
        return lastGood.hasSuffix(standIn) ? lastGood : lastGood + "\n\n" + standIn
    }

    /// A kept summary without the stand-in sentence the failure added, which is what the next summary builds on.
    public static func withoutStandIn(_ summary: String) -> String? {
        guard summary.hasSuffix(standIn) else { return summary }
        let kept = summary.dropLast(standIn.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? nil : kept
    }

    /// One block as plain text, or nil when the summary has no use for it.
    private static func render(_ block: ChatBlock, steps: [String: Int]) -> String? {
        switch block {
        case .user(_, let text, let images):
            var lines = ["User: " + text]
            for image in images {
                let kind = image.clip == nil ? "Image" : "Video"
                if let seen = image.recognizedText, !seen.isEmpty {
                    lines.append("[\(kind) \"\(image.name)\": \(seen.prefix(ImagePolicy.seenTextCharacterCap))]")
                } else {
                    lines.append("[\(kind) \"\(image.name)\"]")
                }
            }
            return lines.joined(separator: "\n")
        case .assistantText(_, let text, _):
            return "Assistant: " + text
        case .tool(let id, let record):
            let target = ToolSteps.target(of: record) ?? ""
            let full = ContextMarks.withoutNote(ChatLog.toolContent(record))
            let shown = full.prefix(CompactionPlanner.clippedResultChars)
            var line = "Step \(steps[id] ?? 0) — \(record.call.name)(\(target)) → \(ToolSteps.outcome(of: record).rawValue):\n\(shown)"
            // Without this line the summary reads a cut file as the whole file and reports what it did not see as not there.
            let left = full.count - shown.count
            if left > 0 { line += "\n[Cut here: \(left) more characters are not shown.]" }
            return line
        case .thinking(_, let text):
            let notes = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !notes.isEmpty else { return nil }
            guard notes.count > thinkingNoteLimit else { return "Model's notes: " + notes }
            let half = thinkingNoteLimit / 2
            return "Model's notes: " + notes.prefix(half) + "\n[…]\n" + notes.suffix(half)
        case .notice, .compaction:
            return nil
        }
    }

    /// The covered blocks as transcript chunks, oldest first, each at most `chunkBudgetTokens` long, and whether the oldest
    /// were left out because more than four were needed.
    public static func transcript(blocks: [ChatBlock], coveredIDs: [String], contextLength: Int) -> (chunks: [String], droppedOldest: Bool) {
        let covered = Set(coveredIDs)
        let steps = ToolSteps.numbers(in: blocks)
        let limit = chunkBudgetTokens(contextLength: contextLength) * 4
        var chunks: [String] = []
        var current = ""
        func close() {
            if !current.isEmpty { chunks.append(current) }
            current = ""
        }
        for block in blocks where covered.contains(block.id) {
            guard let piece = render(block, steps: steps) else { continue }
            // A piece longer than a chunk is cut into chunk-sized parts.
            var rest = Substring(piece)
            while !rest.isEmpty {
                let room = limit - current.count - (current.isEmpty ? 0 : 2)
                if room < min(rest.count, 200) {
                    close()
                    continue
                }
                let part = rest.prefix(room)
                current += (current.isEmpty ? "" : "\n\n") + part
                rest = rest.dropFirst(part.count)
            }
        }
        close()
        let dropped = chunks.count > maxChunks
        return (dropped ? Array(chunks.suffix(maxChunks)) : chunks, dropped)
    }

    public static func transcriptChunks(blocks: [ChatBlock], coveredIDs: [String], contextLength: Int) -> [String] {
        transcript(blocks: blocks, coveredIDs: coveredIDs, contextLength: contextLength).chunks
    }

    /// Where the card or the older summary disagrees with the transcript. The card's plan is the model's own and often runs
    /// behind the work; the older summary is model-written too and can claim work that never happened ("all 12 read").
    static let transcriptWins = "Where the card or the summary so far differs from the transcript, the transcript is right."
    /// Results the user asked for must survive word for word: a small model otherwise relabels or drops them.
    static let keepResults = "Keep every result the user asked for (names, values, answers) exactly."

    /// A rolling summary is rewritten each time; a small model otherwise reuses its sentences with the newer results in them.
    static let foldIn = "Keep what the summary so far says and add what the work below shows; "
        + "each result stays with the file or step it came from."

    /// The system instruction and the user message that carries the previous summary (older work), then the transcript, then
    /// the card. The transcript comes before the card so the model reads what happened before what was planned.
    public static func messages(chunk: String, previousSummary: String?, card: String?, hint: String?, capTokens: Int,
                                droppedOldest: Bool = false) -> [WireMessage] {
        var instruction = "You summarise earlier work in a chat so the chat can go on in less space. "
            + "Write what the user asked for, what was tried and found, and what is still open. "
            + transcriptWins + " " + keepResults + " "
            + "Leave out the list of tool calls the task card already records. Use plain sentences, with no headings or lists. "
            + "Write at most \(capTokens * 3 / 4) words."
        if droppedOldest {
            instruction += " The oldest part of the work was left out of what you are given; it is only on the task card "
                + "and can be reached with recall."
        }
        var body = ""
        if let previousSummary, !previousSummary.isEmpty {
            instruction += " " + foldIn
            body += "Summary so far (of the work before the part below):\n\(previousSummary)\n\n"
        }
        if let hint, !hint.isEmpty { instruction += "\nFocus on: \(hint)" }
        body += "Earlier work to summarise:\n\(chunk)"
        if let card, !card.isEmpty { body += "\n\nTask card:\n\(card)" }
        return [WireMessage(role: "system", content: instruction), WireMessage(role: "user", content: body)]
    }

    /// The settings for the summary generation: cool, and no longer than the cap. (Thinking is switched off in the request.)
    public static func sampling(from base: Sampling, contextLength: Int) -> Sampling {
        var sampling = base
        sampling.temperature = 0.3
        sampling.maxTokens = CompactionPlanner.summaryCapTokens(contextLength: contextLength)
        return sampling
    }

    /// The engine request for a summary: thinking off, no tools, and the summary's sampling. Built here so a caller cannot
    /// forget any of it.
    public static func params(requestID: String, messages: [WireMessage], base: Sampling, contextLength: Int) -> GenerateParams {
        GenerateParams(requestID: requestID, messages: messages, sampling: sampling(from: base, contextLength: contextLength),
                       thinking: false, tools: nil, toolGrammar: nil, taskCard: nil)
    }

    /// The model's reply as a summary, or nil when it is unusable: thinking only, under 20 characters or without letters.
    public static func accept(_ raw: String, capTokens: Int) -> String? {
        var splitter = ThinkingSplitter()
        var answer = ""
        for output in splitter.feed(raw) + splitter.flush() {
            switch output {
            case .answer(let text): answer += text
            case .reclassifyAsThinking: answer = ""
            case .thinking: break
            }
        }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 20, trimmed.contains(where: \.isLetter) else { return nil }
        return trimmed.count > capTokens * 4 ? String(trimmed.prefix(capTokens * 4)) : trimmed
    }
}
