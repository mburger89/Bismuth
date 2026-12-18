import Testing
@testable import BismuthCore

@Suite struct ChatLogSteeredTests {
    private func result(_ reason: StopReason) -> GenerateResult {
        GenerateResult(stopReason: reason, promptTokens: 1, generatedTokens: 1, timeToFirstTokenMs: 1,
                       tokensPerSecond: 1, promptTokensPerSecond: 1)
    }

    @Test func appendUserSteeredRecordsID() {
        var log = ChatLog()
        let plain = log.appendUser("a")
        let steered = log.appendUser("b", steered: true)
        #expect(log.steeredUserIDs == [steered])
        #expect(!log.steeredUserIDs.contains(plain))
    }

    @Test func finishReplyCancelledWithNilTextAddsNoNotice() {
        var log = ChatLog()
        log.appendUser("hi")
        log.beginReply(modelName: "m")
        log.applyPiece("partial")
        log.finishReply(result(.cancelled), stoppedText: nil)
        guard case .assistantText = log.blocks.last else { Issue.record("expected the assistant text last"); return }
    }

    @Test func finishReplyCancelledDefaultStillSaysStopped() {
        var log = ChatLog()
        log.appendUser("hi")
        log.beginReply(modelName: "m")
        log.finishReply(result(.cancelled))
        guard case .notice(_, _, let text) = log.blocks.last else { Issue.record("expected a notice"); return }
        #expect(text == "Stopped.")
    }

    @Test func truncateDropsSteeredIDsPastTheCut() {
        var log = ChatLog()
        let first = log.appendUser("a", steered: true)
        let second = log.appendUser("b", steered: true)
        log.truncate(after: first)
        #expect(log.steeredUserIDs == [first])
        #expect(!log.steeredUserIDs.contains(second))
    }

    @Test func restoreSteeredKeepsOnlyExistingIDs() {
        var log = ChatLog()
        let id = log.appendUser("a")
        log.restoreSteered([id, "u99"])
        #expect(log.steeredUserIDs == [id])
    }
}
