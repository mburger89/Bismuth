@testable import BismuthCore
import Foundation
import Testing

@Suite struct PromptEstimateTests {
    private func message(_ role: String, chars: Int, images: [String]? = nil) -> WireMessage {
        WireMessage(role: role, content: String(repeating: "x", count: chars), imagePaths: images)
    }

    private let baseline = PromptBaseline(promptTokens: 3_000, blockCount: 6, cardChars: 400, compactionID: "c1")

    @Test func tokensRoundUp() {
        #expect(PromptEstimate.tokens(chars: 0) == 0)
        #expect(PromptEstimate.tokens(chars: 1) == 1)
        #expect(PromptEstimate.tokens(chars: 4) == 1)
        #expect(PromptEstimate.tokens(chars: 5) == 2)
    }

    @Test func replyReserve() {
        #expect(PromptEstimate.replyReserve(contextLength: 8_192) == 1_024)
        #expect(PromptEstimate.replyReserve(contextLength: 32_768) == 2_048)
    }

    @Test func estimateFromBaselineAddsDelta() {
        let messages = [message("user", chars: 100), message("tool", chars: 4_000)]
        let value = PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: baseline, toolsChars: 5_000,
                                            card: String(repeating: "c", count: 400), compactionID: "c1", blockCount: 7,
                                            contextLength: 8_192)
        #expect(value == 3_000 + 1_150 + 8 + 1_024)  // 4,000 chars at 115%
    }

    @Test func baselineAddsOnlyGrowthOfTheCard() {
        let messages = [message("user", chars: 100)]
        let grown = PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: baseline, toolsChars: 0,
                                            card: String(repeating: "c", count: 800), compactionID: "c1", blockCount: 6,
                                            contextLength: 8_192)
        #expect(grown == 3_000 + 115 + 1_024)  // the card as a message: 800 chars at 115% + 8, less 400's 123
        let shrunk = PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: baseline, toolsChars: 0,
                                             card: nil, compactionID: "c1", blockCount: 6, contextLength: 8_192)
        #expect(shrunk == 3_000 + 1_024)
    }

    @Test func estimateFullWhenNoBaseline() {
        let messages = [message("system", chars: 400), message("user", chars: 100)]
        let value = PromptEstimate.estimate(messages: messages, newMessagesFrom: nil, baseline: nil, toolsChars: 4_000,
                                            card: String(repeating: "c", count: 40), compactionID: nil, blockCount: 1,
                                            contextLength: 8_192)
        #expect(value == (115 + 8) + (29 + 8) + (1_600 + 150) + (12 + 8) + 1_024)
    }

    @Test func estimateFullAfterNewCompaction() {
        let messages = [message("user", chars: 400)]
        let value = PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: baseline, toolsChars: 0,
                                            card: nil, compactionID: "c2", blockCount: 3, contextLength: 8_192)
        #expect(value == 123 + 1_024)
    }

    @Test func estimateFullWhenFewerBlocksThanTheBaseline() {
        let messages = [message("user", chars: 400)]
        let value = PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: baseline, toolsChars: 0,
                                            card: nil, compactionID: "c1", blockCount: 5, contextLength: 8_192)
        #expect(value == 123 + 1_024)
    }

    @Test func baselineWithoutANewMessageStartIsFull() {
        let messages = [message("user", chars: 400)]
        let value = PromptEstimate.estimate(messages: messages, newMessagesFrom: nil, baseline: baseline, toolsChars: 0,
                                            card: nil, compactionID: "c1", blockCount: 6, contextLength: 8_192)
        #expect(value == 123 + 1_024)
    }

    @Test func estimateCountsToolCallArguments() {
        let call = WireToolCall(id: "1", name: "read_file", arguments: ["path": .string("/some/long/path.txt")])
        let plain = WireMessage(role: "assistant", content: "")
        let withCall = WireMessage(role: "assistant", content: "", toolCalls: [call])
        func total(_ m: WireMessage) -> Int {
            PromptEstimate.estimate(messages: [m], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil, compactionID: nil,
                                    blockCount: 1, contextLength: 8_192)
        }
        let args = CompactionPlanner.argumentChars(of: ToolCall(id: "1", name: "read_file", arguments: call.arguments))
        #expect(total(withCall) - total(plain) == PromptEstimate.tokens(chars: (args + "read_file".count) * 115 / 100) + 24)
        #expect(total(withCall) > total(plain))
    }

    @Test func estimateCountsImages() {
        let with = PromptEstimate.estimate(messages: [message("user", chars: 40, images: ["/a.png", "/b.png"])], newMessagesFrom: nil,
                                           baseline: nil, toolsChars: 0, card: nil, compactionID: nil, blockCount: 1,
                                           contextLength: 8_192)
        let without = PromptEstimate.estimate(messages: [message("user", chars: 40)], newMessagesFrom: nil, baseline: nil,
                                              toolsChars: 0, card: nil, compactionID: nil, blockCount: 1, contextLength: 8_192)
        // Each image costs the most one can: a full-size image, never more than ctx/8 (1,024 at 8K).
        #expect(with - without == 2 * 1_024)
    }

    @Test func needsCompactionWhenOverTheContext() {
        #expect(!PromptEstimate.needsCompaction(8_192, contextLength: 8_192))
        #expect(PromptEstimate.needsCompaction(8_193, contextLength: 8_192))
    }

    @Test func aChangedFingerprintForcesTheFullPath() {
        let keyed = PromptBaseline(promptTokens: 3_000, blockCount: 6, cardChars: 0, compactionID: nil,
                                   fingerprint: PromptEstimate.fingerprint(toolsText: "[]", systemPrompt: "s", modelID: "m"))
        let messages = [message("user", chars: 400)]
        func total(_ print: Int) -> Int {
            PromptEstimate.estimate(messages: messages, newMessagesFrom: 1, baseline: keyed, toolsChars: 0, card: nil,
                                    compactionID: nil, blockCount: 6, contextLength: 8_192, fingerprint: print)
        }
        #expect(total(keyed.fingerprint) == 3_000 + 1_024)
        for changed in [PromptEstimate.fingerprint(toolsText: "[{}]", systemPrompt: "s", modelID: "m"),
                        PromptEstimate.fingerprint(toolsText: "[]", systemPrompt: "t", modelID: "m"),
                        PromptEstimate.fingerprint(toolsText: "[]", systemPrompt: "s", modelID: "n")] {
            #expect(changed != keyed.fingerprint)
            #expect(total(changed) == 123 + 1_024)
        }
    }

    @Test func toolDefinitionsAndCardAreCountedWithMargins() {
        let none = PromptEstimate.estimate(messages: [], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                           compactionID: nil, blockCount: 0, contextLength: 8_192)
        let tools = PromptEstimate.estimate(messages: [], newMessagesFrom: nil, baseline: nil, toolsChars: 4_000, card: nil,
                                            compactionID: nil, blockCount: 0, contextLength: 8_192)
        #expect(tools - none == 1_000 * 8 / 5 + 150)
    }

    @Test func toolsCharsIsTheFullSerializedJSON() throws {
        let spec = ReadFileTool().spec
        let json = try JSONEncoder().encode([spec])
        #expect(PromptEstimate.toolsChars([spec]) == json.count)
        #expect(PromptEstimate.toolsChars([spec]) > spec.description.count + spec.name.count)
    }

    /// Counting from per-spec sizes (measured once per registry) gives exactly what encoding the whole list gives.
    @Test func toolsTokensFromSpecSizesMatchesTheList() {
        let specs = (0..<5).map { i in
            ToolSpec(name: "tool_\(i)", description: String(repeating: "d", count: i * 37),
                     parameters: .object(["type": .string("object"), "properties": .object(["p\(i)": .object(["type": .string("string")])])]),
                     isReadOnly: i % 2 == 0, group: .mcp)
        }
        for count in 0...specs.count {
            let some = Array(specs.prefix(count))
            #expect(PromptEstimate.toolsTokens(specChars: some.map(PromptEstimate.specChars)) == PromptEstimate.toolsTokens(specs: some))
        }
    }

    @Test func usableLimitIsTheContextLessTheReserve() {
        #expect(PromptEstimate.usableLimit(contextLength: 8_192) == 7_168)
        #expect(PromptEstimate.usableLimit(contextLength: 32_768) == 30_720)
    }

    @Test func aPromptAtTheCompactionPointIsFull() {
        for context in [8_192, 32_768] {
            let point = PromptEstimate.usableLimit(contextLength: context)
            #expect(PromptEstimate.usedPercent(promptTokens: point, contextLength: context) == 100)
            #expect(!PromptEstimate.needsCompaction(point + PromptEstimate.replyReserve(contextLength: context), contextLength: context))
            #expect(PromptEstimate.needsCompaction(point + 1 + PromptEstimate.replyReserve(contextLength: context), contextLength: context))
            // 95% of the usable window is below the point where Bismuth compacts.
            let at95 = (point * 95 + 99) / 100
            #expect(PromptEstimate.usedPercent(promptTokens: at95, contextLength: context) == 95)
            #expect(!PromptEstimate.needsCompaction(at95 + PromptEstimate.replyReserve(contextLength: context), contextLength: context))
        }
    }

    @Test func usedPercentIsClampedAndNilWithoutFigures() {
        #expect(PromptEstimate.usedPercent(promptTokens: 40_000, contextLength: 32_768) == 100)
        #expect(PromptEstimate.usedPercent(promptTokens: 0, contextLength: 32_768) == nil)
        #expect(PromptEstimate.usedPercent(promptTokens: 100, contextLength: 0) == nil)
    }
}
