@testable import BismuthWire
import Testing

@Suite struct VisibleTextTests {
    @Test func whatWouldChangeTheReadingIsSpelledOut() {
        #expect(VisibleText.spelled("a\u{202E}b\u{2069}c\u{200B}d\u{FEFF}e") == "a\\u{202E}b\\u{2069}c\\u{200B}d\\u{FEFF}e")
        #expect(VisibleText.spelled("a\u{2028}b\u{2029}c\u{85}d\u{7F}") == "a\\u{2028}b\\u{2029}c\\x85d\\x7F")
        #expect(VisibleText.spelled("a\r\nb\tc\u{1B}") == "a\\r\nb\\tc\\e")
        // Blank characters a shell or a reader takes for something else.
        #expect(VisibleText.spelled("a\u{A0}b\u{3164}c\u{3000}") == "a\\u{00A0}b\\u{3164}c\\u{3000}")
    }

    @Test func plainTextStays() {
        for text in ["ls -la\n  x\\.y", "caf\u{E9} \u{65E5}\u{672C}", "e\u{301}", "\u{2764}\u{FE0F}",
                     "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{1F469}\u{1F3FD}\u{200D}\u{1F4BB}", "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}"] {
            #expect(VisibleText.spelled(text, doublingBackslashes: true) == (text.contains("\\") ? "ls -la\n  x\\.y" : text))
        }
    }

    @Test func aJoinerOutsideAnEmojiIsSpelledOut() {
        #expect(VisibleText.spelled("rm\u{200D}-rf") == "rm\\u{200D}-rf")
        #expect(VisibleText.spelled("\u{1F468}\u{200D}x") == "\u{1F468}\\u{200D}x")
        #expect(VisibleText.spelled("1\u{200D}2") == "1\\u{200D}2")
    }

    /// Once something is spelled out, a backslash of the text's own is doubled, so it cannot pass for a spelling.
    @Test func backslashesAreDoubledOnlyWhenSomethingIsSpelled() {
        #expect(VisibleText.spelled("a\\n\rb", doublingBackslashes: true) == "a\\\\n\\rb")
        #expect(VisibleText.spelled("a\\.b c\\ d\ne", doublingBackslashes: true) == "a\\.b c\\ d\ne")
    }

    @Test func aNameStaysOnOneLine() {
        #expect(VisibleText.spelledLine("read\nfile") == "read\\nfile")
        #expect(VisibleText.spelledLine("a\r\n\u{2028}b") == "a\\r\\n\\u{2028}b")
        #expect(VisibleText.spelledLine("plain name") == "plain name")
    }

    /// A combining mark after a line break must not carry it through.
    @Test func aLineBreakBeforeACombiningMarkIsStillSpelled() {
        #expect(VisibleText.spelledLine("a\n\u{301}b") == "a\\n\u{301}b")
        #expect(!VisibleText.spelledLine("a\r\n\u{301}b").unicodeScalars.contains("\n"))
        #expect(VisibleText.spelled("x\\u{\u{301}", doublingBackslashes: true) == "x\\\\u{\u{301}")
    }

