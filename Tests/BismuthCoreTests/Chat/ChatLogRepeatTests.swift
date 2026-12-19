import Foundation
import Testing
@testable import BismuthCore

struct ChatLogRepeatTests {
    private static let s = "I will check the file again to be sure. "

    private func feed(_ log: inout ChatLog, _ text: String) {
        let scalars = Array(text.unicodeScalars)
        var i = 0, n = 0
        while i < scalars.count {
            let len = 3 + n % 4
            var piece = String.UnicodeScalarView()
            piece.append(contentsOf: scalars[i..<min(i + len, scalars.count)])
            log.applyPiece(String(piece))
            i += len
            n += 1
        }
    }

    private func texts(_ log: ChatLog) -> [String] {
        log.blocks.compactMap {
            switch $0 {
            case .assistantText(_, let t, _), .thinking(_, let t): t
            default: nil
            }
        }
    }

    @Test func answerRepeatIsCutAfterTwoCopies() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        feed(&log, "Intro.\n" + String(repeating: Self.s, count: 60))
        #expect(log.repeatCut)
        #expect(texts(log) == ["Intro.\n" + Self.s + Self.s])
        log.applyPiece("more")
        #expect(texts(log) == ["Intro.\n" + Self.s + Self.s])
    }

    @Test func thinkingRepeatTrimsTheThinkingBlock() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("<think>")
        feed(&log, String(repeating: Self.s, count: 55))
        #expect(log.repeatCut)
        guard case .thinking(_, let t) = log.blocks.last else { Issue.record("expected thinking"); return }
        #expect(t == Self.s + Self.s)
    }

    @Test func tokenRepeatKeepsTwo() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("Okay.")
        for _ in 0..<200 { log.applyPiece(" the") }
        #expect(log.repeatCut)
        #expect(texts(log) == ["Okay. the the"])
    }

    @Test func newBlockRestartsTheCount() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("<think>")
        feed(&log, String(repeating: Self.s, count: 3))
        log.applyPiece("</think>")
        feed(&log, String(repeating: Self.s, count: 3))
        #expect(!log.repeatCut)
    }

    @Test func heldTextIsDroppedAfterACut() {
        var log = ChatLog()
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .qwenXML, specs: []))
        feed(&log, String(repeating: Self.s, count: 55))
        #expect(log.repeatCut)
        log.applyPiece("<tool_call>")
        let before = log.blocks
        log.finishReply(nil)
        #expect(log.blocks == before)
        #expect(log.takeToolCalls().isEmpty)
    }

    @Test func trimIsJournaled() {
        var log = ChatLog()
        log.journaling = true
        log.beginReply(modelName: "m")
        feed(&log, "Intro.\n" + String(repeating: Self.s, count: 55))
        let changes = log.drainChanges()
        let updated = changes.compactMap { change -> ChatBlock? in if case .updated(let b) = change { b } else { nil } }
        #expect(updated.count == 1)
        #expect(updated.first.flatMap { texts(ChatLog(blocks: [$0])).first } == "Intro.\n" + Self.s + Self.s)
        var mirror = LogMirror()
        for c in changes { mirror.apply(c) }
        #expect(mirror.blocks == log.blocks)
    }

    @Test func repeatTailIsTheKeptEnd() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        feed(&log, String(repeating: "x", count: 1500) + String(repeating: Self.s, count: 55))
        #expect(log.repeatCut)
        let full = texts(log)[0]
        #expect(log.repeatTail.unicodeScalars.count == 1024)
        #expect(full.hasSuffix(log.repeatTail))
    }

    @Test func primedReplyCutsSooner() {
        var log = ChatLog()
        log.journaling = true
        let prime = String(repeating: Self.s, count: 48)
        log.beginReply(modelName: "m", repeatPrime: prime)
        feed(&log, String(repeating: Self.s, count: 3))
        #expect(log.repeatCut)
        #expect(log.blocks.isEmpty)
        // The block was trimmed to nothing: the prime stays the tail, so the next Continue is primed the same way.
        #expect(log.repeatTail == String(prime.unicodeScalars.suffix(1024)))
        var mirror = LogMirror()
        for c in log.drainChanges() { mirror.apply(c) }
        #expect(mirror.blocks.isEmpty)
    }

    @Test func introEndingLikeTheUnitCutsMidCopy() {
        // The intro's ". " matches the unit's tail, so the repeat starts 2 scalars early and the kept text ends mid-copy.
        var log = ChatLog()
        log.beginReply(modelName: "m")
        feed(&log, "Intro. " + String(repeating: Self.s, count: 60))
        #expect(log.repeatCut)
        #expect(texts(log) == ["Intro. " + Self.s + String(Self.s.dropLast(2))])
    }

    @Test func oneFewerThanTheLimitIsKept() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        for _ in 0..<199 { log.applyPiece(" the") }
        #expect(!log.repeatCut)
    }

    @Test func emptyPiecesNeverHangTheCutPath() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("Okay.")
        for _ in 0..<500 { log.applyPiece("") }
        #expect(!log.repeatCut)
        for _ in 0..<200 { log.applyPiece(" the") }
        #expect(log.repeatCut)
        #expect(texts(log) == ["Okay. the the"])
    }
}
