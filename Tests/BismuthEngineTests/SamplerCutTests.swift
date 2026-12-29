import BismuthCore
import Foundation
import Testing
import llama
@testable import BismuthEngine

/// For comparing picks from two computations of the same scores: what a sampler chain leaves of them, and whether a
/// token it cut was at the cutoff.
enum SamplerCut {
    typealias Chain = UnsafeMutablePointer<llama_sampler>

    /// What `chain` leaves of `scores`, in the order a draw walks them.
    static func candidates(_ scores: [llama_token_data], _ chain: Chain) -> [llama_token_data] {
        var data = scores
        return data.withUnsafeMutableBufferPointer { buffer in
            var array = llama_token_data_array(data: buffer.baseAddress, size: buffer.count, selected: -1, sorted: false)
            llama_sampler_apply(chain, &array)
            return Array(UnsafeBufferPointer(start: array.data, count: array.size))
        }
    }

    /// `scores` moved by `shift` each, the way that helps `token` most: it up, every other down.
    static func favouring(_ token: llama_token, in scores: [llama_token_data], by shift: Float) -> [llama_token_data] {
        scores.map { llama_token_data(id: $0.id, logit: $0.logit + ($0.id == token ? shift : -shift), p: 0) }
    }

    /// The stage of `stages` (the chain without its draw) that removes `token` from `scores`, and whether a shift of at
    /// most `shift` in each score would keep it. Nil when the chain keeps it. `chain` builds a fresh chain of the stages
    /// it is given, which is freed here.
    static func find(_ token: llama_token, in scores: [llama_token_data], stages: [LlamaGeneration.SamplerStage], shift: Float,
                     chain: ([LlamaGeneration.SamplerStage]) throws -> Chain) throws
        -> (stage: LlamaGeneration.SamplerStage, restored: Bool)? {
        func keeps(_ count: Int, _ scores: [llama_token_data]) throws -> Bool {
            let built = try chain(Array(stages.prefix(count)))
            defer { llama_sampler_free(built) }
            return candidates(scores, built).contains { $0.id == token }
        }
        for (index, stage) in stages.enumerated() where try !keeps(index + 1, scores) {
            return (stage, try keeps(stages.count, favouring(token, in: scores, by: shift)))
        }
        return nil
    }

    /// The smallest shift, up to 1, at which the whole chain keeps `token`: how far it was from the cutoff. Nil when
    /// even 1 is not enough. For reports; the rule itself uses the measured shift.
    static func shiftNeeded(_ token: llama_token, in scores: [llama_token_data], stages: [LlamaGeneration.SamplerStage],
                            chain: ([LlamaGeneration.SamplerStage]) throws -> Chain) throws -> Float? {
        func keeps(_ shift: Float) throws -> Bool {
            let built = try chain(stages)
            defer { llama_sampler_free(built) }
            return candidates(favouring(token, in: scores, by: shift), built).contains { $0.id == token }
        }
        var low: Float = 0, high: Float = 1
        guard try keeps(high) else { return nil }
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if try keeps(middle) { high = middle } else { low = middle }
        }
        return high
    }

    /// Whether `stage` drops candidates at a threshold.
    static func isCutoff(_ stage: LlamaGeneration.SamplerStage) -> Bool {
        switch stage {
        case .topK, .topP, .minP: true
        default: false
        }
    }
}

struct SamplerCutTests {
    /// Three tokens with these probabilities under top-p 0.9, and what `find` says of the third at a shift of 0.01.
    private func third(_ probabilities: [Float]) throws -> (stage: LlamaGeneration.SamplerStage, restored: Bool)? {
        let scores = probabilities.enumerated().map { llama_token_data(id: llama_token($0.offset), logit: log($0.element), p: 0) }
        let stages = LlamaGeneration.samplerStages(Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0, seed: 1),
                                                   hasGrammar: false).dropLast()
        return try SamplerCut.find(2, in: scores, stages: Array(stages), shift: 0.01) {
            try LlamaGeneration.buildChain($0, vocabSize: 3, promptItems: [])
        }
    }

    /// The first two reach 0.901, so the third is just outside; a small shift takes them below 0.9.
    @Test func aTokenAtTheCutoffComesBack() throws {
        let found = try #require(try third([0.5, 0.401, 0.099]))
        #expect(found.stage == .topP(0.9))
        #expect(SamplerCut.isCutoff(found.stage))
        #expect(found.restored)
    }

    /// The first two reach 0.95: no shift that small brings the third back.
    @Test func aTokenWellPastTheCutoffStaysOut() throws {
        let found = try #require(try third([0.6, 0.35, 0.05]))
        #expect(found.stage == .topP(0.9))
        #expect(!found.restored)
    }

    @Test func theShiftNeededTellsHowFarTheCutoffWas() throws {
        func needed(_ probabilities: [Float]) throws -> Float {
            let scores = probabilities.enumerated().map { llama_token_data(id: llama_token($0.offset), logit: log($0.element), p: 0) }
            return try #require(try SamplerCut.shiftNeeded(2, in: scores, stages: [.topK(40), .topP(0.9)]) {
                try LlamaGeneration.buildChain($0, vocabSize: 3, promptItems: [])
            })
        }
        #expect(try needed([0.5, 0.401, 0.099]) <= 0.01)
        #expect(try needed([0.6, 0.35, 0.05]) > 0.1)
    }

    @Test func aKeptTokenIsNotCut() throws {
        #expect(try third([0.5, 0.3, 0.2]) == nil)
    }
}
