import Foundation

/// What a search looks for, in any case of letters: a text has it when the lowercased text contains the lowercased query,
/// in whole characters. A plain-ASCII query is compared byte by byte, which is fast enough to run over every chat at each
/// keystroke. Any other is looked for in a lowercased copy, and the hit is mapped back to the text.
struct TextNeedle {
    private let lowered: String
    /// Lowercased bytes; nil for a query that is not all ASCII.
    private let ascii: [UInt8]?

    init(_ query: String) {
        lowered = query.lowercased()
        ascii = query.utf8.allSatisfy { $0 < 128 } ? lowered.utf8.map { $0 } : nil
    }

    private static func folded(_ byte: UInt8) -> UInt8 { byte &- 65 < 26 ? byte | 32 : byte }

    private static let kelvin = Array("\u{212A}".utf8)

    /// The first hit, in whole characters of `text`.
    func firstRange(in text: String) -> Range<String.Index>? {
        guard let ascii else { return lowercasedRange(in: text) }
        if let found = byteRange(of: ascii, in: text) { return found }
        // The Kelvin sign is the one character outside ASCII that lowercases to a letter the bytes can't find.
        guard ascii.contains(UInt8(ascii: "k")), Self.holds(Self.kelvin, text) else { return nil }
        return lowercasedRange(in: text)
    }

    private static func holds(_ bytes: [UInt8], _ text: String) -> Bool {
        var text = text
        return text.withUTF8 { all in
            all.count >= bytes.count && (0...(all.count - bytes.count)).contains { all[$0..<$0 + bytes.count].elementsEqual(bytes) }
        }
    }

    private func byteRange(of needle: [UInt8], in text: String) -> Range<String.Index>? {
        var text = text
        text.makeContiguousUTF8()
        var from = 0
        while let offset = text.withUTF8({ Self.offset(of: needle, in: $0, from: from) }) {
            let lower = text.utf8.index(text.startIndex, offsetBy: offset)
            let upper = text.utf8.index(lower, offsetBy: needle.count)
            // A hit that cuts a character in two is none: the search goes on.
            if String.Index(lower, within: text) != nil, String.Index(upper, within: text) != nil { return lower..<upper }
            from = offset + 1
        }
        return nil
    }

    private static func offset(of needle: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        guard !needle.isEmpty, from <= bytes.count - needle.count else { return nil }
        let first = needle[0]
        for start in from...(bytes.count - needle.count) where folded(bytes[start]) == first {
            var i = 1
            while i < needle.count, folded(bytes[start + i]) == needle[i] { i += 1 }
            if i == needle.count { return start }
        }
        return nil
    }

    /// Finds the hit in the lowercased text, then counts off the same length in `text`, whose letters may be longer or
    /// shorter than their lowercase forms. Only a text that has a hit pays for the count.
    private func lowercasedRange(in text: String) -> Range<String.Index>? {
        let copy = text.lowercased()
        guard copy.contains(lowered), let found = copy.range(of: lowered) else { return nil }
        let start = copy.utf8.distance(from: copy.startIndex, to: found.lowerBound)
        let end = copy.utf8.distance(from: copy.startIndex, to: found.upperBound)
        var lower = text.startIndex, upper = text.startIndex
        var length = 0
        while upper < text.endIndex, length < end {
            if length <= start { lower = upper }
            length += text[upper].lowercased().utf8.count
            text.formIndex(after: &upper)
        }
        return lower..<upper
    }
}

public extension SearchMatch {
    /// What a search shows of `text`, matched as saved chats are; nil when it has no hit.
    static func find(_ query: String, in text: String) -> SearchMatch? {
        TextNeedle(query).firstRange(in: text).map { ChatListText.match($0, in: text) }
    }
}

/// The second line of a chat's row.
enum ChatListText {
    static let previewLimit = 120
    /// How many characters a match shows before and after what was found.
    private static let lead = 24, tail = 60

    // MARK: - Search match

    static func match(_ found: Range<String.Index>, in text: String) -> SearchMatch {
        let start = text.index(found.lowerBound, offsetBy: -lead, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(found.upperBound, offsetBy: tail, limitedBy: text.endIndex) ?? text.endIndex
        var before = text[start..<found.lowerBound]
        var after = text[found.upperBound..<end]
        // A cut inside a word leaves the rest of that word out.
        if start > text.startIndex, !text[text.index(before: start)].isWhitespace,
           let space = before.firstIndex(where: \.isWhitespace) {
            before = before[space...]
        }
        if end < text.endIndex, !text[end].isWhitespace, let space = after.lastIndex(where: \.isWhitespace) {
            after = after[..<space]
        }
        func unmarked(_ part: Substring) -> Substring {
            Substring(part.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: ""))
        }
        var head = oneLine(unmarked(before)).drop { $0 == " " }
        if start > text.startIndex { head = "…" + head }
        let hit = oneLine(text[found])
        var rest = oneLine(unmarked(after))
        while rest.last == " " { rest.removeLast() }
        if end < text.endIndex { rest += "…" }
        let through = String(head) + hit
        return SearchMatch(text: through + rest, range: head.count..<through.count)
    }

