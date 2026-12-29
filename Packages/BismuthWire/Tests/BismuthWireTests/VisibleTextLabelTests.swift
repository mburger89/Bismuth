import BismuthWire
import Testing

@Suite struct VisibleTextLabelTests {
    private static let marks = String(repeating: "\u{301}", count: 5_000)

    @Test func spellsControlAndDirectionCharacters() {
        #expect(VisibleText.label("a\u{202E}b\u{2066}c") == "a\\u{202E}b\\u{2066}c")
        #expect(VisibleText.label("one\ntwo\r\u{1B}[31m") == "one\\ntwo\\r\\e[31m")
        #expect(VisibleText.label("a\u{2028}b\u{85}\u{7F}") == "a\\u{2028}b\\x85\\x7F")
        // A tab only stands apart: it is a blank here.
        #expect(VisibleText.label("a\tb") == "a b")
    }

    @Test func capsMarksOnOneLetter() {
        #expect(VisibleText.label("a\(Self.marks)b") == "a" + String(repeating: "\u{301}", count: 6) + "b")
        // Invisible characters between them do not start the count again.
        let piled = "a" + String(repeating: "\u{301}\u{200C}\u{FE0F}", count: 100)
        #expect(VisibleText.label(piled).unicodeScalars.filter { $0 == "\u{301}" }.count == 6)
        // Nothing piles onto a spelling.
        #expect(VisibleText.label("\u{202E}\u{301}b") == "\\u{202E}b")
    }

    @Test func leavesOrdinaryTextAlone() {
        for text in ["What is in the folder?", "Ti\u{1EBF}ng Vie\u{323}\u{302}t", "\u{5E9}\u{5C1}\u{5BC}\u{5B8}\u{596}\u{5BD}\u{5DC}\u{5D5}\u{5DD}",
                     "\u{645}\u{631}\u{62D}\u{628}\u{627} \u{200F}(2)\u{200E}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}",
                     "\u{F56}\u{F66}\u{F92}\u{FB2}\u{F74}\u{F56}\u{F66}", "\u{E17}\u{E35}\u{E48}\u{E19}\u{E35}\u{E48}", "\u{939}\u{93F}\u{928}\u{94D}\u{926}\u{940}",
                     "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} \u{2764}\u{FE0F} 1\u{FE0F}\u{20E3} \u{1F1E9}\u{1F1EA} \u{1F44D}\u{1F3FD}",
                     "a\u{A0}b\u{3000}c \\n typed", "",
                     // One Kalachakra syllable: seven subjoined letters and a sign.
                     "\u{F67}\u{F90}\u{FB5}\u{FA8}\u{FB3}\u{FBA}\u{FBC}\u{FBB}\u{F82}"] {
            #expect(VisibleText.label(text) == text, Comment(rawValue: text))
        }
    }

    @Test func subjoinedLettersStillHaveALimit() {
        let pile = "\u{F67}" + String(repeating: "\u{F90}", count: 5_000)
        #expect(VisibleText.label(pile).unicodeScalars.count < 20)
    }

    @Test func noMarkLandsOnASpellingPastAnInvisibleOne() {
        #expect(VisibleText.label("\u{202E}\u{200D}\u{301}b") == "\\u{202E}\u{200D}b")
        #expect(VisibleText.label("\u{202E}\u{FE0F}\u{301}b") == "\\u{202E}\u{FE0F}b")
    }

    @Test func rightToLeftMarksAreSpelledWhereNoLetterRunsThatWay() {
        #expect(VisibleText.label("a\u{200F}b") == "a\\u{200F}b")
        #expect(VisibleText.label("a\u{61C}b 12") == "a\\u{061C}b 12")
        for text in ["\u{5E9}\u{200F} 1", "\u{645}\u{61C} 1", "a\u{200E}b"] {
            #expect(VisibleText.label(text) == text, Comment(rawValue: text))
        }
    }

    @Test func aCutNameKeepsSpellingsWhole() {
        let head = String(repeating: "x", count: 35)
        #expect(VisibleText.name(head + "\u{202E}yyyyyyyy", atMost: 40) == head + "\u{2026}")
    }

    @Test func aNameIsOneCutLine() {
        #expect(VisibleText.name("curl") == "curl")
        #expect(VisibleText.name("a\u{202E}b\nc") == "a\\u{202E}b\\nc")
        #expect(VisibleText.name(String(repeating: "x", count: 500), atMost: 40) == String(repeating: "x", count: 39) + "\u{2026}")
        #expect(VisibleText.name("a" + Self.marks).count <= 60)
        #expect(VisibleText.name("a" + Self.marks).unicodeScalars.count < 500)
    }
}
