import Testing
@testable import BismuthCore

@Suite struct ChatLogTests {
    private func result(_ reason: StopReason) -> GenerateResult {
        GenerateResult(stopReason: reason, promptTokens: 1, generatedTokens: 1, timeToFirstTokenMs: 1,
                       tokensPerSecond: 1, promptTokensPerSecond: 1)
    }

    @Test func streamingAppendsToSameBlock() {
        var log = ChatLog()
        log.appendUser("hi")
        log.beginReply(modelName: "m")
        for p in ["a", "b", "c"] { log.applyPiece(p) }
        #expect(log.blocks.count == 2)
        guard case .assistantText(let id, let text, let model) = log.blocks[1] else {
            Issue.record("expected assistantText")
            return
        }
        #expect(text == "abc" && model == "m" && id.hasPrefix("a"))
        log.applyPiece("d")
        #expect(log.blocks[1].id == id)
    }

    @Test func thinkingThenAnswerMakesTwoBlocksInOrder() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("<think>plan</think>")
        log.applyPiece("\nanswer")
        log.finishReply(result(.endOfText))
        #expect(log.blocks.count == 2)
        guard case .thinking(_, "plan") = log.blocks[0], case .assistantText(_, "answer", _) = log.blocks[1] else {
            Issue.record("unexpected blocks \(log.blocks)")
            return
        }
    }

    @Test func contextFullAddsNotice() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("x")
        log.finishReply(result(.contextFull))
        guard case .notice(_, .error, let text) = log.blocks.last else {
            Issue.record("expected notice")
            return
        }
        #expect(text == "The conversation is longer than this model's context. "
            + "Start a new chat or raise the context length in model settings.")
    }

    @Test func cancelledAndErrorAndEndNotices() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.finishReply(result(.cancelled))
        #expect(log.blocks.last == .notice(id: log.blocks[0].id, kind: .info, text: "Stopped."))
        log.beginReply(modelName: "m")
        log.finishReply(result(.error))
        guard case .notice(_, .error, "The model stopped with an error.") = log.blocks.last else {
            Issue.record("expected error notice")
            return
        }
        let count = log.blocks.count
        log.beginReply(modelName: "m")
        log.finishReply(result(.maxTokens))
        log.beginReply(modelName: "m")
        log.finishReply(nil)
        #expect(log.blocks.count == count)
    }

    @Test func failReplyKeepsPartialAndAddsError() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("partial")
        log.failReply("boom")
        #expect(log.blocks.count == 2)
        guard case .assistantText(_, "partial", _) = log.blocks[0],
              case .notice(_, .error, "boom") = log.blocks[1] else {
            Issue.record("unexpected blocks")
            return
        }
    }

    @Test func truncateRemovesLaterBlocks() {
        var log = ChatLog()
        let u1 = log.appendUser("one")
        log.beginReply(modelName: "m")
        log.applyPiece("r")
        log.finishReply(nil)
        _ = log.appendUser("two")
        log.truncate(after: u1)
        #expect(log.blocks.count == 1)
        let u3 = log.appendUser("three")
        #expect(u3 != u1 && log.blocks.count == 2)
        log.replaceUserText(u1, with: "edited")
        #expect(log.blocks[0] == .user(id: u1, text: "edited"))
    }

    @Test func wireMessagesCarryTheTurnsThinkingAsReasoningAndSkipNotices() {
        var log = ChatLog()
        log.appendUser("q")
        log.beginReply(modelName: "m")
        log.applyPiece("<think>t</think>a")
        log.finishReply(result(.cancelled))
        #expect(log.wireMessages(systemPrompt: "sys") == [
            WireMessage(role: "system", content: "sys"),
            WireMessage(role: "user", content: "q"),
            WireMessage(role: "assistant", content: "a", reasoningContent: "t")
        ])
        #expect(log.wireMessages(systemPrompt: "  \n").first?.role == "user")
    }

    @Test func assistantBlocksSplitByThinkingJoin() {
        var log = ChatLog()
        log.appendUser("q")
        log.beginReply(modelName: "m")
        log.applyPiece("a<think>t</think>b")
        log.finishReply(nil)
        #expect(log.wireMessages(systemPrompt: "").last == WireMessage(role: "assistant", content: "ab", reasoningContent: "t"))
    }
}