    @Test func aTypedEscapeNeverLooksLikeARealCharacter() {
        for (real, typed) in [("a\nb", "a\\nb"), ("a\u{07}b", "a\\x07b"), ("a\rb", "a\\rb"), ("a\tb", "a\\tb"),
                              ("a\u{1B}b", "a\\eb"), ("a\u{200B}b", "a\\u{200B}b")] {
            #expect(VisibleText.spelledLine(real, doublingBackslashes: true)
                    != VisibleText.spelledLine(typed, doublingBackslashes: true), Comment(rawValue: typed))
            if real != "a\nb" {
                #expect(VisibleText.spelled(real, doublingBackslashes: true)
                        != VisibleText.spelled(typed, doublingBackslashes: true), Comment(rawValue: typed))
            }
        }
        #expect(VisibleText.spelled("printf 'a\\n'", doublingBackslashes: true) == "printf 'a\\\\n'")
        #expect(VisibleText.spelled("grep 'x\\.y' \\(z\\)", doublingBackslashes: true) == "grep 'x\\.y' \\(z\\)")
    }

    @Test func oneSelectorAfterACharacterItBelongsToStays() {
        for text in ["\u{2764}\u{FE0F}", "\u{A9}\u{FE0E}", "1\u{FE0F}\u{20E3}", "\u{8FBB}\u{E0100}", "\u{6F22}\u{FE00}",
                     "\u{1820}\u{180B}"] {
            #expect(VisibleText.spelled(text) == text)
        }
        #expect(VisibleText.spelled("\u{E9}\u{FE0F}") == "\u{E9}\\u{FE0F}")
        #expect(VisibleText.spelled("\u{65E5}\u{FE0F}") == "\u{65E5}\\u{FE0F}")
        #expect(VisibleText.spelled("\u{2764}\u{FE0F}\u{FE0F}") == "\u{2764}\u{FE0F}\\u{FE0F}")
        #expect(VisibleText.spelled("\u{8FBB}\u{E0100}\u{E0101}") == "\u{8FBB}\u{E0100}\\u{E0101}")
        #expect(VisibleText.spelled("\u{6F22}\u{180B}") == "\u{6F22}\\u{180B}")
        #expect(VisibleText.spelled("a\u{1F3F4}\u{E0067}\u{E007F}") == "a\u{1F3F4}\\u{E0067}\\u{E007F}")
    }

    @Test func proseKeepsItsTypography() {
        let prose = "Wait\u{A0}: 5\u{202F}km,\u{3000}ok\u{2009}!\nNext\tline \u{645}\u{6CC}\u{200C}\u{62E}"
        #expect(VisibleText.spelledProse(prose) == prose)
        #expect(VisibleText.spelledProse("a\r\nb") == "a\nb")
        #expect(VisibleText.spelledProse("a\u{200C}b\u{202E}\u{200B}\u{FEFF}") == "a\\u{200C}b\\u{202E}\\u{200B}\\u{FEFF}")
        // Names and commands stay strict.
        #expect(VisibleText.spelled("a\u{A0}b") == "a\\u{00A0}b")
        #expect(VisibleText.spelled("\u{645}\u{200C}\u{62E}") == "\u{645}\\u{200C}\u{62E}")
        // The head shaking emoji.
        for head in ["\u{1F642}\u{200D}\u{2194}\u{FE0F}", "\u{1F642}\u{200D}\u{2195}\u{FE0F}"] {
            #expect(VisibleText.spelled(head) == head)
            #expect(VisibleText.spelledProse(head) == head)
        }
    }

    @Test func theObjectReplacementCharacterIsSpelledOut() {
        #expect(VisibleText.spelled("a\u{FFFC}b") == "a\\u{FFFC}b")
        #expect(VisibleText.spelledProse("a\u{FFFC}b") == "a\\u{FFFC}b")
    }

    /// More than four marks on one character draw over what is around them.
    @Test func aPileOfCombiningMarksIsCut() {
        let strikes = String(repeating: "\u{336}", count: 6)
        #expect(VisibleText.spelled("a" + strikes + "b") == "a" + String(repeating: "\u{336}", count: 4) + "\\u{0336}\\u{0336}b")
        #expect(VisibleText.spelledProse("1" + String(repeating: "\u{20DD}", count: 5)) == "1" + String(repeating: "\u{20DD}", count: 4) + "\\u{20DD}")
        // Accents, Vietnamese and pointed Hebrew stay whole, and each character has its own four.
        for text in ["e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}", "Ti\u{65}\u{302}\u{301}ng Vi\u{65}\u{323}\u{302}t",
                     "\u{5E9}\u{5C1}\u{5B8}\u{591}\u{5DC}\u{5D5}\u{5B9}\u{5DD}"] {
            #expect(VisibleText.spelled(text) == text)
        }
    }
}

@Suite struct VisibleTextMarkTests {
    private func gap(_ count: Int, _ blank: String = " ") -> String { String(repeating: blank, count: count) }

    @Test func aLongRunOfBlanksInsideALineIsMarked() {
        #expect(VisibleText.marked("echo hi\(gap(5000)); rm -rf ~") == "echo hi\u{27E8}5000 spaces\u{27E9}; rm -rf ~")
        #expect(VisibleText.marked("a\(gap(8))b") == "a\(gap(8))b")
        #expect(VisibleText.marked("a\(gap(9))b") == "a\u{27E8}9 spaces\u{27E9}b")
        #expect(VisibleText.marked("a\(gap(9, "\t"))b") == "a\u{27E8}9 tabs\u{27E9}b")
        #expect(VisibleText.marked("a\(gap(5)) \t\(gap(5))b") == "a\u{27E8}12 spaces and tabs\u{27E9}b")
        #expect(VisibleText.marked("a\(gap(9, "\u{00A0}"))b") == "a\u{27E8}9 blanks, not all plain spaces\u{27E9}b")
    }

