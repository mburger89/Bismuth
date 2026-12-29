import Foundation
import Testing
@testable import BismuthCore

@Suite struct ChatLogTimesTests {
    private final class Clock: @unchecked Sendable {
        var seconds: TimeInterval = 1_000
        var date: Date { Date(timeIntervalSince1970: seconds) }
    }

    private func log(_ clock: Clock) -> ChatLog { ChatLog(now: { clock.date }) }

    private func ids(_ log: ChatLog) -> [String] { log.blocks.map(\.id) }

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    @Test func sentMessageAndReplyGetTheirTimes() {
        let clock = Clock()
        var log = log(clock)
        let user = log.appendUser("hi")
        log.beginReply(modelName: "m")
        clock.seconds = 1_010
        log.applyPiece("Hel")
        clock.seconds = 1_020
        log.applyPiece("lo")
        log.finishReply(nil)
        #expect(log.times == [user: at(1_000), ids(log)[1]: at(1_010)])
    }

    @Test func loadedBlocksHaveNoTimes() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "a"), .thinking(id: "t2", text: "b")])
        #expect(log.times.isEmpty && log.thinkingSeconds.isEmpty)
    }

    @Test func thinkingEndsWhenTextFollows() {
        let clock = Clock()
        var log = log(clock)
        log.beginReply(modelName: "m", startsInThinking: true)
        log.applyPiece("hmm")
        clock.seconds = 1_003
        log.applyPiece(" more")
        #expect(log.thinkingSeconds.isEmpty)
        clock.seconds = 1_004
        log.applyPiece("</think>")
        log.applyPiece("Answer")
        clock.seconds = 1_100
        log.applyPiece(" goes on")
        log.finishReply(nil)
        #expect(log.thinkingSeconds == [ids(log)[0]: 4])
    }

    @Test func thinkingEndsAtAToolCall() {
        let clock = Clock()
        var log = log(clock)
        log.beginAgentReply(modelName: "Claude")
        log.applyAgentThinking("hmm")
        clock.seconds = 1_002
        log.appendToolCall(ToolCall(id: "c1", name: "read_file", arguments: [:]))
        clock.seconds = 1_050
        log.applyAgentThinking("again")
        clock.seconds = 1_055
        log.applyAgentText("Done")
        clock.seconds = 1_090
        log.finishReply(nil)
        #expect(log.thinkingSeconds == [ids(log)[0]: 2, ids(log)[2]: 5])
    }

    @Test(arguments: [true, false]) func thinkingEndsWhenTheReplyFinishesOrFails(fails: Bool) {
        let clock = Clock()
        var log = log(clock)
        log.beginReply(modelName: "m", startsInThinking: true)
        log.applyPiece("hmm")
        clock.seconds = 1_007
        if fails { log.failReply("no") } else { log.finishReply(nil) }
        clock.seconds = 1_100
        log.finishReply(nil)
        log.appendNotice(.info, "later")
        #expect(log.thinkingSeconds == [ids(log)[0]: 7])
    }

    @Test func textTurnedIntoThinkingKeepsNoTimeAndGetsADuration() {
        let clock = Clock()
        var log = log(clock)
        log.beginReply(modelName: "m")
        log.applyPiece("reasoning")
        clock.seconds = 1_006
        log.applyPiece("</think>")
        clock.seconds = 1_008
        log.applyPiece("Answer")
        log.finishReply(nil)
        #expect(log.thinkingSeconds == [ids(log)[0]: 6])
        #expect(log.times == [ids(log)[1]: at(1_008)])
    }

    @Test func cuttingBackDropsThem() {
        let clock = Clock()
        var log = log(clock)
        let user = log.appendUser("hi")
        log.beginReply(modelName: "m", startsInThinking: true)
        log.applyPiece("hmm</think>Answer")
        log.finishReply(nil)
        log.truncate(after: user)
        #expect(log.times.keys.sorted() == [user])
        #expect(log.thinkingSeconds.isEmpty)

        log.beginReply(modelName: "m", startsInThinking: true)
        log.applyPiece("hmm</think>Answer")
        log.discardReply()
        #expect(log.times.keys.sorted() == [user])
        #expect(log.thinkingSeconds.isEmpty)
    }

    @Test func discardingOpenThinkingRecordsNothing() {
        var log = log(Clock())
        log.beginReply(modelName: "m", startsInThinking: true)
        log.applyPiece("hmm")
        log.discardReply()
        log.appendUser("next")
        #expect(log.thinkingSeconds.isEmpty)
    }

    @Test func anEditedMessageIsSentNow() {
        let clock = Clock()
        var log = log(clock)
        let user = log.appendUser("hi")
        clock.seconds = 5_000
        log.replaceUserText(user, with: "hello")
        #expect(log.times == [user: at(5_000)])
    }

    @Test(arguments: [true, false]) func aClockSetBackGivesNoDuration(reclassified: Bool) {
        let clock = Clock()
        var log = log(clock)
        log.beginReply(modelName: "m", startsInThinking: !reclassified)
        log.applyPiece("hmm")
        clock.seconds = 900
        log.applyPiece("</think>Answer")
        log.finishReply(nil)
        #expect(log.thinkingSeconds.isEmpty)
    }

    @Test func restoreKeepsOnlyWhatFitsABlock() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "a"), .thinking(id: "t2", text: "b"),
                                   .assistantText(id: "a3", text: "c", modelName: "m")])
        log.restoreTimes(["u1": at(1), "a3": at(2), "t2": at(3), "a9": at(4)],
                         thinkingSeconds: ["t2": 3, "a3": 1, "t9": 2])
        #expect(log.times == ["u1": at(1), "a3": at(2)])
        #expect(log.thinkingSeconds == ["t2": 3])
    }
}
