import BismuthCore
import Foundation
import Testing
@testable import BismuthEngine

/// Compares the prompt estimate with the real engine's prompt token count. Gated by `BISMUTH_LIVE=1`; run one at a time:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 swift test --no-parallel --filter PromptEstimateLiveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct PromptEstimateLiveTests {
    @Test func estimateIsNotBelowTheEnginesCount() async throws {
        let prose = "The quick brown fox jumps over the lazy dog while the build server compiles the module and the tests run. "
        let path = "/Users/example/project/Sources/Feature/Widget.swift"
        let messages = [
            WireMessage(role: "system", content: "You are a helpful assistant that works with files on the user's Mac."),
            WireMessage(role: "user", content: String(repeating: prose, count: 6)),
            WireMessage(role: "assistant", content: "I will read the file first.",
                        toolCalls: [WireToolCall(id: "call1", name: "read_file", arguments: ["path": .string(path)])]),
            WireMessage(role: "tool", content: String(repeating: "let value = compute(input) // step\n", count: 40),
                        toolCallID: "call1", name: "read_file"),
            WireMessage(role: "assistant", content: String(repeating: prose, count: 3)),
            WireMessage(role: "user", content: "Thanks. Now explain what the file does in two sentences.")
        ]
        let contextLength = 4_096
        let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: 1, maxTokens: 1)
        try await LiveEngineTests.withEngine(contextLength: contextLength) { client, _ in
            let params = GenerateParams(requestID: "estimate", messages: messages, sampling: sampling, thinking: false)
            let (_, result) = try await LiveEngineTests.collect(await client.generate(params))
            let real = try #require(result).promptTokens
            let estimate = PromptEstimate.estimate(messages: messages, newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                                   compactionID: nil, blockCount: messages.count, contextLength: contextLength)
            let prompt = estimate - PromptEstimate.replyReserve(contextLength: contextLength)
            print("LIVE_ESTIMATE real=\(real) estimatePrompt=\(prompt) estimateWithReserve=\(estimate)")
            #expect(prompt >= real)
            #expect(estimate >= real)
        }
    }

    /// Tools on, a card of about 250 tokens, and a code- and JSON-heavy tool result: the case chars / 4 is worst at.
    @Test func estimateHoldsWithToolsCardAndCode() async throws {
        let specs = [ReadFileTool().spec, ListDirectoryTool().spec, ShellTool().spec]
        // Real Swift source from this repository and plain JSON records: realistic dense text. (A fixture of nothing but
        // punctuation runs at about 2 characters a token and is not what a tool returns.)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BismuthCore/Compaction/CompactionPlanner.swift")
        let code = String(try String(contentsOf: source, encoding: .utf8).prefix(3_600))
        let json = "[" + (1...24).map {
            "{\"id\":\($0),\"name\":\"widget-\($0)\",\"status\":\"active\",\"owner\":\"team-\($0 % 5)\",\"size\":\($0 * 137)}"
        }.joined(separator: ",") + "]"
        let card = "Goal: make the widget build pass. " + String(repeating: "Fact: read_file /src/Widget.swift ok. ", count: 25)
        let path = "/Users/example/project/Sources/Feature/Widget.swift"
        let messages = [
            WireMessage(role: "system", content: "You are a helpful assistant that works with files on the user's Mac."),
            WireMessage(role: "user", content: "Open Widget.swift and tell me what the parser returns."),
            WireMessage(role: "assistant", content: "",
                        toolCalls: [WireToolCall(id: "call1", name: "read_file", arguments: ["path": .string(path)])]),
            WireMessage(role: "tool", content: code, toolCallID: "call1", name: "read_file"),
            WireMessage(role: "assistant", content: "",
                        toolCalls: [WireToolCall(id: "call2", name: "run_command", arguments: ["command": .string("cat data.json")])]),
            WireMessage(role: "tool", content: json, toolCallID: "call2", name: "run_command"),
            WireMessage(role: "user", content: "Summarise both results.")
        ]
        let contextLength = 8_192
        let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: 1, maxTokens: 1)
        try await LiveEngineTests.withEngine(contextLength: contextLength) { client, _ in
            let params = GenerateParams(requestID: "estimate2", messages: messages, sampling: sampling, thinking: false, tools: specs,
                                        taskCard: card)
            let (_, result) = try await LiveEngineTests.collect(await client.generate(params))
            let real = try #require(result).promptTokens
            let estimate = PromptEstimate.estimate(messages: messages, newMessagesFrom: nil, baseline: nil,
                                                   toolsChars: PromptEstimate.toolsChars(specs), card: card, compactionID: nil,
                                                   blockCount: messages.count, contextLength: contextLength)
            let prompt = estimate - PromptEstimate.replyReserve(contextLength: contextLength)
            print("LIVE_ESTIMATE_TOOLS real=\(real) estimatePrompt=\(prompt) estimateWithReserve=\(estimate)")
            #expect(prompt >= real)
        }
    }
}
