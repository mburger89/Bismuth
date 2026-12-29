import BismuthCore
import Foundation

/// Turns chat blocks and the task card into wrapped lines for a terminal `width` columns wide.
public struct BlockRenderer: Sendable {
    public let width: Int
    public let style: Style
    public let showThinking: Bool

    /// Most result lines of a tool shown under its header.
    static let maxResultLines = 20

    public init(width: Int, style: Style, showThinking: Bool) {
        self.width = max(Wrap.minimumWidth, width)
        self.style = style
        self.showThinking = showThinking
    }

    /// `stepNumber` is the block's number for `/show N`, when the caller numbers blocks.
    public func render(_ block: RemoteBlock, stepNumber: Int?, waiting: Bool = false) -> [String] {
        switch block.block {
        case .user(_, let text, let images):
            var lines = prefixed(Wrap.sanitized(text), first: "> ", rest: "  ")
            if !images.isEmpty {
                lines.append("  " + style.apply(.dim, to: images.count == 1 ? "[1 image]" : "[\(images.count) images]"))
            }
            return lines
        case .assistant(_, let text, _):
            return Markdown(width: width, style: style).render(text)
        case .thinking(_, let text):
            return thinking(text)
        case .notice(_, let kind, let text):
            let attrs: TextAttrs = kind == .error ? .red : []
            return prefixed(Wrap.sanitized(text), first: "· ", rest: "  ").map { style.apply(attrs, to: $0) }
        case .tool(_, let record):
            return tool(record, clipped: block.resultClipped, stepNumber: stepNumber, waiting: waiting)
        case .compaction(_, let record):
            let steps = record.coveredSteps
            let line = "── Compacted \(steps) \(steps == 1 ? "step" : "steps") ──"
            return [style.apply(.dim, to: line)]
        }
    }

    public func renderCard(_ card: TaskCard) -> [String] {
        if card.isEmpty { return [style.apply(.dim, to: "No task card yet.")] }
        var lines: [String] = []
        func labelled(_ label: String, _ line: CardLine) {
            let by = line.by == .user ? " (set by you)" : ""
            let name = line.by == .app && label == "Goal" ? "Goal (from your request)" : label
            lines += wrapped(Wrap.sanitizedLine(line.text) + by, first: name + ": ", rest: "  ")
        }
        if let goal = card.goal { labelled("Goal", goal) }
        if !card.plan.isEmpty {
            lines.append(card.planBy == .user ? "Plan (set by you):" : "Plan:")
            for item in card.plan {
                let mark = switch item.status { case .done: "✓"; case .doing: "▸"; case .todo: "·" }
                lines += wrapped(Wrap.sanitizedLine(item.text), first: "  " + mark + " ", rest: "    ")
            }
        }
        if let now = card.now { labelled("Now", now) }
        if let next = card.next { labelled("Next", next) }
        if !card.decisions.isEmpty {
            lines.append("Decisions:")
            for decision in card.decisions {
                let by = decision.by == .user ? " (set by you)" : ""
                lines += wrapped(Wrap.sanitizedLine(decision.text) + by, first: "  - ", rest: "    ")
            }
        }
        if !card.earlier.isEmpty {
            lines.append("Earlier:")
            for goal in card.earlier {
                lines += wrapped(Wrap.sanitizedLine(goal.text), first: "  " + (goal.done ? "✓" : "·") + " ", rest: "    ")
            }
        }
        return lines
    }

    /// The prompt for a tool waiting on the user. One line with the keys at its end; only when `width` is too
    /// narrow for that does it break across lines, with the same words.
    public func approvalLine(tool: String, arguments: String, origin: ToolOrigin? = nil) -> String {
        let name = Self.oneLine(origin.map { "\($0.server) \u{00B7} \($0.tool)" } ?? tool)
        let args = Self.oneLine(arguments)
        let waiting = style.apply(.yellow, to: "needs approval")
        let tag = origin?.unsandboxed == true ? style.apply(.red, to: "[Unsandboxed]") + " " : ""
        let raw = [tool, arguments, origin?.server ?? "", origin?.tool ?? ""]
        let warning = raw.contains(where: VisibleText.holdsRightToLeft)
            ? wrapped("Contains right-to-left text; the order may look different.", first: "", rest: "  ")
                .map { style.apply(.yellow, to: $0) }.joined(separator: "\n") + "\n"
            : ""
        let line = "▸ \(name)  \(args)   \(tag)\(waiting)  [a]pprove once  [A]lways  [d]eny"
        if displayWidth(line) <= width { return warning + dimmingMarks(line) }
        let plain = ["▸", name] + Self.keepingSpaces(args)
        let words = plain.map { Wrap.Word(text: $0, attrs: []) }
            + (tag.isEmpty ? [] : [Wrap.Word(text: "[Unsandboxed]", attrs: .red)])
            + [Wrap.Word(text: "needs", attrs: .yellow), Wrap.Word(text: "approval", attrs: .yellow)]
            + ["[a]pprove", "once", "[A]lways", "[d]eny"].map { Wrap.Word(text: $0, attrs: []) }
        return warning + dimmingMarks(Wrap.fill(words, width: width, first: "", rest: "  ", style: style).joined(separator: "\n"))
    }

    /// The app's marks, dim: every `⟨` in a spelled command is one, since a typed one is spelled out. Applied after the
    /// lines are filled, so that a mark broken across two is dim in both.
    private func dimmingMarks(_ text: String) -> String {
        guard style.color, text.unicodeScalars.contains("\u{27E8}") else { return text }
        var out = "", part = "", inside = false
        func flush() {
            out += style.apply(.dim, to: part)
            part = ""
        }
        for scalar in text.unicodeScalars {
            if scalar == "\u{27E8}" { inside = true }
            if inside, scalar != "\n", scalar != "\u{1B}" {
                part.unicodeScalars.append(scalar)
                if scalar == "\u{27E9}" { flush(); inside = false }
            } else {
                flush()
                out.unicodeScalars.append(scalar)
            }
        }
        flush()
        return out
    }

