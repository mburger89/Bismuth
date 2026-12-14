import Foundation

/// Cuts a page into parts that each fit a tool result's token budget (four characters to a token).
public enum PageText {
    private static let marker = " […]"

    /// Part 1 starts with the title, the URL and the headings, and the last part ends with the numbered links. Parts
    /// are cut at paragraph boundaries. A paragraph longer than the budget is cut at a sentence or word boundary and
    /// carries a marker, so no part is ever longer than `budgetTokens * 4` characters.
    public static func parts(_ content: PageContent, budgetTokens: Int) -> [String] {
        let limit = max(32, budgetTokens * 4)

        var header = [content.title, content.url].filter { !$0.isEmpty }.joined(separator: "\n")
        if !content.headings.isEmpty {
            header += "\n\nHeadings:\n" + content.headings.map { "- \($0)" }.joined(separator: "\n")
        }
        var units = [header]
        units += content.text.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        if !content.links.isEmpty {
            units.append("Links:\n" + content.links.map { "[\($0.number)] \($0.text) — \($0.url)" }.joined(separator: "\n"))
        }

        var parts: [String] = []
        var current = ""
        for unit in units where !unit.isEmpty {
            for piece in split(unit, limit: limit) {
                if current.isEmpty {
                    current = piece
                } else if current.count + 2 + piece.count <= limit {
                    current += "\n\n" + piece
                } else {
                    parts.append(current)
                    current = piece
                }
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// `unit` as pieces of at most `limit` characters. Cuts fall after a line, a sentence or a word, in that order of
    /// preference, and every piece but the last ends with the marker.
    private static func split(_ unit: String, limit: Int) -> [String] {
        if unit.count <= limit { return [unit] }
        var pieces: [String] = []
        var rest = Substring(unit)
        let room = limit - marker.count
        while rest.count > limit {
            let window = rest.prefix(room)
            let cut = boundary(in: window)
            pieces.append(String(rest.prefix(cut)).trimmingCharacters(in: .whitespacesAndNewlines) + marker)
            rest = rest.dropFirst(cut)
            while let first = rest.first, first.isWhitespace { rest = rest.dropFirst() }
        }
        if !rest.isEmpty { pieces.append(String(rest)) }
        return pieces
    }

    /// How many characters of `window` to keep: up to the last line break, sentence end or space in its second half,
    /// else the whole window.
    private static func boundary(in window: Substring) -> Int {
        let half = window.count / 2
        let chars = Array(window)
        for wanted in [{ (c: Character) in c == "\n" }, { (c: Character) in c == "." || c == "!" || c == "?" }, { (c: Character) in c == " " }] {
            if let index = chars.indices.last(where: { $0 >= half && wanted(chars[$0]) }) { return index + 1 }
        }
        return chars.count
    }
}
