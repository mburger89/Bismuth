import Foundation

public enum ServeDelta: Equatable, Sendable {
    case thinking(String)
    case text(String)
    case toolCall(ToolCall)
}

/// Turns the model's streamed text into thinking, text and tool-call deltas for the API encoders.
public struct ServeOutputParser: Sendable {
    private enum Bare { case undecided, holding, off }
    private static let bareLimit = 16_384

    private var splitter: ThinkingSplitter
    private var calls: ToolCallParser
    private var bare: Bare
    /// Text that might still turn out to be one bare JSON call; nothing of it has been sent.
    private var held = ""
    private var textSent = false

    /// `startsInThinking` is true when the template opened `<think>` in the generation prompt and thinking is on.
    public init(format: ToolFormat, tools: [ToolSpec], startsInThinking: Bool) {
        splitter = ThinkingSplitter(startsInThinking: startsInThinking)
        calls = ToolCallParser(format: format, specs: tools)
        bare = (format == .qwenXML || tools.isEmpty) ? .off : .undecided
    }

    public mutating func feed(_ piece: String) -> [ServeDelta] {
        var out: [ServeDelta] = []
        consume(splitter.feed(piece), into: &out)
        return out
    }

    public mutating func finish() -> [ServeDelta] {
        var out: [ServeDelta] = []
        consume(splitter.flush(), into: &out)
        handle(calls.flush(), into: &out)
        releaseHeld(into: &out)
        return out
    }

    private mutating func consume(_ pieces: [ThinkingSplitter.Output], into out: inout [ServeDelta]) {
        for p in pieces {
            switch p {
            case .thinking(let t):
                if !Self.isBlank(held) { releaseHeld(into: &out) }
                out.append(.thinking(t))
            case .answer(let a): handle(calls.feed(a), into: &out)
            // An orphan `</think>`: the tag is dropped and what was sent stays text.
            case .reclassifyAsThinking: break
            }
        }
    }

    private mutating func handle(_ pieces: [ParsedPiece], into out: inout [ServeDelta]) {
        for p in pieces {
            switch p {
            case .text(let t): text(t, into: &out)
            case .call(let c):
                if Self.isBlank(held) { held = ""; bare = .off } else { releaseHeld(into: &out) }
                out.append(.toolCall(Self.fresh(c)))
            case .malformed(let raw, _):
                releaseHeld(into: &out)
                textSent = true
                out.append(.text(raw))
            case .bareCall(let c):
                let wasHolding = bare == .holding
                bare = .off
                if wasHolding && !textSent {
                    held = ""
                    out.append(.toolCall(Self.fresh(c)))
                } else {
                    releaseHeld(into: &out)
                    textSent = true
                    let json = ServeJSON.arguments(["name": .string(c.name), "arguments": .object(c.arguments)])
                    out.append(.text(json))
                }
            }
        }
    }

    private mutating func text(_ t: String, into out: inout [ServeDelta]) {
        switch bare {
        case .off:
            textSent = true
            out.append(.text(t))
        case .undecided:
            guard let first = t.utf8.first(where: { $0 != 32 && $0 != 10 && $0 != 13 && $0 != 9 }) else {
                held += t
                return
            }
            if first == UInt8(ascii: "{") || first == UInt8(ascii: "`") {
                bare = .holding
                held += t
                if !Self.couldBeBareCall(held) {
                    bare = .off
                    releaseHeld(into: &out)
                }
            } else {
                bare = .off
                held += t
                releaseHeld(into: &out)
            }
        case .holding:
            held += t
            if held.utf8.count > Self.bareLimit || !Self.couldBeBareCall(held) {
                bare = .off
                releaseHeld(into: &out)
            }
        }
    }

    private mutating func releaseHeld(into out: inout [ServeDelta]) {
        if bare != .off { bare = .off }
        guard !held.isEmpty else { return }
        textSent = true
        out.append(.text(held))
        held = ""
    }

    private static func isBlank(_ s: String) -> Bool {
        s.utf8.allSatisfy { $0 == 32 || $0 == 10 || $0 == 13 || $0 == 9 }
    }

    /// False once the held text can no longer end up as one JSON call: the first key is not `name`, the fence is not
    /// a bare or json fence around an object, or text follows the closing brace.
    static func couldBeBareCall(_ held: String) -> Bool {
        let s = held.drop(while: { $0.isWhitespace })
        if s.hasPrefix("{") { return jsonViable(s, allowFence: false) }
        guard s.first == "`" else { return false }
        let ticks = s.prefix(while: { $0 == "`" })
        if ticks.count < 3 { return ticks.count == s.count }
        guard ticks.count == 3 else { return false }
        var rest = s.dropFirst(3)
        let lower = rest.lowercased()
        if !lower.isEmpty, "json".hasPrefix(lower) { return true }
        if lower.hasPrefix("json") { rest = rest.dropFirst(4) }
        rest = rest.drop(while: { $0.isWhitespace })
        if rest.isEmpty { return true }
        guard rest.hasPrefix("{") else { return false }
        return jsonViable(rest, allowFence: true)
    }

    private static func jsonViable(_ s: Substring, allowFence: Bool) -> Bool {
        // First key must be "name" (or still be typed out as a prefix of it).
        var it = s.dropFirst().drop(while: { $0.isWhitespace })
        if let q = it.first {
            guard q == "\"" else { return false }
            it = it.dropFirst()
            if let end = it.firstIndex(of: "\"") {
                if it[..<end] != "name" { return false }
            } else if !"name".hasPrefix(it) {
                return false
            }
        }
        var depth = 0, inString = false, escaped = false
        var idx = s.startIndex
        while idx < s.endIndex {
            let c = s[idx]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 {
                    let tail = s[s.index(after: idx)...].drop(while: { $0.isWhitespace || (allowFence && $0 == "`") })
                    return tail.isEmpty
                }
            }
            idx = s.index(after: idx)
        }
        return true
    }

    private static func fresh(_ c: ToolCall) -> ToolCall {
        ToolCall(id: ServeIDs.make("call_"), name: c.name, arguments: c.arguments)
    }
}
