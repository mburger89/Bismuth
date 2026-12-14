import Foundation

/// Light Markdown for the terminal, by hand: headings, bullets, emphasis, inline code, links and fenced code.
struct Markdown {
    let width: Int
    let style: Style

    func render(_ source: String) -> [String] {
        var out: [String] = []
        var inFence = false
        var lastBlank = true
        for raw in Wrap.sanitized(source).split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if inFence {
                for piece in Wrap.hardSplit(line, columns: width - 4) { out.append("    " + style.apply(.dim, to: piece)) }
                lastBlank = false
                continue
            }
            if trimmed.isEmpty {
                if !lastBlank { out.append("") }
                lastBlank = true
                continue
            }
            lastBlank = false
            out += block(line: line, trimmed: trimmed)
        }
        while out.last == "" { out.removeLast() }
        return out
    }

    private func block(line: String, trimmed: String) -> [String] {
        if let heading = Self.heading(trimmed) {
            return Wrap.fill(words(inline(heading, base: .bold)), width: width, first: "", rest: "", style: style)
        }
        let indent = String(repeating: " ", count: min(line.prefix { $0 == " " }.count, width / 4, 8))
        if let (marker, body) = Self.listItem(trimmed) {
            let lead = indent + marker + " "
            let hang = String(repeating: " ", count: displayWidth(lead))
            return Wrap.fill(words(inline(body, base: [])), width: width, first: lead, rest: hang, style: style)
        }
        return Wrap.fill(words(inline(trimmed, base: [])), width: width, first: indent, rest: indent, style: style)
    }

    private static func heading(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = line.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        return rest.trimmingCharacters(in: .whitespaces)
    }

    /// A bullet (`- `, `* `, `+ `) becomes `•`; a numbered item (`12. `) keeps its number.
    private static func listItem(_ line: String) -> (String, String)? {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
            return ("•", String(line.dropFirst(2)))
        }
        let digits = line.prefix { $0.isNumber && $0.isASCII }
        if !digits.isEmpty, digits.count <= 4 {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") { return (digits + ".", String(rest.dropFirst(2))) }
        }
        return nil
    }

    private func words(_ segments: [(String, TextAttrs)]) -> [Wrap.Word] {
        var out: [Wrap.Word] = []
        var tail = ""
        var tailAttrs: TextAttrs = []
        func flush() {
            if !tail.isEmpty { out.append(Wrap.Word(text: tail, attrs: tailAttrs)) }
            tail = ""
        }
        for (text, attrs) in segments {
            var current = ""
            func emit() {
                guard !current.isEmpty else { return }
                // A segment glued to the previous one (`**bold**,`) stays in the same word.
                if !tail.isEmpty, tailAttrs != attrs {
                    out.append(Wrap.Word(text: tail, attrs: tailAttrs))
                    tail = ""
                }
                tail += current
                tailAttrs = attrs
                current = ""
            }
            for character in text {
                if character == " " || character == "\n" {
                    emit()
                    flush()
                } else {
                    current.append(character)
                }
            }
            emit()
        }
        flush()
        return out
    }

    /// Splits `text` into runs with their attributes. Unmatched markers stay literal.
    private func inline(_ text: String, base: TextAttrs) -> [(String, TextAttrs)] {
        let chars = Array(text)
        var out: [(String, TextAttrs)] = []
        var literal = ""
        func flushLiteral() {
            if !literal.isEmpty { out.append((literal, base)); literal = "" }
        }
        let ends = Self.nextMarkers(chars)
        func find(_ marker: [Character], from start: Int) -> Int? {
            guard start <= chars.count else { return nil }
            if marker.count == 2 { return ends.double[start] }
            switch marker[0] {
            case "`": return ends.tick[start]
            case "*": return ends.star[start]
            case "]": return ends.bracket[start]
            default: return ends.paren[start]
            }
        }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "`", let end = find(["`"], from: i + 1), end > i + 1 {
                flushLiteral()
                out.append((String(chars[(i + 1)..<end]), base.union(.cyan)))
                i = end + 1
            } else if c == "*", i + 1 < chars.count, chars[i + 1] == "*", let end = find(["*", "*"], from: i + 2), end > i + 2 {
                flushLiteral()
                out += inline(String(chars[(i + 2)..<end]), base: base.union(.bold))
                i = end + 2
            } else if c == "*", i + 1 < chars.count, chars[i + 1] != " ", let end = find(["*"], from: i + 1), end > i + 1,
                      chars[end - 1] != " " {
                flushLiteral()
                out += inline(String(chars[(i + 1)..<end]), base: base.union(.italic))
                i = end + 1
            } else if c == "[", let close = find(["]"], from: i + 1), close + 1 < chars.count, chars[close + 1] == "(",
                      let paren = find([")"], from: close + 2) {
                flushLiteral()
                let label = String(chars[(i + 1)..<close])
                let url = String(chars[(close + 2)..<paren])
                out += inline(label, base: base)
                out.append((" (" + url + ")", base))
                i = paren + 1
            } else {
                literal.append(c)
                i += 1
            }
        }
        flushLiteral()
        return out
    }

    /// For each index, where the next marker of each kind starts (nil when none): one pass, so `inline` is linear.
    private struct Markers {
        var tick: [Int?], star: [Int?], double: [Int?], bracket: [Int?], paren: [Int?]
    }

    private static func nextMarkers(_ chars: [Character]) -> Markers {
        let n = chars.count
        var m = Markers(tick: Array(repeating: nil, count: n + 1), star: Array(repeating: nil, count: n + 1),
                        double: Array(repeating: nil, count: n + 1), bracket: Array(repeating: nil, count: n + 1),
                        paren: Array(repeating: nil, count: n + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            m.tick[i] = chars[i] == "`" ? i : m.tick[i + 1]
            m.star[i] = chars[i] == "*" ? i : m.star[i + 1]
            m.bracket[i] = chars[i] == "]" ? i : m.bracket[i + 1]
            m.paren[i] = chars[i] == ")" ? i : m.paren[i + 1]
            m.double[i] = chars[i] == "*" && i + 1 < n && chars[i + 1] == "*" ? i : m.double[i + 1]
        }
        return m
    }
}
