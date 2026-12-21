@testable import BismuthKit
import Foundation
import Testing

/// The pure rule: one condition at a time, from a state where the read is wanted.
@Suite struct ReadAheadRuleTests {
    private var wanted: ReadAheadFacts {
        ReadAheadFacts(replyFinishedNormally: true, toolCallsThisRun: 1, modelIsGGUF: true, lastPromptTokens: 7_000,
                       queuedMessages: 0, engineBusy: false, nextTurnCompacts: false, lowPowerMode: false, thermalState: .nominal)
    }

    @Test func readsWhenEverythingHolds() { #expect(ReadAheadRule.shouldRead(wanted)) }

    @Test func notWhenTheReplyDidNotFinishNormally() {
        var f = wanted; f.replyFinishedNormally = false
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notWithoutToolCalls() {
        var f = wanted; f.toolCallsThisRun = 0
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notForAnotherEngine() {
        var f = wanted; f.modelIsGGUF = false
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notForAShortChat() {
        var f = wanted; f.lastPromptTokens = ReadAheadRule.minimumPromptTokens - 1
        #expect(!ReadAheadRule.shouldRead(f))
        f.lastPromptTokens = ReadAheadRule.minimumPromptTokens
        #expect(ReadAheadRule.shouldRead(f))
        f.lastPromptTokens = nil
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notWithAQueuedMessage() {
        var f = wanted; f.queuedMessages = 1
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notWhenTheEngineIsBusy() {
        var f = wanted; f.engineBusy = true
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func notWhenTheNextTurnCompactsFirst() {
        var f = wanted; f.nextTurnCompacts = true
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func neverInLowPowerMode() {
        var f = wanted; f.lowPowerMode = true
        #expect(!ReadAheadRule.shouldRead(f))
    }

    @Test func thermalStateBelowSeriousOnly() {
        var f = wanted
        for state in [ProcessInfo.ThermalState.nominal, .fair] {
            f.thermalState = state
            #expect(ReadAheadRule.shouldRead(f))
        }
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            f.thermalState = state
            #expect(!ReadAheadRule.shouldRead(f))
        }
    }

    @Test func allowedOnBattery() {
        // The rule has no battery input: the user allowed reading on battery.
        #expect(ReadAheadRule.shouldRead(wanted))
    }
}
