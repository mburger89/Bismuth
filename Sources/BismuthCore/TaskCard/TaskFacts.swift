import Foundation

/// One finished tool call as the task card records it. Built by the app from tool blocks, never by the model.
public struct TaskFact: Sendable, Equatable {
    public var step: Int
    public var tool: String
    public var target: String
    public var outcome: FactOutcome
    /// The result length, for file and page tools only.
    public var chars: Int?

    public init(step: Int, tool: String, target: String, outcome: FactOutcome, chars: Int? = nil) {
        self.step = step
        self.tool = tool
        self.target = target
        self.outcome = outcome
        self.chars = chars
    }

    /// `<tool> <target> — <outcome>`, then `, <n> chars` when the length is known.
    public var line: String {
        var text = "\(tool) \(target) — \(outcome.rawValue)"
        if let chars { text += ", \(TaskFact.grouped(chars)) chars" }
        return text
    }

    static func grouped(_ number: Int) -> String {
        let digits = String(abs(number))
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return number < 0 ? "-" + out : out
    }
}

public enum TaskFacts {
    static let targetCap = 120
    /// The chat tools (`task_update`, `recall`, `find_tools`) are bookkeeping, not work, so they are never facts. Blocks
    /// carry no tool group, so they are identified by name.
    static let bookkeepingTools: Set<String> = ["task_update", "recall", MCPToolsInUse.findTools]

    /// Facts for the finished tool calls in `blocks`. With nil `ranges` every finished call is one (the panel);
    /// otherwise only the calls inside the ranges (the prompt card lists just the compacted steps). Calls still
    /// running or waiting are not facts yet.
    public static func facts(from blocks: [ChatBlock], covering ranges: [BlockRange]?) -> [TaskFact] {
        let numbers = ToolSteps.numbers(in: blocks)
        var covered = [Bool](repeating: ranges == nil, count: blocks.count)
        if let ranges {
            var position: [String: Int] = [:]
            for (index, block) in blocks.enumerated() { position[block.id] = index }
            for range in ranges {
                guard let first = position[range.first], let last = position[range.last], first <= last else { continue }
                for index in first...last { covered[index] = true }
            }
        }
        var result: [TaskFact] = []
        for (index, block) in blocks.enumerated() where covered[index] {
            guard case .tool(let id, let record) = block, let step = numbers[id], isFinished(record.status),
                  !bookkeepingTools.contains(record.call.name) else { continue }
            // A skipped call did no work, so it is no fact.
            if let text = record.result, LoopGuard.isSkipNote(ContextMarks.withoutNote(text)) { continue }
            let outcome = ToolSteps.outcome(of: record)
            let full = ToolSteps.target(of: record) ?? firstString(record)
            if isMalformed(record, target: full, outcome: outcome) { continue }
            result.append(TaskFact(step: step, tool: record.call.name, target: shorten(full, to: targetCap),
                                   outcome: outcome,
                                   chars: outcome == .ok && hasLength(record.call.name) && !record.hasModelImage ? contentLength(record.result) : nil))
        }
        return result
    }

    /// A call Bismuth could not read (the stand-in block it adds for one), a call to a tool that doesn't exist, or a failed
    /// call with nothing to act on. None of these did any work, so none is a fact.
    static func isMalformed(_ record: ToolBlockRecord, target: String, outcome: FactOutcome) -> Bool {
        if record.call.name == ChatLog.unreadableCallName && record.call.arguments.isEmpty { return true }
        guard outcome == .error else { return false }
        if record.result.map(ContextMarks.withoutNote)?.hasPrefix(ChatLog.noSuchToolPrefix) == true { return true }
        return target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The length of a result without the context-mark, repeat-read or loop note Bismuth may have put in front of it.
    static func contentLength(_ result: String?) -> Int? {
        guard let result else { return nil }
        let rest = ContextMarks.withoutNote(result)
        return rest.count - RepeatRead.noteLength(in: rest) - LoopGuard.noteLength(in: rest)
    }

    /// `text` cut to `cap` characters in the middle, so its end survives: for a path, the file name and its parent folder;
    /// otherwise the start and the end. Text within the cap is unchanged.
    static func shorten(_ text: String, to cap: Int) -> String {
        guard text.count > cap else { return text }
        let ellipsis = "…"
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count >= 3 {
            let end = "/" + parts.suffix(2).joined(separator: "/")
            if end.count + 2 <= cap { return String(text.prefix(cap - end.count - 1)) + ellipsis + end }
            return ellipsis + String(text.suffix(cap - 1))
        }
        let head = (cap - 1) / 2
        return String(text.prefix(head)) + ellipsis + String(text.suffix(cap - 1 - head))
    }

    /// The last part of a path or URL (`file-01.txt`, `notes`); other text (a command, a query) cut to 40 characters.
    static func shortName(_ target: String) -> String {
        var text = target
        if let query = text.firstIndex(where: { $0 == "?" || $0 == "#" }), text.contains("://") { text = String(text[..<query]) }
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        let isPath = text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix(".") || text.contains("://")
        if isPath, let slash = text.lastIndex(of: "/"), text.index(after: slash) < text.endIndex {
            let name = String(text[text.index(after: slash)...])
            return shorten(name, to: 60)
        }
        return shorten(text, to: 40)
    }

    /// How a fact's tool reads in a short line.
    static func verb(_ tool: String) -> String {
        switch tool {
        case "read_file": "read"
        case "list_directory": "listed"
        case "web_search": "searched"
        case "run_shell": "ran"
        default: tool.hasPrefix("web_") ? "opened" : tool
        }
    }

    /// The thing a tool acts on, singular and plural, for a count.
    static func noun(_ tool: String) -> (one: String, many: String) {
        switch tool {
        case "read_file": ("file", "files")
        case "list_directory": ("folder", "folders")
        case "web_search": ("search", "searches")
        case "run_shell": ("command", "commands")
        default: tool.hasPrefix("web_") ? ("page", "pages") : ("call", "calls")
        }
    }

    private static func isFinished(_ status: ToolStatus) -> Bool {
        switch status {
        case .done, .failed, .blocked, .denied, .stopped, .notRun: true
        case .awaitingApproval, .waitingForBrowser, .running: false
        }
    }

    /// The first string argument, in name order so the same call always gives the same text.
    private static func firstString(_ record: ToolBlockRecord) -> String {
        for key in record.call.arguments.keys.sorted() {
            if case .string(let value)? = record.call.arguments[key] { return value }
        }
        return ""
    }

    /// File and page tools, whose result size says something about what was read.
    static func hasLength(_ tool: String) -> Bool {
        tool == "read_file" || tool == "list_directory" || (tool.hasPrefix("web_") && tool != "web_search")
    }
}
