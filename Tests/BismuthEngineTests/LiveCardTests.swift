import BismuthCore
import BismuthEngineCommon
import Darwin
import Foundation
import Testing
@testable import BismuthEngine

/// The task card at the end of the prompt, on real hybrid models. Gated by `BISMUTH_LIVE=1`; run one at a time:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 swift test --no-parallel --filter LiveCardTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveCardTests {
    static let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: 1, maxTokens: 24)

    /// About 600 tokens of finished steps, as a working card carries.
    static let done = (1...30).map { "Done: read note \($0), recorded its ledger total for the final summary." }.joined(separator: "\n")

    static func card(now: String) -> String {
        """
        [Task card — kept by Bismuth for this chat. Not a message from the user.]
        Goal: read the project notes one by one and total their ledger counts.
        \(done)
        Now: \(now)
        Next: add the counts and answer.
        [End of task card]
        """
    }

    static func toolResult(_ step: Int) -> String {
        (1...14).map { "Note \(step).\($0): the \(["harbour", "orchard", "quarry", "library", "foundry"][$0 % 5]) ledger lists \(step * 97 + $0 * 13) items." }
            .joined(separator: "\n")
    }

    /// A request long enough (about 1,500 tokens) for a checkpoint to sit well before the card.
    static let longRequest = "Read the notes in notes/ one by one and total their ledger counts. Background:\n"
        + (0..<60).map { "Item \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }.joined(separator: "\n")

    /// One call-and-result pair of a read_file run.
    static func pair(_ step: Int) -> [WireMessage] {
        let id = "call-\(step)"
        return [WireMessage(role: "assistant", content: "",
                            toolCalls: [WireToolCall(id: id, name: "read_file", arguments: ["path": .string("notes/\(step).txt")])]),
                WireMessage(role: "tool", content: toolResult(step), toolCallID: id, name: "read_file")]
    }

    /// Step 1 of a run, then step 2 (step 1's messages plus a call, a result and a changed card). `inMessages` puts the
    /// card in the messages instead (no engine card), which is where the checkpoint fell before it moved.
    static func twoSteps(inMessages: Bool, tools: [ToolSpec]) async throws -> (first: GenerateResult, second: GenerateResult) {
        var first: GenerateResult?
        var second: GenerateResult?
        try await LiveEngineTests.withEngine(contextLength: 8192) { client, _ in
            let base = [WireMessage(role: "user", content: Self.longRequest)]
            func send(_ id: String, _ messages: [WireMessage], now: String) async throws -> GenerateResult? {
                let card = card(now: now)
                let sent = inMessages ? messages + [WireMessage(role: "user", content: card)] : messages
                let params = GenerateParams(requestID: id, messages: sent, sampling: sampling, thinking: false, tools: tools,
                                            toolGrammar: true, taskCard: inMessages ? nil : card)
                return try await LiveEngineTests.collect(await client.generate(params)).result
            }
            first = try await send("s1", base, now: "reading note 1.")
            second = try await send("s2", base + pair(1), now: "reading note 2.")
        }
        return (try #require(first), try #require(second))
    }

    @Test func liveCardStepReusesCheckpoint() async throws {
        let tools = [ReadFileTool().spec]
        let moved = try await Self.twoSteps(inMessages: false, tools: tools)
        let old = try await Self.twoSteps(inMessages: true, tools: tools)
        print("LIVE_CARD reuse card-before-checkpoint: step1 prompt \(moved.first.promptTokens), step2 cached "
            + "\(moved.second.cachedPromptTokens ?? -1) of \(moved.second.promptTokens), ttft \(Int(moved.second.timeToFirstTokenMs)) ms")
        print("LIVE_CARD reuse card-in-messages (checkpoint at end-32): step1 prompt \(old.first.promptTokens), step2 cached "
            + "\(old.second.cachedPromptTokens ?? -1) of \(old.second.promptTokens), ttft \(Int(old.second.timeToFirstTokenMs)) ms")
        #expect((moved.second.cachedPromptTokens ?? 0) >= moved.first.promptTokens - 1_000)
        #expect((moved.second.cachedPromptTokens ?? 0) > (old.second.cachedPromptTokens ?? 0))
    }

    @Test func liveNemotronContinuesAfterCard() async throws {
        let messages = [
            WireMessage(role: "user", content: "What is the number in notes.txt?"),
            WireMessage(role: "assistant", content: "",
                        toolCalls: [WireToolCall(id: "c1", name: "read_file", arguments: ["path": .string("notes.txt")])]),
            WireMessage(role: "tool", content: "The number is 4417.", toolCallID: "c1", name: "read_file"),
        ]
        var sampling = Self.sampling
        sampling.maxTokens = 96
        let refusals = ["got it", "understood", "noted", "thanks"]
        var attempts: [String] = []
        for attempt in 1...2 {
            var reply = ""
            try await LiveEngineTests.withEngine(contextLength: 8192) { client, _ in
                let card = Self.card(now: "answering with the number from notes.txt.")
                let params = GenerateParams(requestID: "n\(attempt)", messages: messages,
                                            sampling: attempt == 1 ? sampling : Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, seed: 7, maxTokens: 96),
                                            thinking: false, tools: [ReadFileTool().spec], toolGrammar: true, taskCard: card)
                reply = try await LiveEngineTests.collect(await client.generate(params)).pieces.joined()
            }
            attempts.append(reply)
            let lower = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let passed = reply.contains("4417") && !refusals.contains { lower.hasPrefix($0) }
            print("LIVE_CARD continues attempt \(attempt): \(passed ? "PASS" : "FAIL") reply: \(reply.prefix(160))")
            if passed { return }
        }
        Issue.record("Nemotron did not continue after the card in 2 attempts: \(attempts)")
    }

    /// Free plus inactive memory in bytes.
    static func availableMemory() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return (UInt64(stats.free_count) + UInt64(stats.inactive_count)) * UInt64(getpagesize())
    }

    @Test func liveQwen36CardReuse() async throws {
        let model = LiveVisionTests.qwenModel
        guard FileManager.default.fileExists(atPath: model.path) else { print("LIVE_CARD qwen36 skipped: model not found"); return }
        let free = Self.availableMemory()
        guard free >= 26 << 30 else {
            print("LIVE_CARD qwen36 skipped: \(free >> 30) GB free is under 26 GB")
            return
        }
        var first: GenerateResult?
        var second: GenerateResult?
        let tools = [ReadFileTool().spec]
        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            _ = try await client.load(LoadParams(path: model.path, contextLength: 8192, kvCache: .f16, gpuLayers: -1))
            let base = [WireMessage(role: "user", content: "Read the notes in notes/ one by one and total their ledger counts.")]
            func send(_ id: String, _ messages: [WireMessage], now: String) async throws -> GenerateResult? {
                let params = GenerateParams(requestID: id, messages: messages, sampling: Self.sampling, thinking: false, tools: tools,
                                            toolGrammar: false, taskCard: Self.card(now: now))
                return try await LiveEngineTests.collect(await client.generate(params)).result
            }
            first = try await send("q1", base, now: "reading note 1.")
            second = try await send("q2", base + Self.pair(1), now: "reading note 2.")
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
        let a = try #require(first), b = try #require(second)
        print("LIVE_CARD qwen36 step1 prompt \(a.promptTokens), step2 cached \(b.cachedPromptTokens ?? -1) of \(b.promptTokens)")
        #expect((b.cachedPromptTokens ?? 0) >= a.promptTokens - 1_000)
    }
}

