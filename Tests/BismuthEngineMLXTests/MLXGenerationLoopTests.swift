import BismuthCore
import Foundation
import Testing
@testable import BismuthEngineMLX

struct MLXGenerationLoopTests {
    private func sampling(maxTokens: Int? = nil, ignoreEOS: Bool? = nil) -> Sampling {
        Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, maxTokens: maxTokens, ignoreEOS: ignoreEOS)
    }

    private final class Feed {
        var tokens: [Int]
        var calls = 0
        init(_ tokens: [Int]) { self.tokens = tokens }
        func next() -> Int? { calls += 1; return tokens.isEmpty ? nil : tokens.removeFirst() }
    }

    private func run(promptCount: Int = 10, contextLength: Int = 100, sampling: Sampling, stop: Set<Int> = [99],
                     feed: Feed, endless: Bool = false, cancelAfter: Int? = nil,
                     clock: @escaping () -> ContinuousClock.Instant = { .now }) -> (GenerateResult, [String]) {
        var emitted: [String] = []
        var counter = 0
        let result = MLXGeneration.run(
            promptCount: promptCount, contextLength: contextLength, sampling: sampling, stopTokens: stop,
            next: { endless ? { counter += 1; return counter }() : feed.next() },
            decode: { "t\($0)" }, finishDecode: { "" },
            isCancelled: { cancelAfter.map { emitted.count >= $0 } ?? false },
            emit: { emitted.append($0) }, clock: clock)
        return (result, emitted)
    }

    @Test func promptAtContextLimitReturnsContextFullWithoutDecoding() {
        let feed = Feed([1, 2])
        let (result, emitted) = run(promptCount: 100, contextLength: 100, sampling: sampling(), feed: feed)
        #expect(result.stopReason == .contextFull)
        #expect(result.generatedTokens == 0)
        #expect(result.promptTokens == 100)
        #expect(feed.calls == 0)
        #expect(emitted.isEmpty)
    }

    @Test func replyStopsWithContextFullAtLimit() {
        let (result, _) = run(promptCount: 10, contextLength: 15, sampling: sampling(), feed: Feed([]), endless: true)
        #expect(result.stopReason == .contextFull)
        #expect(result.generatedTokens == 5)
    }

    @Test func maxTokensStopsExactly() {
        let (result, emitted) = run(sampling: sampling(maxTokens: 3), feed: Feed([]), endless: true)
        #expect(result.stopReason == .maxTokens)
        #expect(result.generatedTokens == 3)
        #expect(emitted == ["t1", "t2", "t3"])
    }

    @Test func stopTokenEndsWithoutEmittingIt() {
        let (result, emitted) = run(sampling: sampling(), feed: Feed([1, 99, 2]))
        #expect(result.stopReason == .endOfText)
        #expect(emitted == ["t1"])
        #expect(result.generatedTokens == 1)
    }

    @Test func ignoreEOSRunsPastStopToken() {
        let (result, _) = run(sampling: sampling(maxTokens: 3, ignoreEOS: true), feed: Feed([1, 99, 2, 4]))
        #expect(result.generatedTokens == 3)
        #expect(result.stopReason == .maxTokens)
    }

    @Test func cancelLandsBetweenTokens() {
        let (result, emitted) = run(sampling: sampling(), feed: Feed([]), endless: true, cancelAfter: 2)
        #expect(result.stopReason == .cancelled)
        #expect(result.generatedTokens == 2)
        #expect(emitted.count == 2)
    }

    @Test func iteratorEndIsEndOfText() {
        let (result, _) = run(sampling: sampling(), feed: Feed([1, 2]))
        #expect(result.stopReason == .endOfText)
        #expect(result.generatedTokens == 2)
    }

    @Test func finishDecodeIsEmitted() {
        var emitted: [String] = []
        _ = MLXGeneration.run(promptCount: 1, contextLength: 10, sampling: sampling(), stopTokens: [],
                              next: { nil }, decode: { _ in "" }, finishDecode: { "tail" },
                              isCancelled: { false }, emit: { emitted.append($0) })
        #expect(emitted == ["tail"])
    }

    @Test func timingsUseInjectedClock() {
        // Clock reads: start, then one per sample (lastSample, with firstSample the first), then one per emitted piece.
        let base = ContinuousClock.now
        var reads = 0
        let clock: () -> ContinuousClock.Instant = {
            defer { reads += 1 }
            return base + .milliseconds(reads * 100)
        }
        let (result, _) = run(promptCount: 50, sampling: sampling(maxTokens: 3), feed: Feed([]), endless: true, clock: clock)
        // reads: 0 start; token1: sample 1 (100), first piece 2 (200); token2: sample 3 (300); token3: sample 4 (400)
        #expect(result.generatedTokens == 3)
        #expect(abs(result.timeToFirstTokenMs - 200) < 0.001)
        #expect(abs(result.tokensPerSecond - 2.0 / 0.3) < 0.001)
        #expect(abs(result.promptTokensPerSecond - 50 / 0.1) < 0.001)
        #expect(result.cachedPromptTokens == 0)
    }

    /// The iterator's constructor prefills, so `generate` takes the start time before building it and passes it in.
    @Test func timingsIncludePrefill() {
        let base = ContinuousClock.now
        let start = base                              // taken before the iterator is built
        var reads = 0
        // The first clock read inside `run` is the first sample, 500 ms after `start`: the fake prefill.
        let clock: () -> ContinuousClock.Instant = {
            defer { reads += 1 }
            return base + .milliseconds(500 + reads * 100)
        }
        var emitted: [String] = []
        var counter = 0
        let result = MLXGeneration.run(promptCount: 2000, contextLength: 4096, sampling: sampling(maxTokens: 2), stopTokens: [],
                                       next: { counter += 1; return counter }, decode: { "t\($0)" }, finishDecode: { "" },
                                       isCancelled: { false }, emit: { emitted.append($0) }, clock: clock, start: start)
        // reads: sample 1 (500), first piece (600), sample 2 (700)
        #expect(abs(result.timeToFirstTokenMs - 600) < 0.001)
        #expect(abs(result.promptTokensPerSecond - 2000 / 0.5) < 0.001)
        #expect(abs(result.tokensPerSecond - 1 / 0.2) < 0.001)
    }

    /// A fake prefill that works in chunks and checks the task's cancellation between them, as mlx-swift-lm's driver does.
    @Test func cancelDuringPrefillReturnsStoppedBeforeTheNextChunk() async throws {
        final class Counter: @unchecked Sendable { var chunks = 0 }
        let counter = Counter()
        let task = Task {
            try MLXGeneration.prefill(promptCount: 4096, isCancelled: { false }) {
                for _ in 0..<8 {
                    try Task.checkCancellation()
                    counter.chunks += 1
                    if counter.chunks == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                }
                return "iterator"
            }
        }
        let outcome = try await task.value
        #expect(outcome.value == nil)
        #expect(outcome.stopped?.stopReason == .cancelled)
        #expect(outcome.stopped?.promptTokens == 4096)
        #expect(counter.chunks == 3)
    }

    @Test func cancelBeforePrefillSkipsIt() throws {
        var built = false
        let outcome = try MLXGeneration.prefill(promptCount: 10, isCancelled: { true }) { built = true; return 1 }
        #expect(!built)
        #expect(outcome.stopped?.stopReason == .cancelled)
    }

    @Test func uncancelledPrefillYieldsTheValue() throws {
        let outcome = try MLXGeneration.prefill(promptCount: 10, isCancelled: { false }) { 7 }
        #expect(outcome.value == 7)
        #expect(outcome.stopped == nil)
    }
}
