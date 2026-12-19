import Foundation
import Testing
@testable import BismuthCore

struct RepeatingTextTests {
    private static let s = "I will check the file again to be sure. "

    /// Cuts text into pieces of 3 to 6 scalars (cycling), or of `size` scalars when given.
    private func pieces(_ text: String, size: Int? = nil) -> [String] {
        let scalars = Array(text.unicodeScalars)
        var out: [String] = []
        var i = 0, n = 0
        while i < scalars.count {
            let len = size ?? (3 + n % 4)
            var piece = String.UnicodeScalarView()
            piece.append(contentsOf: scalars[i..<min(i + len, scalars.count)])
            out.append(String(piece))
            i += len
            n += 1
        }
        return out
    }

    /// Feeds through both rules; returns whether either fired, and the stretch hit's offset into the whole text.
    private func run(_ text: String, size: Int? = nil) -> (token: Bool, hit: RepeatingText.Hit?, at: Int?) {
        var rt = RepeatingText()
        var token = false, hit: RepeatingText.Hit?, at: Int?
        var offset = 0
        for piece in pieces(text, size: size) {
            if rt.piece(piece) { token = true }
            if hit == nil, let h = rt.text(piece) { hit = h; at = offset + h.keep }
            offset += piece.unicodeScalars.count
        }
        return (token, hit, at)
    }

    private func neverFires(_ text: String, size: Int? = nil) {
        let r = run(text, size: size)
        #expect(!r.token)
        #expect(r.hit == nil)
    }

    @Test func fiveCopiesAloneNeverHit() {
        neverFires(String(repeating: Self.s, count: 5))
        neverFires(String(repeating: Self.s, count: 49))
    }

    @Test func fiftyCopiesOfAFortyScalarUnitHit() {
        let r = run(String(repeating: Self.s, count: 50))
        #expect(r.hit?.drop == 48 * 40)
        #expect(r.at == 2000)
    }

    @Test func nineteenScalarStretchNeverHits() {
        neverFires(String(repeating: "abcdefghijklmnopqrs", count: 200))
    }

    @Test func twentyScalarUnitNeedsAHundredCopies() {
        let unit = "abcdefghijklmnopqrst"
        neverFires(String(repeating: unit, count: 99))
        let r = run(String(repeating: unit, count: 100))
        #expect(r.hit?.drop == 98 * 20)
    }

    @Test func sixtyScalarSentenceHitsPastTwoThousandScalars() {
        let unit = "The orchard ledger lists every item and notes it again, ok. "
        #expect(unit.unicodeScalars.count == 60)
        neverFires(String(repeating: unit, count: 33))
        let r = run(String(repeating: unit, count: 40))
        #expect(r.at == 2000)
    }

    @Test func tokenTwoHundredInARow() {
        var rt = RepeatingText()
        var early = false
        for _ in 0..<199 { if rt.piece(" the") { early = true } }
        #expect(!early)
        let last = rt.piece(" the")
        #expect(last)
        var broken = RepeatingText()
        var fired = false
        for _ in 0..<150 { if broken.piece(" the") { fired = true } }
        if broken.piece(" a") { fired = true }
        for _ in 0..<150 { if broken.piece(" the") { fired = true } }
        #expect(!fired)
    }

    @Test func aLetterlessPieceBreaksTheRun() {
        var rt = RepeatingText()
        var fired = false
        for i in 0..<600 {
            if rt.piece(" the") { fired = true }
            if i % 100 == 99, rt.piece("  ") { fired = true }
        }
        #expect(!fired)
    }

    @Test func sixtyFourFFPiecesNeverHit() {
        var rt = RepeatingText()
        var fired = false
        for _ in 0..<64 { if rt.piece(" FF") { fired = true } }
        #expect(!fired)
    }

    @Test func piecesWithoutLettersNeverHit() {
        var rt = RepeatingText()
        for piece in ["─", "    ", "0"] {
            var any = false
            for _ in 0..<400 { if rt.piece(piece) || rt.text(piece) != nil { any = true } }
            #expect(!any)
            rt.resetText()
        }
    }

    @Test func booleanBoardNeverHits() {
        neverFires(String(repeating: "    [false, false, false, false, false, false, false, false],\n", count: 8))
    }

    @Test func tbdTableNeverHits() {
        neverFires("| a | b | c |\n|---|---|---|\n" + String(repeating: "| TBD | TBD | TBD |\n", count: 8))
    }

