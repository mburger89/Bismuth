@testable import BismuthCore
import Foundation
import Testing

/// The current turn's thinking goes back to the model as `reasoning_content`, one step at a time.
@Suite struct ChatLogReasoningTests {
    private func tool(_ id: String, result: String = "body") -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: "read_file", arguments: ["path": .string("/a")]),
                                              status: .done, result: result))
    }

    private func reasoning(_ log: ChatLog) -> [String?] {
        log.wireMessages(systemPrompt: "").filter { $0.role == "assistant" }.map(\.reasoningContent)
    }

    @Test func currentTurnStepsCarryReasoning() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "R1"), tool("k3"),
                                   .thinking(id: "t4", text: "R2"), .assistantText(id: "a5", text: "done", modelName: "m")])
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.map(\.role) == ["user", "assistant", "tool", "assistant"])
        #expect(wire[1].reasoningContent == "R1")
        #expect(wire[3].reasoningContent == "R2")
        #expect(wire[1].toolCalls?.count == 1)
    }

    @Test func aStepWithOnlyCallsAfterThinkingStaysItsOwnMessage() {
        // R2 belongs to the second call, not to the first step's message.
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "R1"), tool("k3"),
                                   .thinking(id: "t4", text: "R2"), tool("k5")])
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.map(\.role) == ["user", "assistant", "tool", "assistant", "tool"])
        #expect(wire[1].reasoningContent == "R1")
        #expect(wire[3].reasoningContent == "R2")
        #expect(wire[1].toolCalls?.count == 1 && wire[3].toolCalls?.count == 1)
    }

    @Test func earlierTurnCarriesNone() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "one"), .thinking(id: "t2", text: "old"),
                                   .assistantText(id: "a3", text: "first answer", modelName: "m"),
                                   .user(id: "u4", text: "two"), .thinking(id: "t5", text: "new"),
                                   .assistantText(id: "a6", text: "second answer", modelName: "m")])
        #expect(reasoning(log) == [nil, "new"])
    }

    @Test func compactedBlocksCarryNone() {
        var log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "covered"), tool("k3"),
                                   .thinking(id: "t4", text: "kept"), .assistantText(id: "a5", text: "now", modelName: "m")])
        log.appendCompaction(CompactionRecord(summary: "S", summarySkipped: false, covered: [BlockRange(first: "t2", last: "k3")],
                                              clipped: [], coveredSteps: 1, trigger: .auto, modelName: "m",
                                              at: Date(timeIntervalSince1970: 0)))
        let wire = log.wireMessages(systemPrompt: "")
        let texts = wire.compactMap(\.reasoningContent)
        #expect(texts == ["kept"])
        #expect(!wire.contains { $0.reasoningContent == "covered" })
    }

    @Test func twoThinkingBlocksJoin() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "  first part \n"),
                                   .thinking(id: "t3", text: "second part"), .assistantText(id: "a4", text: "x", modelName: "m")])
        #expect(reasoning(log) == ["first part\n\nsecond part"])
    }

    @Test func thinkingOnlyStepSendsNoReasoning() {
        // A repeating-text cut can leave a step with only thinking: no assistant message is made for it.
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "R1"), tool("k3"),
                                   .thinking(id: "t4", text: "cut off")])
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.map(\.role) == ["user", "assistant", "tool"])
        #expect(!wire.contains { $0.reasoningContent == "cut off" })
        let only = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "R1")])
        #expect(only.wireMessages(systemPrompt: "").map(\.role) == ["user"])
    }

    @Test func thinkingOnlyStepThenContinueSendsOnlyTheNewReasoning() {
        // A repeating-text cut leaves thinking, the pause notice follows, and Continue runs the next step with no new user block.
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: "cut"),
                                   .notice(id: "n3", kind: .info, text: "The model is repeating itself."),
                                   .thinking(id: "t4", text: "R3"), tool("k5")])
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.map(\.role) == ["user", "assistant", "tool"])
        #expect(wire[1].reasoningContent == "R3")
        #expect(wire[1].toolCalls?.count == 1)
    }

    @Test func emptyThinkingSendsNothing() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "go"), .thinking(id: "t2", text: " \n "),
                                   .assistantText(id: "a3", text: "x", modelName: "m")])
        #expect(reasoning(log) == [nil])
    }

    @Test func estimateCountsReasoning() {
        let plain = WireMessage(role: "assistant", content: "ok")
        let thought = WireMessage(role: "assistant", content: "ok", reasoningContent: String(repeating: "r", count: 400))
        func size(_ m: WireMessage) -> Int {
            PromptEstimate.estimate(messages: [m], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                    compactionID: nil, blockCount: 1, contextLength: 8_192)
        }
        // 400 characters at 115% is 460, that is 115 tokens.
        #expect(size(thought) - size(plain) == 115)
    }

    @Test func reasoningCodesAndDecodesAbsent() throws {
        let message = WireMessage(role: "assistant", content: "x", reasoningContent: "why")
        let back = try JSONDecoder().decode(WireMessage.self, from: JSONEncoder().encode(message))
        #expect(back.reasoningContent == "why")
        let old = try JSONDecoder().decode(WireMessage.self, from: Data(#"{"role":"assistant","content":"x"}"#.utf8))
        #expect(old.reasoningContent == nil)
    }
}
