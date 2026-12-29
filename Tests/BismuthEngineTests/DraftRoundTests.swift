import Testing
import llama
@testable import BismuthEngine

/// The bookkeeping of one MTP round, with a scripted sampler.
struct DraftRoundTests {
    private static let end: llama_token = 0

    /// Runs `check` over `guesses` with a sampler that returns `picks` in order. `cancelAt` is the write (1-based) that
    /// reports the cancel.
    private func check(guesses: [llama_token], picks: [llama_token], generated: Int = 0, limit: Int = 100,
                       cancelAt: Int? = nil) -> (outcome: DraftRound.Outcome, asked: [Int], sent: [llama_token]) {
        var asked: [Int] = []
        var sent: [llama_token] = []
        let outcome = DraftRound.check(guesses: guesses, generated: generated, limit: limit,
                                       sample: { asked.append($0); return picks[$0] },
                                       isEnd: { $0 == Self.end },
                                       write: { sent.append($0); return sent.count != cancelAt })
        return (outcome, asked, sent)
    }

    @Test func keepsGuessesUpToTheFirstMiss() {
        let round = check(guesses: [5, 6, 7], picks: [5, 6, 9])
        #expect(round.outcome.written == [5, 6, 9])
        #expect(round.sent == [5, 6, 9])
        #expect(round.outcome.keep == 3)
        #expect(round.outcome.last == 9)
        #expect(round.outcome.stop == nil)
        #expect(round.asked == [0, 1, 2])
    }

    @Test func allRightGivesOneExtra() {
        let round = check(guesses: [5, 6, 7], picks: [5, 6, 7, 8])
        #expect(round.outcome.written == [5, 6, 7, 8])
        #expect(round.outcome.keep == 4)
        #expect(round.outcome.last == 8)
        #expect(round.outcome.stop == nil)
        #expect(round.asked == [0, 1, 2, 3])
    }

    @Test func endOfTextInsideGuessesStopsThere() {
        let round = check(guesses: [5, 6, 7], picks: [5, Self.end])
        #expect(round.outcome.written == [5])
        #expect(round.sent == [5])
        #expect(round.outcome.stop == .endOfText)
        #expect(round.outcome.keep == 2)
        #expect(round.asked == [0, 1])
    }

    @Test func endOfTextAsTheFirstPickKeepsOnlyTheLastToken() {
        let round = check(guesses: [5, 6], picks: [Self.end])
        #expect(round.outcome.written.isEmpty)
        #expect(round.outcome.last == nil)
        #expect(round.outcome.keep == 1)
        #expect(round.outcome.stop == .endOfText)
    }

    @Test func cancelInsideARoundStopsThere() {
        let round = check(guesses: [5, 6, 7], picks: [5, 6, 7, 8], cancelAt: 2)
        #expect(round.outcome.written == [5, 6])
        #expect(round.outcome.stop == .cancelled)
        #expect(round.outcome.keep == 2)
        #expect(round.asked == [0, 1])
    }

    @Test func neverWritesPastTheLimit() {
        let round = check(guesses: [5, 6, 7], picks: [5, 6, 7, 8], generated: 8, limit: 10)
        #expect(round.outcome.written == [5, 6])
        #expect(round.outcome.stop == .maxTokens)
        #expect(round.asked == [0, 1])
        // The second token was a right guess, so it is in the cache, as it would be after writing one at a time.
        #expect(round.outcome.keep == 3)
    }

    @Test func allowedIsCutByLimitAndContext() {
        func allowed(_ planned: Int, generated: Int = 0, limit: Int = .max, position: Int = 0, context: Int = 100) -> Int {
            DraftRound.allowed(planned: planned, generated: generated, limit: limit, position: position, contextLength: context)
        }
        #expect(allowed(4) == 4)
        #expect(allowed(0) == 0)
        // A round writes up to one more token than it guesses.
        #expect(allowed(4, generated: 7, limit: 10) == 2)
        #expect(allowed(4, generated: 9, limit: 10) == 0)
        #expect(allowed(4, generated: 10, limit: 10) == 0)
        // The last token and every guess need a position.
        #expect(allowed(4, position: 97) == 2)
        #expect(allowed(4, position: 99) == 0)
        #expect(allowed(4, position: 100) == 0)
    }
}