    /// Every run of spaces and line breaks as one space.
    private static func oneLine(_ text: Substring) -> String {
        var line = ""
        var space = false
        for character in text {
            if character.isWhitespace {
                if !space { line.append(" ") }
                space = true
            } else {
                line.append(character)
                space = false
            }
        }
        return line
    }

    // MARK: - Preview

    /// The last line of prose of the newest reply or message. One with no prose is named by what it holds.
    static func preview(of blocks: [StoredBlock]) -> String {
        for block in blocks.reversed() {
            switch block {
            case .user(_, let text, let images):
                if let line = lastLine(of: text) { return line }
                if let first = images.first { return first.clip == nil ? "Picture" : "Video" }
            case .assistant(_, let text, _):
                if let line = lastLine(of: text) { return line }
            default: break
            }
        }
        return ""
    }

    private static func lastLine(of text: String) -> String? {
        var prose: Substring?
        var other: String?
        var fence: Substring?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.drop(while: \.isWhitespace)
            if let open = fence {
                if line.hasPrefix(open) { fence = nil }
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = line.prefix { $0 == line.first }
                other = "Code"
            } else if line.hasPrefix("|") {
                other = "Table"
            } else if line.hasPrefix("!["), line.hasSuffix(")") {
                other = "Picture"
            } else if line.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) || $0.properties.isEmojiPresentation }) {
                prose = line   // a line of marks alone (a rule, say) says nothing
            }
        }
        guard let prose else { return other }
        // Far more than is shown, so marks can go and a line of any length stays cheap.
        var line = oneLine(Substring(unmarked(prose.prefix(previewLimit * 5))))
            .trimmingCharacters(in: .whitespaces)
        if line.count > previewLimit { line = line.prefix(previewLimit - 1) + "…" }
        return line.isEmpty ? other : line
    }

    /// A line without its Markdown marks: the block prefix, code ticks, links' targets and paired emphasis.
    private static func unmarked(_ line: Substring) -> String {
        var rest = line
        while let prefix = rest.prefixMatch(of: /(#{1,6}|>|[-*+]|\d{1,9}[.)]|\[[ xX]\])(\s+|$)|>/) {
            rest = rest[prefix.range.upperBound...]
        }
        // Between backticks everything is text.
        let parts = rest.split(separator: "`", omittingEmptySubsequences: false)
        return parts.enumerated().map { i, part in
            i % 2 == 1 ? String(part) : unemphasised(String(part)
                .replacing(/!\[[^\]]*\]\([^)]*\)/, with: "")
                .replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.output.1 })
        }.joined()
    }

    /// Takes out runs of `*`, `_` and `~` that open and close a pair; a lone one is text (`2 * 3`, `*.swift`, `a_b`).
    /// Only `_` stays text inside a word.
    private static func unemphasised(_ text: String) -> String {
        let characters = Array(text)
        var open: [(mark: Character, range: Range<Int>)] = []
        var dropped: Set<Int> = []
        var i = 0
        func isWord(_ at: Int) -> Bool { characters.indices.contains(at) && (characters[at].isLetter || characters[at].isNumber) }
        func isGap(_ at: Int) -> Bool { !characters.indices.contains(at) || characters[at].isWhitespace }
        while i < characters.count {
            let mark = characters[i]
            guard mark == "*" || mark == "_" || mark == "~" else { i += 1; continue }
            var end = i + 1
            while end < characters.count, characters[end] == mark { end += 1 }
            let run = i..<end
            let insideWords = mark != "_"
            if insideWords || !isWord(end), !isGap(i - 1), let at = open.lastIndex(where: { $0.mark == mark && $0.range.count == run.count }) {
                dropped.formUnion(open[at].range)
                dropped.formUnion(run)
                open.removeSubrange(at...)
            } else if insideWords || !isWord(i - 1), !isGap(end) {
                open.append((mark, run))
            }
            i = end
        }
        return String(characters.indices.compactMap { dropped.contains($0) ? nil : characters[$0] })
    }
}
