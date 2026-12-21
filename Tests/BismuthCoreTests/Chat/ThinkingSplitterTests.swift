import Testing
@testable import BismuthCore

@Suite struct ThinkingSplitterTests {
    private func run(_ pieces: [String], startsInThinking: Bool = false) -> [ThinkingSplitter.Output] {
        var s = ThinkingSplitter(startsInThinking: startsInThinking)
        var out: [ThinkingSplitter.Output] = []
        for p in pieces { out += s.feed(p) }
        out += s.flush()
        return out
    }

    @Test func plainTextIsAnswer() {
        #expect(run(["hello"]) == [.answer("hello")])
    }

    @Test func tagsInOnePiece() {
        #expect(run(["<think>a</think>b"]) == [.thinking("a"), .answer("b")])
    }

    @Test func tagSplitAcrossPieces() {
        let out = run(["<thi", "nk>x</th", "ink>y"])
        #expect(out == [.thinking("x"), .answer("y")])
    }

    @Test func leadingWhitespaceAfterCloseTagTrimmed() {
        #expect(run(["<think>a</think>\n\n", "  b"]) == [.thinking("a"), .answer("b")])
    }

    @Test func unclosedThinkFlushesAsThinking() {
        #expect(run(["<think>abc</thi"]) == [.thinking("abc"), .thinking("</thi")])
    }

    @Test func lessThanThatIsNotATagStaysInAnswer() {
        #expect(run(["a < b"]) == [.answer("a < b")])
    }

    @Test func loneLessThanAtPieceEndIsHeldThenResolved() {
        var s = ThinkingSplitter()
        #expect(s.feed("a<") == [.answer("a")])
        #expect(s.feed("b") == [.answer("<b")])
    }

    @Test func lessThanAtFlushIsEmittedAsText() {
        var s = ThinkingSplitter()
        #expect(s.feed("a<") == [.answer("a")])
        #expect(s.flush() == [.answer("<")])
    }

    @Test func startsInThinkingClosesOnTag() {
        #expect(run(["x</think>y"], startsInThinking: true) == [.thinking("x"), .answer("y")])
    }

    @Test func anOpeningTagInAReplyThatStartsInThinkingIsDropped() {
        #expect(run(["<think>\nx</think>y"], startsInThinking: true) == [.thinking("x"), .answer("y")])
        #expect(run(["<thi", "nk>x", "</think>y"], startsInThinking: true) == [.thinking("x"), .answer("y")])
        #expect(run(["\n<think>", "x</think>y"], startsInThinking: true) == [.thinking("x"), .answer("y")])
    }

    @Test func aLaterOpeningTagIsLiteralInThinkingThatStartedOpen() {
        #expect(run(["a<think>b</think>c"], startsInThinking: true) == [.thinking("a<think>b"), .answer("c")])
    }

    @Test func aHeldPartOfTheTagThatTurnsOutPlainIsKept() {
        #expect(run(["<th", "ink about it</think>y"], startsInThinking: true) == [.thinking("<think about it"), .answer("y")])
    }

    @Test func orphanCloseTagReclassifiesWhatCameBefore() {
        #expect(run(["thought</think>answer"]) == [.answer("thought"), .reclassifyAsThinking, .answer("answer")])
    }

    @Test func orphanCloseTagSplitAcrossPieces() {
        let out = run(["abc</th", "ink>\nfinal"])
        #expect(out == [.answer("abc"), .reclassifyAsThinking, .answer("final")])
    }

    @Test func orphanCloseTagAtStart() {
        #expect(run(["</think>hi"]) == [.reclassifyAsThinking, .answer("hi")])
    }

    @Test func closeTagAfterAnOpenTagIsNotOrphan() {
        #expect(run(["<think>a</think>b</think>c"]) == [.thinking("a"), .answer("b</think>c")])
    }

    @Test func secondOrphanIsLiteral() {
        #expect(run(["a</think>b</think>c"]) == [.answer("a"), .reclassifyAsThinking, .answer("b</think>c")])
    }
}
