import Foundation

/// The `recall` tool: looks up exact details in this chat's full stored transcript, which a compaction no longer sends.
public enum Recall {
    public static let spec = ToolSpec(
        name: "recall",
        description: "Look up exact details from earlier in this chat that are no longer shown (file contents, page text, "
            + "command output, what the user said). Give words to search for, or a step number (from a clip notice, a "
            + "\"you already read this file at step N\" note or an earlier recall result) to get that step in full.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object(["type": .string("string"), "description": .string("Words to search for")]),
                "step": .object(["type": .string("integer"), "description": .string("A step number to fetch in full")]),
            ]),
            "required": .array([.string("query")]),
        ]),
        isReadOnly: true, group: .chat)

    static let cutNotice = "[Cut at the tool result budget.]"
    /// Formats the time in a hit's header. Read only after creation, which `DateFormatter` allows from any thread.
    private nonisolated(unsafe) static let clock: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "HH:mm"
        return format
    }()
    private static let snippetRadius = 300
    private static let maxHits = 5

    private struct Candidate {
        var header: () -> String
        var text: String
        var resultStart: Int
        var webURL: String?
        var score: Double
        var firstHit: Int
    }

    public nonisolated static func run(_ arguments: [String: JSONValue], blocks: [ChatBlock],
                                       contextLength: Int) -> (text: String, isError: Bool) {
        let limit = toolResultBudgetTokens(contextLength: contextLength) * 4
        switch arguments["step"] {
        case .number(let value)?:
            return step(Int(exactly: value), blocks: blocks, limit: limit, shown: value)
        case .string(let text)?:
            if let number = Int(text.trimmingCharacters(in: .whitespaces)) {
                return step(number, blocks: blocks, limit: limit, shown: Double(number))
            }
            return step(nil, blocks: blocks, limit: limit, shown: nil)
        default:
            break
        }
        var query = ""
        if case .string(let text)? = arguments["query"] { query = text }
        let terms = terms(of: query)
        guard !terms.isEmpty else { return ("Error: recall needs words to search for, or a step number.", true) }
        let hits = candidates(blocks: blocks, terms: terms)
        guard !hits.isEmpty else { return ("No matches for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))” in this chat.", false) }
        var text = ""
        for hit in hits.prefix(maxHits) {
            text += (text.isEmpty ? "" : "\n\n") + hit.header() + "\n" + snippet(of: hit)
        }
        return (String(text.prefix(limit)), false)
    }

    // MARK: Step

    private nonisolated static func step(_ number: Int?, blocks: [ChatBlock], limit: Int,
                                         shown: Double?) -> (text: String, isError: Bool) {
        guard let number, let found = ToolSteps.block(step: number, in: blocks) else {
            let label = number.map(String.init) ?? shown.map { $0.isFinite && $0 == $0.rounded() ? String(format: "%.0f", $0) : "\($0)" }
            return (label.map { "Error: there is no step \($0) in this chat." } ?? "Error: step must be a whole number.", true)
        }
        let record = found.record
        let arguments = (try? String(data: JSONEncoder().encode(record.call.arguments), encoding: .utf8)) ?? "{}"
        let text = "\(header(step: number, record: record))\nCall: \(record.call.name) \(arguments)\nResult:\n\(ContextMarks.withoutNote(ChatLog.toolContent(record)))"
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(max(0, limit - cutNotice.count - 1))) + "\n" + cutNotice, false)
    }

    private nonisolated static func header(step: Int, record: ToolBlockRecord) -> String {
        var line = "Step \(step) · \(record.call.name)"
        if let target = ToolSteps.target(of: record) { line += " \(target)" }
        if let at = record.finishedAt {
            line += " · " + clock.string(from: at)
        }
        return line
    }

    // MARK: Search

    private nonisolated static func terms(of query: String) -> [String] {
        var seen = Set<String>()
        return query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 2 && seen.insert($0).inserted }
    }

    private nonisolated static func candidates(blocks: [ChatBlock], terms: [String]) -> [Candidate] {
        let steps = ToolSteps.numbers(in: blocks)
        var summaries = 0
        var found: [Candidate] = []
        for (index, block) in blocks.enumerated() {
            let header: () -> String
            var text: String
            var resultStart = 0
            var webURL: String?
            switch block {
            case .user(_, let body, _):
                header = { "User message" }
                text = body
            case .assistantText(_, let body, _):
                header = { "Reply" }
                text = body
            case .tool(let id, let record):
                let number = steps[id] ?? 0
                header = { Self.header(step: number, record: record) }
                let arguments = (try? String(data: JSONEncoder().encode(record.call.arguments), encoding: .utf8)) ?? "{}"
                let call = "\(record.call.name) \(arguments)\n"
                resultStart = call.utf8.count
                text = call + ContextMarks.withoutNote(ChatLog.toolContent(record))
                if record.call.name.hasPrefix("web_") { webURL = record.url ?? "" }
            case .compaction(_, let record):
                summaries += 1
                let number = summaries
                header = { "Summary \(number)" }
                text = record.summary
            case .thinking, .notice:
                continue
            }
            let recency = Double(index) / Double(blocks.count)
            guard let (score, first) = score(text, terms: terms, recency: recency) else { continue }
            found.append(Candidate(header: header, text: text, resultStart: resultStart, webURL: webURL, score: score, firstHit: first))
        }
        return found.sorted { $0.score > $1.score }
    }

    /// 3 per distinct term hit plus min(5, hits) per term, plus the recency fraction; nil when no term hits.
    private nonisolated static func score(_ text: String, terms: [String], recency: Double) -> (Double, Int)? {
        let lower = Array(text.lowercased().utf8)
        var total = 0
        var first = Int.max
        lower.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for term in terms {
                let needle = Array(term.utf8)
                var hits = 0
                var offset = 0
                needle.withUnsafeBufferPointer { pattern in
                    while hits < 5, offset < buffer.count,
                          let pointer = pattern.baseAddress,
                          let at = memmem(base + offset, buffer.count - offset, pointer, pattern.count) {
                        let position = base.distance(to: at.assumingMemoryBound(to: UInt8.self))
                        if hits == 0 { first = min(first, position) }
                        hits += 1
                        offset = position + pattern.count
                    }
                }
                if hits > 0 { total += 3 + hits }
            }
        }
        return total == 0 ? nil : (Double(total) + recency, first)
    }

    private nonisolated static func snippet(of hit: Candidate) -> String {
        let original = Array(hit.text.utf8)
        let lowered = Array(hit.text.lowercased().utf8)
        let bytes = lowered.count == original.count ? original : lowered
        var start = max(0, hit.firstHit - snippetRadius)
        var end = min(bytes.count, hit.firstHit + snippetRadius)
        while start > 0, bytes[start] & 0xC0 == 0x80 { start -= 1 }
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 { end += 1 }
        var text = String(decoding: bytes[start..<end], as: UTF8.self)
        if start > 0 { text = "…" + text }
        if end < bytes.count { text += "…" }
        if let url = hit.webURL, start > hit.resultStart {
            text = webContentWrapper(url: url.isEmpty ? "a web page" : url) + text
        }
        return text
    }
}
