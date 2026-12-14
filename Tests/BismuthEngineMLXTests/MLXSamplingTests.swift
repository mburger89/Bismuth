import BismuthCore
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
}
