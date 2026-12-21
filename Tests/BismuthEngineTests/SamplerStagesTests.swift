import BismuthCore
import Testing
import llama
@testable import BismuthEngine

@Suite struct SamplerStagesTests {
    private let seed = UInt32(LLAMA_DEFAULT_SEED)

    @Test func stagesWithoutPresenceMatchToday() {
        let s = Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05)
        #expect(LlamaGeneration.samplerStages(s, hasGrammar: false)
            == [.topK(40), .topP(0.95), .minP(0.05), .temperature(0.7), .dist(seed)])
    }

    @Test func presenceGoesBeforeTopK() {
        let s = Sampling(temperature: 0.7, topP: 0.95, topK: 20, minP: 0, presencePenalty: 1.5)
        #expect(LlamaGeneration.samplerStages(s, hasGrammar: true)
            == [.grammar, .penalties(lastN: 64, presence: 1.5), .topK(20), .topP(0.95), .temperature(0.7), .dist(seed)])
    }

    @Test func eosBanComesBeforePenalties() {
        let s = Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: 1.5, ignoreEOS: true)
        #expect(LlamaGeneration.samplerStages(s, hasGrammar: false)
            == [.eosBan, .penalties(lastN: 64, presence: 1.5), .temperature(0.7), .dist(seed)])
    }

    @Test func greedyKeepsPenalties() {
        let s = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, presencePenalty: 1.5)
        #expect(LlamaGeneration.samplerStages(s, hasGrammar: false) == [.penalties(lastN: 64, presence: 1.5), .greedy])
    }

    @Test func nonFinitePresenceIsOff() {
        for p in [Double.nan, .infinity, -1, 0] {
            let s = Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: p)
            let stages = LlamaGeneration.samplerStages(s, hasGrammar: false)
            #expect(!stages.contains { if case .penalties = $0 { true } else { false } })
        }
    }

    @Test func promptTailIsTheLast64TextTokens() {
        var items: [PromptItem] = (0..<100).map { .token(llama_token($0)) }
        items.insert(.image(id: "x", nPos: 4), at: 50)
        let tail = LlamaGeneration.penaltyPromptTail(items)
        #expect(tail.count == 64)
        #expect(tail.last == 99)
        #expect(tail.first == 36)
        #expect(LlamaGeneration.penaltyPromptTail([.token(1), .image(id: "x", nPos: 2), .token(2)]) == [1, 2])
    }

    // MARK: - The chain really applies the penalty (no model needed)

    /// Builds the real chain from the stages Bismuth produces (less the final dist, which draws a token), over 6 tokens
    /// with equal logits of 2, with `prompt` as the prompt, and returns the logits after the chain.
    private func logitsAfterChain(presence: Double?, prompt: [llama_token]) throws -> [Float] {
        let s = Sampling(temperature: 1, topP: 1, topK: 0, minP: 0, presencePenalty: presence)
        let stages = LlamaGeneration.samplerStages(s, hasGrammar: false).filter { if case .dist = $0 { false } else { true } }
        let chain = try LlamaGeneration.buildChain(stages, vocabSize: 6, promptItems: prompt.map { .token($0) })
        defer { llama_sampler_free(chain) }
        var data = (0..<6).map { llama_token_data(id: llama_token($0), logit: 2, p: 0) }
        data.withUnsafeMutableBufferPointer { buffer in
            var array = llama_token_data_array(data: buffer.baseAddress, size: 6, selected: -1, sorted: false)
            llama_sampler_apply(chain, &array)
        }
        return data.sorted { $0.id < $1.id }.map(\.logit)
    }

    @Test func promptTokenLosesExactlyThePresenceOnce() throws {
        // Token 1 appears three times in the prompt; token 2 once; the rest never.
        let logits = try logitsAfterChain(presence: 1.5, prompt: [1, 1, 2, 1])
        #expect(logits == [2, 0.5, 0.5, 2, 2, 2])
    }

    @Test func presenceZeroChangesNothing() throws {
        #expect(try logitsAfterChain(presence: 0, prompt: [1, 1, 2]) == [2, 2, 2, 2, 2, 2])
        #expect(try logitsAfterChain(presence: nil, prompt: [1, 1, 2]) == [2, 2, 2, 2, 2, 2])
    }

    @Test func onlyThePromptTailIsFed() throws {
        // 70 tokens: token 0 is 70 positions back, outside the 64-token window; token 5 is inside.
        let prompt: [llama_token] = [0] + Array(repeating: 3, count: 68) + [5]
        let logits = try logitsAfterChain(presence: 1.5, prompt: prompt)
        #expect(logits == [2, 2, 2, 0.5, 2, 0.5])
    }
}
