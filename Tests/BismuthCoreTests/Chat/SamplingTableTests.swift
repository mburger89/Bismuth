import Testing
@testable import BismuthCore

private func set(_ t: Double, _ p: Double, _ k: Int, _ m: Double, _ pr: Double) -> SamplingSet {
    SamplingSet(temperature: t, topP: p, topK: k, minP: m, presencePenalty: pr)
}

@Suite struct SamplingTableTests {
    private func get(_ f: ModelFamily, _ thinking: Bool = true, _ type: UInt32? = nil) -> SamplingSet? {
        SamplingTable.set(for: f, thinking: thinking, fileType: type)
    }

    @Test func qwen25() {
        #expect(get(.qwen25, true) == set(0.7, 0.8, 20, 0, 0))
        #expect(get(.qwen25, false) == set(0.7, 0.8, 20, 0, 0))
    }
    @Test func qwen3() {
        #expect(get(.qwen3, true) == set(0.6, 0.95, 20, 0, 0))
        #expect(get(.qwen3, false) == set(0.7, 0.8, 20, 0, 0))
    }
    @Test func qwen35And38() {
        for f in [ModelFamily.qwen35, .qwen38] {
            #expect(get(f, true) == set(0.6, 0.95, 20, 0, 1.5))
            #expect(get(f, false) == set(0.7, 0.8, 20, 0, 1.5))
        }
    }
    @Test func qwen36Thinking() { #expect(get(.qwen36, true) == set(0.6, 0.95, 20, 0, 1.5)) }
    @Test func qwen36Off() { #expect(get(.qwen36, false) == set(0.7, 0.8, 20, 0, 1.5)) }
    @Test func qwen4Thinking() { #expect(get(.qwen4, true) == set(1.0, 0.95, 20, 0, 0)) }
    @Test func qwen4Off() { #expect(get(.qwen4, false) == set(0.7, 0.8, 20, 0, 1.5)) }
    @Test func qwen4LowBit() {
        for type: UInt32 in [19, 24, 31] {
            #expect(get(.qwen4, true, type) == set(1.0, 0.95, 20, 0.01, 1.5))
            #expect(get(.qwen4, false, type) == set(0.7, 0.8, 20, 0.01, 1.5))
        }
        #expect(get(.qwen4, true, 15) == set(1.0, 0.95, 20, 0, 0))
        #expect(get(.qwen3, true, 24) == set(0.6, 0.95, 20, 0, 0))
    }
    @Test func gemma() {
        for f in [ModelFamily.gemma2, .gemma3, .gemma4] {
            #expect(get(f, true) == set(1.0, 0.95, 64, 0, 0))
            #expect(get(f, false) == set(1.0, 0.95, 64, 0, 0))
        }
    }
    @Test func gptOSS() { #expect(get(.gptOSS) == set(1.0, 1.0, 0, 0.01, 0)) }
    @Test func deepseek() {
        #expect(get(.deepseekR1) == set(0.6, 0.95, 0, 0.01, 0))
        #expect(get(.deepseekV3, false) == set(0.6, 0.95, 0, 0.01, 0))
        #expect(get(.deepseekV4) == set(1.0, 1.0, 0, 0, 0))
    }
    @Test func llama() {
        #expect(get(.llama3) == set(1.5, 0.95, 0, 0.1, 0))
        #expect(get(.llama4, false) == set(1.0, 0.9, 0, 0.01, 0))
    }
    @Test func inklingHasNoSet() {
        #expect(get(.inkling2, true) == nil)
        #expect(get(.inkling2, false) == nil)
    }
    @Test func todaysDefaults() {
        #expect(SamplingTable.todaysDefaults == set(0.7, 0.95, 40, 0.05, 0))
    }
    @Test func differsByThinkingFamilies() {
        let differ = ModelFamily.allCases.filter { SamplingTable.differsByThinking($0) }
        #expect(Set(differ) == [.qwen3, .qwen35, .qwen36, .qwen38, .qwen4])
    }
}