@Suite struct ChatLogRobustnessTests {
    @Test func restoredGapsDoNotCollideIds() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "q"), .assistantText(id: "a4", text: "x", modelName: "m")])
        let id = log.appendUser("next")
        #expect(id == "u5")
        log.beginReply(modelName: "m")
        log.applyPiece("y")
        #expect(Set(log.blocks.map(\.id)).count == log.blocks.count)
    }

    @Test func twoThinkBlocksInOneReply() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        log.applyPiece("<think>a</think>x<think>b</think>y")
        log.finishReply(nil)
        let kinds = log.blocks.map { block -> String in
            switch block {
            case .thinking(_, let t): return "t:\(t)"
            case .assistantText(_, let t, _): return "a:\(t)"
            default: return "?"
            }
        }
        #expect(kinds == ["t:a", "a:x", "t:b", "a:y"])
        #expect(Set(log.blocks.map(\.id)).count == 4)
    }

    @Test func truncateThenNewReplyKeepsMapConsistent() {
        var log = ChatLog()
        let u1 = log.appendUser("one")
        log.beginReply(modelName: "m")
        log.applyPiece("first")
        log.finishReply(nil)
        let oldID = log.blocks[1].id
        log.truncate(after: u1)
        log.beginReply(modelName: "m")
        log.applyPiece("sec")
        log.applyPiece("ond")
        log.finishReply(nil)
        #expect(log.blocks.count == 2)
        #expect(log.blocks[1].id != oldID)
        guard case .assistantText(_, "second", _) = log.blocks[1] else {
            Issue.record("expected second")
            return
        }
    }

    @Test func manySinglePiecesAccumulate() {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        // Alternating pieces: 200 identical pieces in a row is a loop and gets cut.
        for i in 0..<50_000 { log.applyPiece(i % 2 == 0 ? "x" : "y") }
        log.finishReply(nil)
        #expect(log.blocks.count == 1)
        guard case .assistantText(_, let t, _) = log.blocks[0] else { return }
        #expect(t.count == 50_000)
    }

    @Test func appendNoticeAddsStandaloneNotice() {
        var log = ChatLog()
        log.appendUser("hi")
        log.appendNotice(.info, "Heads up")
        #expect(log.blocks.count == 2)
        guard case .notice(_, .info, "Heads up") = log.blocks[1] else {
            Issue.record("expected info notice")
            return
        }
    }

    @Test func orphanCloseTagTurnsTheAnswerSoFarIntoThinking() {
        var log = ChatLog()
        log.appendUser("hi")
        log.beginReply(modelName: "m")
        log.applyPiece("let me think")
        log.applyPiece("</thi")
        log.applyPiece("nk>The answer")
        log.finishReply(nil)
        #expect(log.blocks.count == 3)
        guard case .thinking(let tid, "let me think") = log.blocks[1],
              case .assistantText(let aid, "The answer", _) = log.blocks[2] else {
            Issue.record("unexpected \(log.blocks)"); return
        }
        #expect(tid == "a2", "converted in place: the id stays")
        #expect(aid != tid)
        #expect(log.wireMessages(systemPrompt: "").map(\.content) == ["hi", "The answer"])
    }

    @Test func orphanTagDoesNotTouchEarlierReplies() {
        var log = ChatLog()
        log.appendUser("one")
        log.beginReply(modelName: "m")
        log.applyPiece("first")
        log.finishReply(nil)
        log.appendUser("two")
        log.beginReply(modelName: "m")
        log.applyPiece("t</think>b")
        log.finishReply(nil)
        guard case .assistantText(_, "first", _) = log.blocks[1] else { Issue.record("first reply changed"); return }
        guard case .thinking(_, "t") = log.blocks[3] else { Issue.record("not reclassified"); return }
    }
}

@Suite struct ChatLogPlainTextTests {
    @Test func systemPlainFromReachesTheSystemMessageOnly() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "q")])
        let marked = log.wireMessages(systemPrompt: "own\n\nlist", images: .textOnly(contextLength: 0), systemPlainFrom: 5)
        #expect(marked.map(\.plainTextFrom) == [5, nil])
        #expect(log.wireMessages(systemPrompt: "own").map(\.plainTextFrom) == [nil, nil])
    }
}
