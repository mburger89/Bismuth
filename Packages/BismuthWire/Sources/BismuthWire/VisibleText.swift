/// Spelling out what would change or hide the way a text reads, for the places where the exact characters matter.
public enum VisibleText {
    /// A control character spelled out so it can be read: `\e`, `\x07`, `\x9b`. In `strict` mode everything that can
    /// hide or pass for something else is spelled out too (`\u{200B}`): format characters, line and paragraph
    /// separators, blanks other than the space and the invisible fillers. Otherwise only the bidi overrides,
    /// embeddings and isolates, which can reorder what is shown, are. Nil for a character that prints as itself.
    public static func form(_ scalar: Unicode.Scalar, strict: Bool) -> String? {
        switch scalar.value {
        case 0x1B: "\\e"
        case 0x00..<0x20, 0x7F...0x9F: "\\x" + hex(scalar.value, digits: 2)
        case 0x202A...0x202E, 0x2066...0x2069: unicodeForm(scalar)
        default: strict && isHidden(scalar) ? unicodeForm(scalar) : nil
        }
    }

    public static func unicodeForm(_ scalar: Unicode.Scalar) -> String { "\\u{" + hex(scalar.value, digits: 4) + "}" }

    private static func hex(_ value: UInt32, digits: Int) -> String {
        let text = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator: true
        case .spaceSeparator: scalar.value != 0x20
        // The variation selectors are judged by what they follow.
        // The blank braille pattern and the object replacement character draw nothing.
        default: scalar.value == 0x2800 || scalar.value == 0xFFFC || scalar.properties.isDefaultIgnorableCodePoint && !isVariationSelector(scalar)
        }
    }

    private static func isVariationSelector(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x180B...0x180D, 0x180F, 0xFE00...0xFE0F, 0xE0100...0xE01EF: true
        default: false
        }
    }

    /// For a command or a path: `text` with its line breaks kept and every other hidden or control character spelled
    /// out. A joiner between two emoji and one selector after a character it belongs to stay: they are part of what is
    /// drawn. No character keeps more than four combining marks. With `doublingBackslashes`, the text's own backslashes are doubled once anything is spelled out, or
    /// once it holds a backslash that reads like a spelling, so typed text cannot pass for a spelled character.
    static func spelled(_ text: String, doublingBackslashes: Bool = false) -> String {
        render(text, prose: false, oneLine: false, doubling: doublingBackslashes)
    }

    /// `spelled` for text that must stay on one line, such as a name: line breaks are spelled out too.
    public static func spelledLine(_ text: String, doublingBackslashes: Bool = false) -> String {
        render(text, prose: false, oneLine: true, doubling: doublingBackslashes)
    }

    /// For prose, such as a description: the same protection, but ordinary typography stays: tabs, the no-break,
    /// narrow, thin and ideographic blanks, and the zero-width non-joiner between two Arabic-script letters.
    public static func spelledProse(_ text: String) -> String {
        render(text, prose: true, oneLine: false, doubling: false)
    }

    /// `spelled` for a command, a path or an argument about to be approved, with the app's marks between `⟨` and `⟩`:
    /// for a long run of blanks and for more than two empty lines, neither of which may push the rest out of sight.
    /// A `⟨` or `⟩` in the text itself is spelled out, so each one shown is a mark.
    public static func marked(_ text: String, oneLine: Bool = false, doublingBackslashes: Bool = false) -> String {
        render(text, prose: false, oneLine: oneLine, doubling: doublingBackslashes, marks: true)
    }

    /// Titles and previews of ordinary writing stack fewer: pointed and cantillated Hebrew needs five.
    private static let mostLabelMarks = 6
    /// Tibetan writes the lower letters of a syllable as marks; the longest ones have seven.
    private static let mostSubjoined = 8

    /// For a title, a preview or a search match, on one line: control characters and the direction overrides and
    /// isolates are spelled out, a tab is a blank, and no letter keeps more than six combining marks. The right-to-left
    /// marks are spelled out in text with no right-to-left letter. All other text, in any script, stays as it is.
    public static func label(_ text: String) -> String { label(parts: [text])[0] }

    /// `label` for a text cut in parts, such as around a search hit: what holds across a cut holds here too.
    public static func label(parts: [String]) -> [String] {
        guard parts.contains(where: needsLabel) else { return parts }
        let rightToLeft = parts.contains { $0.unicodeScalars.contains(where: isRightToLeftLetter) }
        var marks = 0, subjoined = 0
        var afterSpelling = false
        return parts.map { part in
            var out = String.UnicodeScalarView()
            for scalar in part.unicodeScalars {
                if isPiling(scalar) {
                    let kept: Bool
                    if isSubjoined(scalar) {
                        subjoined += 1
                        kept = subjoined <= mostSubjoined
                    } else {
                        marks += 1
                        kept = marks <= mostLabelMarks
                    }
                    // On a spelling it would be drawn over the app's own characters.
                    if kept && !afterSpelling { out.append(scalar) }
                    continue
                }
                let form = labelForm(scalar) ?? (!rightToLeft && isRightToLeftMark(scalar) ? unicodeForm(scalar) : nil)
                if let form { out.append(contentsOf: form.unicodeScalars) } else { out.append(scalar) }
                // What draws nothing neither starts a new letter nor ends a spelling.
                if form != nil || !scalar.properties.isDefaultIgnorableCodePoint {
                    afterSpelling = form != nil
                    marks = 0
                    subjoined = 0
                }
            }
            return String(out)
        }
    }

    /// RLM and ALM. LRM turns nothing round in the app's left-to-right lines.
    private static func isRightToLeftMark(_ scalar: Unicode.Scalar) -> Bool { scalar.value == 0x200F || scalar.value == 0x061C }

    private static func isRightToLeftLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
            scalar.properties.isAlphabetic && !isCombining(scalar)
        default: false
        }
    }

    private static func isSubjoined(_ scalar: Unicode.Scalar) -> Bool { (0x0F8D...0x0FBC).contains(scalar.value) }

    /// Where to cut `text` without splitting a spelling such as `\u{202E}`: `index`, or where the spelling it falls in starts.
    public static func cut(_ text: [Character], at index: Int) -> Int {
        // The longest spelling has ten characters.
        for start in stride(from: index - 1, through: max(0, index - 9), by: -1) where text[start] == "\\" {
            if start + spellingLength(text[start...]) > index { return start }
        }
        return index
    }

    private static func spellingLength(_ text: ArraySlice<Character>) -> Int {
        let head = text.prefix(10).map { $0.unicodeScalars.first ?? " " }
        guard head.count > 1 else { return 0 }
        return switch head[1] {
        case "e", "n", "r", "t": 2
        case "x": 4
        case "u" where head.count > 2 && head[2] == "{": (head.firstIndex(of: "}") ?? -1) + 1
        default: 0
        }
    }

    /// Another program's or a tool's own name: one spelled line of at most `limit` characters.
    public static func name(_ text: String, atMost limit: Int = 60) -> String {
        // Cut before spelling: one character can hold thousands of scalars.
        let head = text.unicodeScalars.prefix(limit * 4)
        let shown = spelledLine(String(String.UnicodeScalarView(head)))
        if shown.count <= limit && head.endIndex == text.unicodeScalars.endIndex { return shown }
        let characters = Array(shown)
        return String(characters.prefix(cut(characters, at: min(limit - 1, characters.count)))) + "\u{2026}"
    }

    private static func isPiling(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark: !isVariationSelector(scalar)
        default: false
        }
    }

    private static func labelForm(_ scalar: Unicode.Scalar) -> String? {
        switch scalar {
        case "\t": " "
        case "\n": "\\n"
        case "\r": "\\r"
        case "\u{2028}", "\u{2029}": unicodeForm(scalar)
        default: form(scalar, strict: false)
        }
    }

    /// Whether `label` changes anything, without building a string: nearly every text passes.
    private static func needsLabel(_ text: String) -> Bool {
        var marks = 0
        for scalar in text.unicodeScalars {
            if (0x20..<0x7F).contains(scalar.value) {
                marks = 0
            } else if labelForm(scalar) != nil || isRightToLeftMark(scalar) {
                return true
            } else if isPiling(scalar) {
                // Subjoined letters count here too: the exact limits are `label`'s.
                marks += 1
                if marks > mostLabelMarks { return true }
            } else if !scalar.properties.isDefaultIgnorableCodePoint {
                marks = 0
            }
        }
        return false
    }

    /// Whether something right-to-left is in `text` (a letter, a digit, punctuation), so that it may be drawn in another
    /// order than it is written in. A combining mark turns nothing round.
    public static func holdsRightToLeft(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            // Hebrew, Arabic, Syriac, Thaana, NKo and their presentation forms, then the right-to-left planes.
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
                !isCombining(scalar)
            default: false
            }
        }
    }

    private static func isCombining(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    /// A run of blanks longer than this inside a line is a mark, and one at the start of a line longer than
    /// `mostIndentation`, which a command's box shows without wrapping.
    private static let mostBlanks = 8
    private static let mostIndentation = 40

    /// Puts each mark in `shown`: at the first scalar it stands for, with nothing for the rest. In one line of text no
    /// blank is indentation. Returns where the scalar after each mark stands.
    private static func mark(_ scalars: [Unicode.Scalar], oneLine: Bool, into shown: inout [Int: String]) -> Set<Int> {
        var after: Set<Int> = []
        func put(_ words: String, over range: Range<Int>) {
            for i in range { shown[i] = i == range.lowerBound ? "\u{27E8}\(words)\u{27E9}" : "" }
            after.insert(range.upperBound)
        }
        // More than two empty lines.
        var start = 0, first = 0, empty = 0, last = 0, carriage = false, emptyLine = true, returned = false
        var blanks = false, blank = false
        for i in 0...scalars.count {
            if i < scalars.count, scalars[i] != "\n" {
                switch scalars[i] {
                case " ", "\t": blank = true
                case "\r": returned = true
                default: emptyLine = false
                }
                continue
            }
            if emptyLine {
                if empty == 0 { first = start }
                empty += 1
                last = i
                carriage = carriage || returned
                blanks = blanks || blank
            }
            if !emptyLine || i == scalars.count {
                if empty > 2 {
                    let words = blanks ? "blank lines, with spaces\(carriage ? " and carriage returns" : "")"
                        : "empty lines\(carriage ? " with carriage returns" : "")"
                    put("\(empty) \(words)", over: first..<last)
                }
                empty = 0
                carriage = false
                blanks = false
            }
            start = i + 1
            emptyLine = true
            returned = false
            blank = false
        }
        // Long runs of blanks outside those.
        var from = 0
        while from < scalars.count {
            var to = from
            while to < scalars.count, shown[to] == nil,
                  scalars[to] == "\t" || scalars[to].properties.generalCategory == .spaceSeparator { to += 1 }
            let indentation = !oneLine && (from == 0 || scalars[from - 1] == "\n")
            if to - from > (indentation ? mostIndentation : mostBlanks) {
                let run = scalars[from..<to]
                let kind = run.allSatisfy { $0 == " " } ? "spaces" : run.allSatisfy { $0 == "\t" } ? "tabs"
                    : run.allSatisfy { $0 == " " || $0 == "\t" } ? "spaces and tabs" : "blanks, not all plain spaces"
                put("\(to - from) \(kind)", over: from..<to)
            }
            from = max(to, from + 1)
        }
        return after
    }

    /// Accents, Vietnamese and pointed Hebrew need no more on one character.
    private static let mostMarks = 4

    /// Works scalar by scalar throughout: a combining mark must not carry what stands before it through.
    private static func render(_ text: String, prose: Bool, oneLine: Bool, doubling: Bool, marks marking: Bool = false) -> String {
        let scalars = Array(text.unicodeScalars)
        var shown: [Int: String] = [:]
        let afterMarks = marking ? mark(scalars, oneLine: oneLine, into: &shown) : []
        // Something of the text itself is spelled out, as against marked.
        var spelled = false
        // Combining marks on the character so far.
        var marks = 0
        for (i, scalar) in scalars.enumerated() {
            if shown[i] != nil { continue }
            defer { if shown[i] != nil { spelled = true } }
            if marking, scalar == "\u{27E8}" || scalar == "\u{27E9}" { shown[i] = unicodeForm(scalar); continue }
            // It would be drawn on the mark's bracket, or on the blank the mark took.
            if afterMarks.contains(i), isCombining(scalar) { shown[i] = unicodeForm(scalar); continue }
            if isVariationSelector(scalar) {
                if !belongs(scalars, at: i) { shown[i] = unicodeForm(scalar) }
                continue
            }
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark:
                marks += 1
                // A longer pile draws over the text around it.
                if marks > mostMarks { shown[i] = unicodeForm(scalar); continue }
            default: marks = 0
            }
            switch scalar {
            case "\n": if oneLine { shown[i] = "\\n" }
            case "\r": shown[i] = prose && i + 1 < scalars.count && scalars[i + 1] == "\n" ? "" : "\\r"
            case "\t": if !prose { shown[i] = "\\t" }
            case "\u{200D}" where joinsEmoji(scalars, at: i): break
            case "\u{200C}" where prose && joinsArabic(scalars, at: i): break
            default:
                if !(prose && scalar.properties.generalCategory == .spaceSeparator),
                          let form = form(scalar, strict: true) {
                    shown[i] = form
                }
            }
        }
        let double = doubling && (spelled || readsAsSpelled(scalars))
        if shown.isEmpty && !double { return text }
        var out = String.UnicodeScalarView()
        for (i, scalar) in scalars.enumerated() {
            if let form = shown[i] {
                out.append(contentsOf: form.unicodeScalars)
            } else {
                out.append(scalar)
                if double && scalar == "\\" { out.append(scalar) }
            }
        }
        return String(out)
    }

    /// Whether the text holds a backslash followed by what a spelling starts with.
    private static func readsAsSpelled(_ scalars: [Unicode.Scalar]) -> Bool {
        scalars.indices.dropLast().contains { i in
            guard scalars[i] == "\\" else { return false }
            switch scalars[i + 1] {
            case "n", "r", "t", "e", "x": return true
            case "u": return i + 2 < scalars.count && scalars[i + 2] == "{"
            default: return false
            }
        }
    }

    /// The one selector a character takes: an emoji's, an ideograph's or a Mongolian letter's. A second one in a row
    /// follows a selector, which is none of these.
    private static func belongs(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index > 0 else { return false }
        let base = scalars[index - 1]
        switch scalars[index].value {
        case 0xFE0E, 0xFE0F:
            // An ASCII digit, `#` or `*` takes one only in a keycap.
            let keycap = index + 1 < scalars.count && scalars[index + 1].value == 0x20E3
            return base.properties.isEmoji && (base.value >= 0x80 || keycap)
        case 0xFE00...0xFE0D, 0xE0100...0xE01EF: return base.properties.isIdeographic
        default: return (0x1820...0x18AA).contains(base.value)
        }
    }

    private static func joinsEmoji(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        func isEmoji(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x2600 && scalar.properties.isEmoji }
        var before = index - 1
        // A skin tone or the emoji selector stands between the emoji and the joiner.
        while before >= 0, scalars[before].value == 0xFE0F || (0x1F3FB...0x1F3FF).contains(scalars[before].value) { before -= 1 }
        guard before >= 0, index + 1 < scalars.count, isEmoji(scalars[before]) else { return false }
        let next = scalars[index + 1]
        // The head shaking emoji join on an arrow.
        return isEmoji(next) || next.value == 0x2194 || next.value == 0x2195
    }

    private static func joinsArabic(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        func isLetter(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFC:
                scalar.properties.isAlphabetic
            default: false
            }
        }
        var before = index - 1
        // Vowel marks stand between the letter and the joiner.
        while before >= 0, scalars[before].properties.generalCategory == .nonspacingMark { before -= 1 }
        return before >= 0 && index + 1 < scalars.count && isLetter(scalars[before]) && isLetter(scalars[index + 1])
    }
}
