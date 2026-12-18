@testable import BismuthCore
import Foundation
import Testing

private func result(tokens: Int, rate: Double) -> GenerateResult {
    GenerateResult(stopReason: .endOfText, promptTokens: 100, generatedTokens: tokens, timeToFirstTokenMs: 1,
                   tokensPerSecond: rate, promptTokensPerSecond: 1000)
}

@Suite struct ReplyMeterTests {
    @Test func speedIsTokenWeighted() {
        var meter = ReplyMeter()
        meter.add(result(tokens: 100, rate: 50))
        meter.add(result(tokens: 10, rate: 10))
        #expect(meter.tokensPerSecond == 37)
    }

    @Test func speedNilBeforeAnyGenerate() {
        #expect(ReplyMeter().tokensPerSecond == nil)
    }

    @Test func contextPercentRoundsDown() {
        #expect(ReplyMeter.contextPercent(promptTokens: 4_250, contextLength: 10_000) == 42)
        #expect(ReplyMeter.contextPercent(promptTokens: 8_499, contextLength: 10_000) == 84)
    }

    @Test func contextPercentClampsAt100() {
        #expect(ReplyMeter.contextPercent(promptTokens: 12_000, contextLength: 10_000) == 100)
    }

    @Test func contextPercentNilWithoutWindow() {
        #expect(ReplyMeter.contextPercent(promptTokens: 500, contextLength: 0) == nil)
        #expect(ReplyMeter.contextPercent(promptTokens: 0, contextLength: 10_000) == nil)
    }

    @Test func speedIgnoresEmptyAndNonFiniteRates() {
        var meter = ReplyMeter()
        meter.add(result(tokens: 0, rate: 40))
        meter.add(result(tokens: 50, rate: .nan))
        meter.add(result(tokens: 50, rate: .infinity))
        meter.add(result(tokens: 50, rate: 0))
        #expect(meter.tokensPerSecond == nil)
        meter.add(result(tokens: 40, rate: 20))
        meter.add(result(tokens: 0, rate: 99))
        meter.add(result(tokens: 50, rate: .nan))
        #expect(meter.tokensPerSecond == 20)
    }
}
