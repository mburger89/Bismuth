import BismuthCore
@testable import BismuthEngine
import BismuthEngineCommon
import Testing

@Suite struct PromptBuilderTests {
    static let qwenTemplate = """
    {%- for message in messages %}{{ '<|im_start|>' + message.role + '\\n' + message.content + '<|im_end|>' + '\\n' }}{%- endfor %}\
    {%- if add_generation_prompt %}{{ '<|im_start|>assistant\\n' }}{%- endif %}
    """

    static let messages = [
        WireMessage(role: "system", content: "Be brief."),
        WireMessage(role: "user", content: "Hi"),
    ]

    @Test func chatMLTemplateRendersImStart() {
        let (prompt, fallback) = PromptBuilder(template: Self.qwenTemplate).render(Self.messages, thinking: true)
        #expect(prompt.hasPrefix("<|im_start|>system"))
        #expect(prompt.hasSuffix("<|im_start|>assistant\n"))
        #expect(prompt.contains("<|im_start|>user\nHi<|im_end|>\n"))
        #expect(!fallback)
    }

    /// The legacy path closes an empty think block by hand; Jinja renders the template instead and `enable_thinking` does it.
    @Test func thinkingOffAppendsEmptyThinkBlock() {
        // The trailing `{% for %}` does not parse, so Jinja is out and llama.cpp renders the ChatML part.
        let template = Self.qwenTemplate + "<think>{% for %}"
        let on = PromptBuilder(template: template).render(Self.messages, thinking: true)
        let off = PromptBuilder(template: template).render(Self.messages, thinking: false)
        #expect(!on.prompt.contains("<think>"))
        #expect(off.prompt == on.prompt + "<think>\n\n</think>\n\n")
    }

    @Test func thinkingOffWithoutThinkTemplateUnchanged() {
        let on = PromptBuilder(template: Self.qwenTemplate).render(Self.messages, thinking: true)
        let off = PromptBuilder(template: Self.qwenTemplate).render(Self.messages, thinking: false)
        #expect(on.prompt == off.prompt)
    }

    @Test func unknownTemplateFallsBackToChatML() {
        let (prompt, fallback) = PromptBuilder(template: "no known markers {% for %}").render(Self.messages, thinking: true)
        #expect(fallback)
        #expect(prompt == "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n")
    }

    @Test func nilTemplateFallsBackToChatML() {
        let (prompt, fallback) = PromptBuilder(template: nil).render(Self.messages, thinking: true)
        #expect(fallback)
        #expect(prompt.hasPrefix("<|im_start|>system\n"))
        #expect(prompt.hasSuffix("<|im_start|>assistant\n"))
    }

    @Test func longMessagesGrowTheBuffer() {
        let long = String(repeating: "word ", count: 20_000)
        let (prompt, _) = PromptBuilder(template: Self.qwenTemplate).render([WireMessage(role: "user", content: long)], thinking: true)
        #expect(prompt.contains(long))
    }
}

@Suite struct UTF8AssemblerTests {
    @Test func splitMultiByteCharacterWaitsForCompletion() {
        var assembler = UTF8Assembler()
        var out = ""
        for byte in Array("é😀".utf8) { out += assembler.append([byte]) }
        out += assembler.finish()
        #expect(out == "é😀")
    }

    @Test func incompleteTailIsHeldBack() {
        var assembler = UTF8Assembler()
        #expect(assembler.append([0x61, 0xF0, 0x9F]) == "a")
        #expect(assembler.append([0x98, 0x80]) == "😀")
    }

    @Test func invalidBytesAreDroppedNotReplaced() {
        var assembler = UTF8Assembler()
        let out = assembler.append([0x61, 0xFF, 0x62, 0x80, 0x63]) + assembler.finish()
        #expect(out == "abc")
        #expect(!out.contains("\u{FFFD}"))
    }

    @Test func asciiFastPathAndMixedStream() {
        var assembler = UTF8Assembler()
        #expect(assembler.append([0x68, 0x69]) == "hi")
        #expect(assembler.append([0xC3]) == "")
        #expect(assembler.append([0xA9, 0x21]) == "é!")
    }

    @Test func danglingLeadAtEndIsDropped() {
        var assembler = UTF8Assembler()
        #expect(assembler.append([0x61, 0xE2, 0x82]) == "a")
        #expect(assembler.finish() == "")
    }
}

@Suite struct PrefixReuseTests {
    @Test func commonPrefixIsCappedToLeaveOneTokenToDecode() {
        #expect(LlamaGeneration.commonPrefixLength([1, 2, 3], [1, 2, 3]) == 2)
        #expect(LlamaGeneration.commonPrefixLength([1, 2, 3, 4], [1, 2, 3]) == 2)
        #expect(LlamaGeneration.commonPrefixLength([1, 2, 3], [1, 2, 3, 4, 5]) == 3)
    }

    @Test func commonPrefixStopsAtFirstDifference() {
        #expect(LlamaGeneration.commonPrefixLength([1, 2, 9, 4], [1, 2, 3, 4]) == 2)
        #expect(LlamaGeneration.commonPrefixLength([9], [1, 2]) == 0)
    }

    @Test func emptyCachesAndPromptsGiveZero() {
        #expect(LlamaGeneration.commonPrefixLength([], [1, 2]) == 0)
        #expect(LlamaGeneration.commonPrefixLength([1], []) == 0)
        #expect(LlamaGeneration.commonPrefixLength([1], [1]) == 0)
    }
}

@Suite struct OpensThinkingProbeTests {
    private static func template(generationPrompt: String) -> String {
        "{%- for m in messages %}{{ '<|im_start|>' + m.role + '\\n' + m.content + '<|im_end|>\\n' }}{%- endfor %}"
            + "{%- if add_generation_prompt %}{{ '<|im_start|>assistant\\n\(generationPrompt)' }}{%- endif %}"
    }

    @Test func opensThinkingIsReported() {
        #expect(PromptBuilder(template: Self.template(generationPrompt: "<think>\\n")).probe().opensThinking)
        #expect(!PromptBuilder(template: Self.template(generationPrompt: "")).probe().opensThinking)
        #expect(!PromptBuilder(template: nil).probe().opensThinking, "the ChatML fallback never opens thinking")
    }
}
