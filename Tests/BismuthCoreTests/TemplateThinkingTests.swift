import Testing
@testable import BismuthCore

@Suite struct TemplateThinkingTests {
    @Test(arguments: ["enable_thinking", "reasoning_effort", "<|channel|>analysis", "\"analysis\"", "'analysis'"])
    func aMarkAnywhereInTheTemplateMeansItCanThink(_ mark: String) {
        #expect(templateCanThink("{# é #}\n{{ \(mark) }}\n{% if add_generation_prompt %}assistant{% endif %}"))
    }

    @Test func aThinkTagCountsOnlyInTheGenerationPrompt() {
        #expect(templateCanThink("{% if add_generation_prompt %}<think>\n{% endif %}"))
        #expect(!templateCanThink("<think></think>{% if add_generation_prompt %}assistant{% endif %}"))
        #expect(templateCanThink("<think>"))
        #expect(!templateCanThink("{{ m.content }}"))
        #expect(templateCanThink(nil))
    }
}
