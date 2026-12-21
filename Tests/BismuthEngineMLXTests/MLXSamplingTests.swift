import BismuthCore
import MLX
import MLXLMCommon
import Testing
@testable import BismuthEngineMLX

struct MLXSamplingTests {
    @Test func mapsSampling() {
        let p = MLXSampling.parameters(Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, seed: 7, maxTokens: 64))
        #expect(p.temperature == 0.7)
        #expect(p.topP == 0.95)
        #expect(p.topK == 40)
        #expect(p.minP == 0.05)
        #expect(p.seed == 7)
        #expect(p.maxTokens == nil)
    }

    @Test func greedyAtZeroTemperature() {
        #expect(MLXSampling.parameters(Sampling(temperature: 0, topP: 1, topK: 0, minP: 0)).temperature == 0)
    }

    @Test func mlxPresence() {
        let on = MLXSampling.parameters(Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: 1.5))
        #expect(on.presencePenalty == 1.5)
        #expect(on.presenceContextSize == 64)
        #expect(MLXSampling.parameters(Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0)).presencePenalty == nil)
        #expect(MLXSampling.parameters(Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: .nan)).presencePenalty == nil)
    }

    /// The processor runs on a tiny array on the CPU stream, no model and no GPU.
    @Test func processorLowersPromptTokensByPresence() {
        Device.withDefaultDevice(.cpu) {
            let params = MLXSampling.parameters(Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: 1.5))
            var processor = params.processor()
            processor?.prompt(MLXArray([Int32]([1, 1, 2, 1])))
            let out = processor?.process(logits: MLXArray([Float](repeating: 2, count: 6)).reshaped(1, 6))
            #expect(out?.reshaped(6).asArray(Float.self) == [2, 0.5, 0.5, 2, 2, 2])
            let off = MLXSampling.parameters(Sampling(temperature: 0.7, topP: 1, topK: 0, minP: 0, presencePenalty: 0))
            #expect(off.processor() == nil)
        }
    }
}
