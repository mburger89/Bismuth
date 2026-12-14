import Foundation

/// Display columns of `text`: wide CJK and emoji count 2, combining marks and control characters 0, and ANSI escape
/// sequences 0.
public func displayWidth(_ text: String) -> Int {
    var total = 0
    for character in Wrap.withoutANSI(text) { total += Wrap.columns(of: character) }
    return total
}

enum Wrap {
    static let minimumWidth = 20

    static func columns(of character: Character) -> Int {
        guard let first = character.unicodeScalars.first else { return 0 }
        let value = first.value
        if value < 0x20 || (0x7F..<0xA0).contains(value) { return 0 }
        let scalars = character.unicodeScalars
        if scalars.allSatisfy({ isZeroWidth($0) }) { return 0 }
        if scalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        if first.properties.isEmojiPresentation || isWide(value) { return 2 }
        return 1
    }

    private static func isZeroWidth(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: true
        default: scalar.value == 0x200B
        }
    }

    private static func isWide(_ v: UInt32) -> Bool {
        switch v {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF,
             0x20000...0x3FFFD: true
        default: false
        }
    }

    /// Removes the app's own styling, `ESC [ digits and semicolons m`, from `text` so the width of styled text can be
    /// measured. Nothing else is ever dropped: a stray escape stays (it measures zero columns) and the text after it
    /// is kept. Content from a model or a tool never reaches here with an escape in it, because `sanitized` shows
    /// every control character visibly first.
    static func withoutANSI(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value == 0x1B }) else { return text }
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "[" {
                var j = i + 2
                while j < scalars.count, scalars[j] == ";" || (0x30...0x39).contains(scalars[j].value) { j += 1 }
                if j < scalars.count, scalars[j] == "m" { i = j + 1; continue }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    /// A control character spelled out so it can be read: `\e`, `\x07`, `\x9b`. In `strict` mode every format character
    /// is spelled out too (`\u{200B}`); otherwise only the bidi overrides, embeddings and isolates, which can reorder
    /// what is shown, are. Nil for a character that prints as itself.
    private static func visibleForm(_ scalar: Unicode.Scalar, strict: Bool) -> String? {
        switch scalar.value {
        case 0x1B: return "\\e"
        case 0x00..<0x20, 0x7F...0x9F: return "\\x" + hex(scalar.value, digits: 2)
        case 0x202A...0x202E, 0x2066...0x2069: return "\\u{" + hex(scalar.value, digits: 4) + "}"
        default:
            return strict && scalar.properties.generalCategory == .format ? "\\u{" + hex(scalar.value, digits: 4) + "}" : nil
        }
    }

    private static func hex(_ value: UInt32, digits: Int) -> String {
        let text = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    /// Text that came from a model or a tool, made safe to print: every C0 and C1 control character (the escape
    /// included), DEL and the bidi overrides and isolates (U+202A-202E, U+2066-2069) are spelled out, such as `\e`,
    /// `\x07` or `\u{202E}`, never dropped and never acted on. Every other character, zero-width joiners and marks
    /// included, prints as itself: ordinary text in many scripts needs them. Tabs become four spaces, and CRLF, NEL and
    /// the Unicode line and paragraph separators become newlines.
    static func sanitized(_ text: String) -> String {
        let out = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\t", with: "    ")
        var kept = ""
        for scalar in out.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x85, 0x2028, 0x2029: kept.unicodeScalars.append("\n")
            default:
                if let shown = visibleForm(scalar, strict: false) { kept += shown } else { kept.unicodeScalars.append(scalar) }
            }
        }
        return kept
    }

    /// Text for a place where the exact characters matter, such as the command a user is asked to approve: everything
    /// is spelled out that is not plain, strictly. Line breaks and tabs (`\n`, `\r`, `\t`), every control and format
    /// character, and the backslash itself (`\\`), so a literal `\n` in a command cannot pass for a newline.
    static func escapedLine(_ text: String) -> String {
        var spelled = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x5C: spelled += "\\\\"
            case 0x0A: spelled += "\\n"
            case 0x0D: spelled += "\\r"
            case 0x09: spelled += "\\t"
            case 0x2028, 0x2029: spelled += "\\u{" + hex(scalar.value, digits: 4) + "}"
            default:
                if let shown = visibleForm(scalar, strict: true) { spelled += shown } else { spelled.unicodeScalars.append(scalar) }
            }
        }
        return spelled
    }

    /// `sanitized` for a field that must stay on one line: every line break and tab becomes a space.
    static func sanitizedLine(_ text: String) -> String {
        var spaced = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D, 0x09, 0x85, 0x2028, 0x2029: spaced.append(" ")
            default: spaced.append(scalar)
            }
        }
        return sanitized(String(spaced)).replacingOccurrences(of: "\n", with: " ")
    }

    /// Cuts `text` into pieces of at most `columns` display columns each (at least one character per piece).
    static func hardSplit(_ text: String, columns limit: Int) -> [String] {
        let limit = max(1, limit)
        var pieces: [String] = []
        var current = ""
        var used = 0
        for character in text {
            let w = columns(of: character)
            if used + w > limit, !current.isEmpty {
                pieces.append(current)
                current = ""
                used = 0
            }
            current.append(character)
            used += w
        }
        if !current.isEmpty || pieces.isEmpty { pieces.append(current) }
        return pieces
    }

    /// `text` cut to `limit` columns, ending in an ellipsis when it was cut.
    static func truncated(_ text: String, to limit: Int) -> String {
        if displayWidth(text) <= limit { return text }
        var out = ""
        var used = 0
        for character in text {
            let w = columns(of: character)
            if used + w > limit - 1 { break }
            out.append(character)
            used += w
        }
        return out + "…"
    }

    struct Word {
        var text: String
        var attrs: TextAttrs
        var width: Int { displayWidth(text) }
    }

    /// Fills `words` into lines no wider than `width`. The first line starts with `first`, later lines with `rest`
    /// (both plain). A word too wide for what is left of its line is cut. A first prefix too wide to leave room for
    /// text goes on a line of its own, and the text wraps under it with `rest`.
    static func fill(_ words: [Word], width: Int, first: String, rest: String, style: Style) -> [String] {
        let restIndent = displayWidth(rest) > width / 2 ? String(repeating: " ", count: width / 2) : rest
        let restWidth = displayWidth(restIndent)
        var lines: [String] = []
        var line = first
        var used = displayWidth(first)
        if used > width - 8 {
            lines.append(truncated(first, to: width))
            line = restIndent
            used = restWidth
        }
        var lineHasWord = false
        func flush() {
            lines.append(line)
            line = restIndent
            used = restWidth
            lineHasWord = false
        }
        for word in words {
            var remaining = word.text
            while !remaining.isEmpty {
                let w = displayWidth(remaining)
                let room = width - used - (lineHasWord ? 1 : 0)
                if w <= room {
                    if lineHasWord { line += " "; used += 1 }
                    line += style.apply(word.attrs, to: remaining)
                    used += w
                    lineHasWord = true
                    break
                }
                if lineHasWord { flush(); continue }
                // Nothing on the line yet: cut the word to what is left of it.
                let piece = hardSplit(remaining, columns: max(1, room))[0]
                line += style.apply(word.attrs, to: piece)
                remaining = String(remaining.dropFirst(piece.count))
                lineHasWord = true
                if !remaining.isEmpty { flush() }
            }
        }
        if lineHasWord || lines.isEmpty { lines.append(line) }
        return lines
    }
}
