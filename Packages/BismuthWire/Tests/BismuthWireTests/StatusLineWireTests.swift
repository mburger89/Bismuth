import Foundation
import Testing
@testable import BismuthWire

@Suite struct StatusLineWireTests {
    @Test func barAt42IsThreeOfSeven() { #expect(ChatStatus.bar(percent: 42) == "▇▇▇░░░░") }

    @Test func barAt50RoundsHalfUpToFour() { #expect(ChatStatus.bar(percent: 50) == "▇▇▇▇░░░") }

    @Test func contextBarText() {
        #expect(ChatStatus(contextPercent: 42).contextBarText == "▇▇▇░░░░ 42%")
        #expect(ChatStatus(contextPercent: 42).contextText == "Ctx ▇▇▇░░░░ 42%")
        #expect(ChatStatus(tokensPerSecond: 9).contextBarText == nil)
    }

    @Test func barClamps() {
        #expect(ChatStatus.bar(percent: -5) == "░░░░░░░")
        #expect(ChatStatus.bar(percent: 140) == "▇▇▇▇▇▇▇")
    }

    @Test func levelThresholds() {
        #expect(ChatStatus.level(percent: 69) == .normal)
        #expect(ChatStatus.level(percent: 70) == .amber)
        #expect(ChatStatus.level(percent: 84) == .amber)
        #expect(ChatStatus.level(percent: 85) == .red)
    }

    @Test func fullLine() {
        let s = ChatStatus(modelName: "Qwen3.6 35B-A3B", contextPercent: 42, tokensPerSecond: 38)
        #expect(s.line(modelText: "Qwen3.6 35B-A3B") == "Qwen3.6 35B-A3B · Ctx ▇▇▇░░░░ 42% · 38 tok/s")
        #expect(s.contextLevel == .normal)
        #expect(s.isMeasured)
    }

    @Test func lineSkipsUnknownParts() {
        #expect(ChatStatus(tokensPerSecond: 38).line(modelText: "M") == "M · 38 tok/s")
        let none = ChatStatus()
        #expect(none.line(modelText: "M") == "M")
        #expect(!none.isMeasured)
        #expect(none.contextLevel == nil)
    }

    @Test func flagsFallBackToSnapshotName() {
        #expect(ChatStatus(flags: RemoteFlags(), fallbackModelName: "A").modelName == "A")
        var f = RemoteFlags()
        f.modelName = "B"
        #expect(ChatStatus(flags: f, fallbackModelName: "A").modelName == "B")
    }

    @Test func flagsWithStatusRoundTrip() throws {
        let f = RemoteFlags(generating: true, modelName: "M", contextPercent: 42, tokensPerSecond: 38)
        let back = try JSONDecoder().decode(RemoteFlags.self, from: JSONEncoder().encode(f))
        #expect(back == f)
    }

    private let oldJSON = #"{"generating":false,"stopping":false,"compacting":false,"thinking":false}"#

    @Test func flagsWithoutStatusDecodeAsNil() throws {
        let f = try JSONDecoder().decode(RemoteFlags.self, from: Data(oldJSON.utf8))
        #expect(f.modelName == nil && f.contextPercent == nil && f.tokensPerSecond == nil)
    }

    @Test func flagsWithUnknownKeysStillDecode() throws {
        let json = oldJSON.dropLast() + #","futureField":1}"#
        let f = try JSONDecoder().decode(RemoteFlags.self, from: Data(json.utf8))
        #expect(f.generating == false)
    }
}