    @Test func aLinesIndentationStaysUpToAScreenful() {
        let code = "if x:\n\(gap(12))y"
        #expect(VisibleText.marked(code) == code)
        #expect(VisibleText.marked("ls\n\(gap(41))rm x") == "ls\n\u{27E8}41 spaces\u{27E9}rm x")
    }

    @Test func aTypedMarkBracketIsSpelledSoTheAppsMarksStandAlone() {
        #expect(VisibleText.marked("echo \u{27E8}9 spaces\u{27E9}") == "echo \\u{27E8}9 spaces\\u{27E9}")
    }

    @Test func aMarkAloneDoublesNoBackslash() {
        #expect(VisibleText.marked("grep a\\.b\(gap(9))f", doublingBackslashes: true) == "grep a\\.b\u{27E8}9 spaces\u{27E9}f")
    }

    @Test func emptyLinesAreMarkedOnOneLineToo() {
        #expect(VisibleText.marked("ls\n\n\n\n\nrm x") == "ls\n\u{27E8}4 empty lines\u{27E9}\nrm x")
        #expect(VisibleText.marked("ls\n\n\n\nrm", oneLine: true) == "ls\\n\u{27E8}3 empty lines\u{27E9}\\nrm")
        #expect(VisibleText.marked("ls\n\n\nrm") == "ls\n\n\nrm")
        #expect(VisibleText.marked("ls\r\n\r\n\r\n\r\nrm") == "ls\\r\n\u{27E8}3 empty lines with carriage returns\u{27E9}\nrm")
    }

    @Test func rightToLeftDigitsAndPunctuationAreFound() {
        for text in ["rm \u{0661} / \u{0662}", "cp \u{061F} \u{061B} x", "\u{07C1}", "\u{05BE}", "\u{066A}"] {
            #expect(VisibleText.holdsRightToLeft(text), "\(text.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        // A combining mark from those blocks alone turns nothing round.
        #expect(!VisibleText.holdsRightToLeft("a\u{05B4}b\u{064B}"))
    }

    /// Indentation wider than the box would look like an empty line and an unindented command.
    @Test func indentationStaysOnlyWhereItCanBeSeen() {
        let deep = "\n" + gap(80) + "rm -rf x"
        #expect(VisibleText.marked(deep) == "\n\u{27E8}80 spaces\u{27E9}rm -rf x")
        #expect(VisibleText.marked("a\n\(gap(40))b") == "a\n\(gap(40))b")
        // In one line of text there is no real line start.
        #expect(VisibleText.marked(gap(9) + "rm", oneLine: true) == "\u{27E8}9 spaces\u{27E9}rm")
        #expect(VisibleText.marked("a\n\(gap(9))b", oneLine: true) == "a\\n\u{27E8}9 spaces\u{27E9}b")
        #expect(VisibleText.marked("a\n\(gap(8))b", oneLine: true) == "a\\n\(gap(8))b")
    }

    @Test func aCombiningMarkAfterAMarkIsSpelled() {
        #expect(VisibleText.marked("hi\(gap(9))\u{0301}; rm") == "hi\u{27E8}9 spaces\u{27E9}\\u{0301}; rm")
    }

    @Test func blankLinesThatHoldBlanksSaySo() {
        #expect(VisibleText.marked("ls\n  \n\n\t\nrm") == "ls\n\u{27E8}3 blank lines, with spaces\u{27E9}\nrm")
        #expect(VisibleText.marked("ls\r\n \r\n\r\n\r\nrm")
            == "ls\\r\n\u{27E8}3 blank lines, with spaces and carriage returns\u{27E9}\nrm")
    }

    @Test func rightToLeftLettersAreFound() {
        for text in ["echo \u{05E9}\u{05DC}\u{05D5}\u{05DD}", "rm \u{0645}\u{0644}\u{0641}", "\u{0710}", "\u{07CA}", "\u{FB2A}",
                     "\u{FE8D}", "\u{10800}", "\u{1E900}"] {
            #expect(VisibleText.holdsRightToLeft(text), "\(text.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        for text in ["echo hi", "caf\u{00E9} \u{65E5}\u{672C} \u{1F600}", "\u{0915}", ""] {
            #expect(!VisibleText.holdsRightToLeft(text))
        }
    }
}