    /// The words of a command for `Wrap.fill`, which puts one space between two: each takes with it the spaces beyond
    /// that one, so a run is never joined. `rm "My  File"` names another file with one space.
    private static func keepingSpaces(_ text: String) -> [String] {
        var out: [String] = [], extra = ""
        for piece in text.split(separator: " ", omittingEmptySubsequences: false) {
            if piece.isEmpty {
                extra += " "
            } else {
                out.append(extra + piece)
                extra = ""
            }
        }
        if !extra.isEmpty, !out.isEmpty { out[out.count - 1] += extra }
        return out
    }

    // MARK: - Pieces

    private func thinking(_ text: String) -> [String] {
        let clean = Wrap.sanitized(text)
        if showThinking {
            return prefixed(clean, first: "", rest: "").map { style.apply(.dim, to: $0) }
        }
        let count = clean.split(whereSeparator: { $0.isWhitespace }).count
        return [style.apply(.dim, to: "Thinking… \(count) words")]
    }

    private func tool(_ record: ToolBlockRecord, clipped: Bool, stepNumber: Int?, waiting: Bool) -> [String] {
        var lines = [toolHeader(record, waiting: waiting)]
        guard let result = record.result, !result.isEmpty else { return lines }
        let all = Wrap.sanitized(result).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // At most `maxResultLines` display rows, counting each wrapped piece.
        var rows: [String] = []
        for line in all {
            rows += Wrap.hardSplit(line, columns: width - 2)
            if rows.count > Self.maxResultLines { break }
        }
        for row in rows.prefix(Self.maxResultLines) { lines.append("  " + style.apply(.dim, to: row)) }
        if clipped || rows.count > Self.maxResultLines {
            let hint = stepNumber.map { "… /show \($0) for the rest" } ?? "… more lines not shown"
            lines.append("  " + style.apply(.dim, to: hint))
        }
        return lines
    }

    private func toolHeader(_ record: ToolBlockRecord, waiting: Bool) -> String {
        // An MCP step names its server; the untrusted names and the argument go through the same sanitizer.
        let name = Wrap.sanitizedLine(record.mcpStepName ?? record.call.name)
        let tagText = record.origin?.unsandboxed == true ? "[Unsandboxed]" : ""
        let tagWidth = tagText.isEmpty ? 0 : 1 + displayWidth(tagText)
        let (statusText, attrs) = Self.statusText(record.status, waiting: waiting)
        let statusWidth = displayWidth(statusText)
        // Keep the status when the name leaves room for it; otherwise the name gets the line.
        let nameRoom = (width - 2 - (2 + statusWidth) >= 8 ? width - 4 - statusWidth : width - 2) - tagWidth
        let shownName = Wrap.truncated(name, to: max(1, nameRoom))
        var left = width - 2 - displayWidth(shownName) - tagWidth
        let withStatus = left >= 2 + statusWidth
        if withStatus { left -= 2 + statusWidth }
        let argumentText = record.origin != nil ? (record.mcpArgumentSummary ?? "")
            : record.mcpStepName != nil ? ""
            // A search whose query isn't known yet shows none, rather than `query=`.
            : record.call.arguments == ["query": .string("")] ? "" : Self.argumentText(record.call.arguments)
        let args = left > 3 ? Wrap.truncated(Self.oneLine(argumentText), to: left - 2) : ""
        var line = "▸ " + style.apply(.bold, to: shownName)
        if !tagText.isEmpty { line += " " + style.apply(.red, to: tagText) }
        if !args.isEmpty { line += "  " + args }
        if withStatus { line += "  " + style.apply(attrs, to: statusText) }
        return line
    }

    /// `waiting`: marked running, but an earlier call of its reply has to finish first (`ToolSteps.waitingIDs`).
    static func statusText(_ status: ToolStatus, waiting: Bool = false) -> (String, TextAttrs) {
        switch status {
        case .awaitingApproval: ("needs approval", .yellow)
        case .waitingForBrowser: ("waiting for browser", [])
        case .running: (waiting ? "waiting" : "running", [])
        case .done: ("done", .dim)
        case .denied: ("denied", .red)
        case .failed: ("failed", .red)
        case .blocked: ("blocked", .red)
        case .stopped: ("stopped", .dim)
        case .notRun: ("not run", .dim)
        }
    }

    /// The command for a lone `command` argument, else sorted `name=value` pairs.
    static func argumentText(_ arguments: [String: JSONValue]) -> String {
        func text(_ value: JSONValue) -> String {
            switch value {
            case .string(let s): s
            case .number(let n): n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
            case .bool(let b): String(b)
            case .null: "null"
            case .array, .object: (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
        }
        if arguments.count == 1, let only = arguments["command"] { return text(only) }
        return arguments.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" }.joined(separator: " ")
    }

    private static func oneLine(_ text: String) -> String {
        Wrap.escapedLine(text)
    }

    /// Word-wrapped paragraphs; the first line of each text line starts with `first`, the rest with `rest`.
    private func prefixed(_ text: String, first: String, rest: String) -> [String] {
        var out: [String] = []
        var lead = first
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            out += wrapped(String(line), first: lead, rest: rest)
            lead = rest
        }
        return out
    }

    private func wrapped(_ text: String, first: String, rest: String) -> [String] {
        let words = text.split(whereSeparator: { $0 == " " }).map { Wrap.Word(text: String($0), attrs: []) }
        return Wrap.fill(words, width: width, first: first, rest: rest, style: style)
    }
}
