import Foundation
import Testing
@testable import BismuthCore

@Suite struct AgentLogTests {
    private func agentLog() -> ChatLog {
        var log = ChatLog()
        log.journaling = true
        log.appendUser("hi")
        log.beginAgentReply(modelName: "Claude Opus")
        return log
    }

    private func answers(_ log: ChatLog) -> [String] {
        log.blocks.compactMap { if case .assistantText(_, let text, _) = $0 { text } else { nil } }
    }

    @Test func thinkTagsStayText() {
        var log = agentLog()
        let text = "<think>x</think> <tool_call>{}</tool_call>"
        for character in text { log.applyAgentText(String(character)) }
        log.finishReply(nil)
        #expect(log.blocks.count == 2)
        #expect(log.blocks.last == .assistantText(id: "a2", text: text, modelName: "Claude Opus"))
        #expect(log.takeToolCalls().isEmpty)
        #expect(log.takeMalformedReasons().isEmpty)
    }

    @Test func repeatedLinesAreNotCut() {
        var log = agentLog()
        let line = "the very same line again and again\n"
        for _ in 0..<400 { log.applyAgentText(line) }
        log.finishReply(nil)
        #expect(!log.repeatCut)
        #expect(answers(log) == [String(repeating: line, count: 400)])
    }

    @Test func thinkingThenTextMakesTwoBlocks() {
        var log = agentLog()
        log.applyAgentThinking("let me ")
        log.applyAgentThinking("see\n")
        log.applyAgentText("\n  Yes.")
        log.applyAgentText(" \n")
        log.finishReply(nil)
        #expect(Array(log.blocks.dropFirst()) == [.thinking(id: "t2", text: "let me see\n"),
                                                  .assistantText(id: "a3", text: "\n  Yes. \n", modelName: "Claude Opus")])
    }

    @Test func toolRowClosesTheOpenBlock() {
        var log = agentLog()
        log.applyAgentText("Looking.")
        log.appendToolCall(ToolCall(id: "toolu_1", name: "WebSearch", arguments: [:]))
        log.applyAgentText("Found it.")
        log.finishReply(nil)
        #expect(answers(log) == ["Looking.", "Found it."])
        guard case .tool(_, let record) = log.blocks[2] else { return #expect(Bool(false), "no tool row") }
        #expect(record.reply == 1)
    }

    @Test func journalFollowsAsForALocalReply() {
        var log = agentLog()
        log.applyAgentThinking("a")
        log.applyAgentThinking("b")
        log.applyAgentText("c")
        log.applyAgentText("d")
        log.finishReply(nil)
        let changes = log.drainChanges()
        #expect(Array(changes.dropFirst()) == [.appended(.thinking(id: "t2", text: "a")), .text(id: "t2", appended: "b"),
                                               .appended(.assistantText(id: "a3", text: "c", modelName: "Claude Opus")),
                                               .text(id: "a3", appended: "d")])
        var mirror = LogMirror()
        for change in changes { mirror.apply(change) }
        #expect(mirror.blocks == log.blocks)
    }

    @Test func emptyPiecesAddNothing() {
        var log = agentLog()
        log.applyAgentText("")
        log.applyAgentThinking("")
        #expect(log.blocks.count == 1)
        log.applyAgentText("a")
        log.applyAgentThinking("")
        log.applyAgentText("b")
        log.finishReply(nil)
        #expect(answers(log) == ["ab"])
    }

    @Test func endingKeepsTheTextAndClosesTheReply() {
        var log = agentLog()
        log.applyAgentText("half <thi")
        log.finishReply(nil, stoppedText: "Stopped.")
        log.applyAgentText("late")
        log.applyAgentThinking("late")
        #expect(answers(log) == ["half <thi"])
        #expect(log.blocks.count == 2)

        var failed = agentLog()
        failed.applyAgentText("part  \n")
        failed.failReply("Couldn't reach Anthropic. Check your connection.")
        failed.applyAgentText("late")
        #expect(Array(failed.blocks.dropFirst()) == [.assistantText(id: "a2", text: "part  \n", modelName: "Claude Opus"),
            .notice(id: "n3", kind: .error, text: "Couldn't reach Anthropic. Check your connection.")])

        var silent = agentLog()
        silent.finishReply(nil)
        #expect(silent.blocks.count == 1)
    }

    @Test func nothingIsLeftFromALocalReply() {
        var log = ChatLog()
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .hermesJSON, specs: []))
        log.applyPiece("local <thi")
        log.beginAgentReply(modelName: "Codex")
        log.applyAgentText("online")
        log.finishReply(nil)
        #expect(answers(log).last == "online")
        #expect(answers(log).count == 2)
        #expect(!log.isWritingCall)
    }

    @Test func aLocalReplyIsWatchedAgainAfterwards() {
        var log = agentLog()
        log.applyAgentText("x")
        log.finishReply(nil)
        log.beginReply(modelName: "m")
        log.applyAgentText("ignored")
        log.applyPiece("<think>t</think>answer")
        log.finishReply(nil)
        #expect(answers(log) == ["x", "answer"])

        log.beginReply(modelName: "m")
        let line = "the very same line again and again\n"
        for _ in 0..<400 { log.applyPiece(line) }
        #expect(log.repeatCut)
    }
}