    @Test func htmlGridNeverHits() {
        neverFires("<div>\n" + String(repeating: "  <div class=\"cell\"></div>\n", count: 12) + "</div>\n")
    }

    @Test func escapedCSVInAToolCallNeverHits() {
        var text = "{\"path\":\"data.csv\",\"content\":\""
        for i in 0..<120 { text += "\(i).5,\(i * 3)\\n" }
        text += "\"}"
        neverFires(text)
    }

    @Test func timetableNeverHits() {
        var text = ""
        for h in 9..<17 { text += "| \(h):00 | free | free | free | free | free |\n" }
        neverFires(text, size: 5)
    }

    @Test func markdownTableNeverHits() {
        var text = "| Feature | Support | Notes | Time | State | Extra |\n"
        text += String(repeating: "|----------------------|", count: 6) + "\n"
        for i in 0..<40 { text += "| row \(i) | macOS 15 and later | yes | 12 ms | ok | — |\n" }
        neverFires(text)
    }

    @Test func numberedListNeverHits() {
        var text = ""
        for i in 1...60 { text += "\(i). Run `swift test --filter Suite\(i)` and check the output.\n" }
        neverFires(text)
    }

    @Test func boxTableNeverHits() {
        let rule = String(repeating: "─", count: 80)
        var text = rule + "\n"
        for i in 0..<20 { text += "│ item \(i) │ value of the cell │ status ok │\n" + rule + "\n" }
        neverFires(text, size: 1)
    }

    @Test func codeNeverHits() {
        var text = "func demo() {\n"
        text += String(repeating: " ", count: 32) + "let x = 1\n"
        for _ in 0..<10 { text += "    }\n" }
        text += String(repeating: " ", count: 32) + "\n"
        for i in 0..<8 { text += "    var field\(i): Int = 0\n" }
        neverFires(text)
    }

    @Test func zeroMatrixNeverHits() {
        neverFires(String(repeating: "[0, 0, 0, 0, 0, 0, 0, 0, 0, 0],\n", count: 10))
    }

    @Test func shortPeriodStretchNeverHits() {
        var rt = RepeatingText()
        let hit = rt.text(String(repeating: "ab", count: 200))
        #expect(hit == nil)
    }

    @Test func cjkSentenceHits() {
        let unit = "我会再检查一次这个文件，然后继续下一步的工作。"
        #expect(unit.unicodeScalars.count == 23)
        neverFires(String(repeating: unit, count: 5))
        let drop = run(String(repeating: unit, count: 90)).hit?.drop
        #expect(drop != nil && drop! % 23 == 0)
    }

    @Test func primeCountsTowardTheNextHit() {
        let tenCopies = String(repeating: Self.s, count: 10)
        var primed = RepeatingText()
        primed.prime(String(repeating: Self.s, count: 45))
        var primedHit: RepeatingText.Hit?
        for piece in pieces(tenCopies) where primedHit == nil { primedHit = primed.text(piece) }
        #expect(primedHit != nil)
        var plain = RepeatingText()
        var plainHit: RepeatingText.Hit?
        for piece in pieces(tenCopies) where plainHit == nil { plainHit = plain.text(piece) }
        #expect(plainHit == nil)
    }

    @Test func resetForgets() {
        var rt = RepeatingText()
        var hit: RepeatingText.Hit?
        for piece in pieces(String(repeating: Self.s, count: 30)) { hit = hit ?? rt.text(piece) }
        rt.resetText()
        for piece in pieces(String(repeating: Self.s, count: 30)) { hit = hit ?? rt.text(piece) }
        #expect(hit == nil)
    }


    @Test func emptyPiecesNeverCount() {
        var rt = RepeatingText()
        var fired = false
        for _ in 0..<200 { if rt.piece("") { fired = true } }
        #expect(!fired)
    }

    @Test func emptyPiecesNeitherExtendNorBreakTheRun() {
        var rt = RepeatingText()
        var fires: [Int] = []
        var count = 0
        for _ in 0..<100 { count += 1; if rt.piece(" the") { fires.append(count) } }
        for _ in 0..<50 { _ = rt.piece("") }
        for _ in 0..<100 { count += 1; if rt.piece(" the") { fires.append(count) } }
        #expect(fires == [200])
    }
}