/// The stable prefix's tokens are a prefix of the full prompt's tokens, once the last `cardHeaderMargin` are dropped.
/// Gated like the other live suites: it loads a real tokenizer.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct StablePrefixTokenTests {
    @Test func stablePrefixTokensArePrefixOfFullPromptMinusMargin() throws {
        let model = try LlamaModel(path: LiveEngineTests.modelPath, gpuLayers: 0)
        let generation = try LlamaGeneration(model: model, contextLength: 4096, kvCache: .f16)
        let prompts = PromptBuilder(template: model.chatTemplate, bosToken: model.bosToken, eosToken: model.eosToken)
        let tools = [ReadFileTool().spec]
        for step in 1...4 {
            let messages = [WireMessage(role: "user", content: "Read the notes.")] + (1..<step).flatMap { LiveCardTests.pair($0) }
            let card = LiveCardTests.card(now: "reading note \(step).")
            let stable = try #require(prompts.stablePrefix(messages, tools: tools, thinking: false, card: card))
            let full = prompts.render(messages, tools: tools, thinking: false, card: card).prompt
            #expect(full.hasPrefix(stable))
            let prefixTokens = try generation.tokenize(stable)
            let fullTokens = try generation.tokenize(full)
            let safe = prefixTokens.count - LlamaGeneration.cardHeaderMargin
            #expect(safe > 0 && Array(fullTokens.prefix(safe)) == Array(prefixTokens.prefix(safe)))
        }
    }

    /// What the stable prefix costs per step on a chat of about 4K tokens: the extra template renders and its tokenization.
    @Test func stablePrefixCostPerStep() throws {
        let model = try LlamaModel(path: LiveEngineTests.modelPath, gpuLayers: 0)
        let generation = try LlamaGeneration(model: model, contextLength: 8192, kvCache: .f16)
        let prompts = PromptBuilder(template: model.chatTemplate, bosToken: model.bosToken, eosToken: model.eosToken)
        let tools = [ReadFileTool().spec]
        let messages = [WireMessage(role: "user", content: LiveCardTests.longRequest)] + (1...8).flatMap { LiveCardTests.pair($0) }
        let card = LiveCardTests.card(now: "reading note 7.")
        let clock = ContinuousClock()
        var renderMs: [Double] = [], tokenizeMs: [Double] = []
        var tokens = 0
        for _ in 0..<10 {
            var stable: String?
            renderMs.append(clock.measure { stable = prompts.stablePrefix(messages, tools: tools, thinking: false, card: card) }.seconds * 1000)
            let text = try #require(stable)
            tokenizeMs.append(try clock.measure { tokens = try generation.tokenize(text).count }.seconds * 1000)
        }
        let r = renderMs.sorted()[5], t = tokenizeMs.sorted()[5]
        print("LIVE_CARD cost stablePrefix (2 renders) median \(String(format: "%.2f", r)) ms, tokenize median \(String(format: "%.2f", t)) ms, "
            + "stable prefix \(tokens) tokens, total \(String(format: "%.2f", r + t)) ms")
        #expect(tokens > 3_500)
    }
}
