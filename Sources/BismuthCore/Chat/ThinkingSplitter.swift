/// Splits a streamed model reply into `<think>…</think>` content and answer text.
/// Tags may be split across pieces; a trailing partial tag is held back until it resolves.
public struct ThinkingSplitter: Sendable {
    public enum Output: Equatable, Sendable {
        case thinking(String), answer(String)
        /// The reply's first tag was a `</think>` with no `<think>` before it: everything answered so far was thinking.
        case reclassifyAsThinking
    }

    private static let openTag = "<think>"
    private static let closeTag = "</think>"

    private var inThinking: Bool
    private var pending = ""
    private var trimLeading = false
    /// True once any think tag has been seen in this reply; only before that is an orphan `</think>` special.
    private var sawTag: Bool
    /// A reply that starts inside thinking may still open with its own `<think>`: that tag is dropped, not shown or nested.
    private var dropsOpenTag: Bool

    public init(startsInThinking: Bool = false) {
        inThinking = startsInThinking
        sawTag = startsInThinking
        dropsOpenTag = startsInThinking
    }

    public mutating func feed(_ piece: String) -> [Output] {
        var text = pending + piece
        pending = ""
        if dropsOpenTag {
            let body = text.drop(while: { $0.isWhitespace })
            if body.hasPrefix(Self.openTag) {
                text = String(body.dropFirst(Self.openTag.count).drop(while: { $0.isWhitespace }))
                dropsOpenTag = false
            } else if !body.isEmpty, Self.openTag.hasPrefix(body) {
                pending = text   // maybe the start of the tag: wait for the rest
                return []
            } else if !body.isEmpty {
                dropsOpenTag = false
            }
        }
        var out: [Output] = []
        var plain = ""
        while !text.isEmpty {
            guard let lt = text.firstIndex(of: "<") else {
                plain += text
                break
            }
            plain += text[..<lt]
            let rest = text[lt...]
            let current = inThinking ? Self.closeTag : Self.openTag
            let orphanPossible = !inThinking && !sawTag
            if orphanPossible, rest.hasPrefix(Self.closeTag) {
                emit(&plain, into: &out)
                out.append(.reclassifyAsThinking)
                sawTag = true
                trimLeading = true
                text = String(rest.dropFirst(Self.closeTag.count))
            } else if rest.hasPrefix(current) {
                sawTag = true
                emit(&plain, into: &out)
                inThinking.toggle()
                if !inThinking { trimLeading = true }
                text = String(rest.dropFirst(current.count))
            } else if current.hasPrefix(rest) || (orphanPossible && Self.closeTag.hasPrefix(rest)) {
                pending = String(rest)
                break
            } else {
                plain += "<"
                text = String(rest.dropFirst())
            }
        }
        emit(&plain, into: &out)
        return out
    }

    public mutating func flush() -> [Output] {
        var out: [Output] = []
        dropsOpenTag = false
        var plain = pending
        pending = ""
        emit(&plain, into: &out)
        return out
    }

    private mutating func emit(_ plain: inout String, into out: inout [Output]) {
        defer { plain = "" }
        if plain.isEmpty { return }
        if inThinking {
            out.append(.thinking(plain))
            return
        }
        if trimLeading {
            let trimmed = plain.drop(while: { $0.isWhitespace })
            if trimmed.isEmpty { return }
            trimLeading = false
            out.append(.answer(String(trimmed)))
        } else {
            out.append(.answer(plain))
        }
    }
}
