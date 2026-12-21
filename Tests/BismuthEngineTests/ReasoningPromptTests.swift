import BismuthCore
@testable import BismuthEngine
import BismuthEngineCommon
import Foundation
import Testing

/// The current turn's reasoning reaches the template as `reasoning_content`; `preserve_thinking` is set only on request.
@Suite struct ReasoningPromptTests {
    static func qwen36() -> PromptBuilder {
        let t = JinjaPromptTests.tokens["qwen3.6"]!
        let builder = PromptBuilder(template: JinjaPromptTests.template("qwen3.6"), bosToken: t.bos, eosToken: t.eos)
        _ = builder.probe()
        return builder
    }

    static let call = WireToolCall(id: "call_1", name: "read_file", arguments: ["path": .string("notes.txt")])

    static func step(reasoning: String?) -> [WireMessage] {
        [WireMessage(role: "system", content: "Be brief."),
         WireMessage(role: "user", content: "What is in notes.txt?"),
         WireMessage(role: "assistant", content: "", toolCalls: [call], reasoningContent: reasoning),
         WireMessage(role: "tool", content: "Buy milk", toolCallID: "call_1", name: "read_file")]
    }

    @Test func reasoningRendersInsideTheTurn() {
        let (prompt, fallback) = Self.qwen36().render(Self.step(reasoning: "R1"), tools: JinjaPromptTests.tools, thinking: true)
        #expect(!fallback)
        #expect(prompt.contains("<think>\nR1\n</think>"))
        let without = Self.qwen36().render(Self.step(reasoning: nil), tools: JinjaPromptTests.tools, thinking: true).prompt
        #expect(!without.contains("R1"))
    }

    @Test func noPreserveByDefault() {
        let history = [WireMessage(role: "user", content: "one"),
                       WireMessage(role: "assistant", content: "first answer", reasoningContent: "OLD"),
                       WireMessage(role: "user", content: "two")]
        let off = Self.qwen36().render(history, thinking: true).prompt
        #expect(!off.contains("OLD"))
        #expect(off.contains("first answer"))
        // The template reads the switch only when asked to.
        let on = Self.qwen36().render(history, thinking: true, preserveThinking: true).prompt
        #expect(on.contains("<think>\nOLD\n</think>"))
    }

    @Test func preserveSetsTheSwitch() {
        let b = PromptBuilder(template: "{{ preserve_thinking is defined }}")
        let user = [WireMessage(role: "user", content: "x")]
        #expect(b.renderJinja(user, tools: nil, thinking: true, addGenerationPrompt: true) == "False")
        #expect(b.renderJinja(user, tools: nil, thinking: true, preserveThinking: true, addGenerationPrompt: true) == "True")
        #expect(b.render(user, thinking: true, preserveThinking: true).prompt == "True")
        #expect(b.render(user, thinking: true, preserveThinking: false).prompt == "False")
        #expect(b.render(user, tools: nil, thinking: true, preserveThinking: true, card: "C").prompt == "True")
    }

    @Test func reasoningIsAnObjectKeyOnlyWhenNonEmpty() {
        let b = PromptBuilder(template: "{% for m in messages %}{{ m.reasoning_content is string }};{% endfor %}")
        let wire = [WireMessage(role: "assistant", content: "a", reasoningContent: "r"),
                    WireMessage(role: "assistant", content: "b", reasoningContent: ""),
                    WireMessage(role: "assistant", content: "c")]
        #expect(b.renderJinja(wire, tools: nil, thinking: true, addGenerationPrompt: false) == "True;False;False;")
    }

    @Test func strictTemplateStillRenders() {
        // A template that rejects `reasoning_content` and `preserve_thinking`: the renderer retries without both.
        let strict = """
        {% for m in messages %}{% if m.reasoning_content is string %}{{ raise_exception('no reasoning') }}{% endif %}\
        <|im_start|>{{ m.role }}\n{{ m.content }}<|im_end|>\n{% endfor %}\
        {% if preserve_thinking is defined and preserve_thinking %}{{ raise_exception('no preserve') }}{% endif %}\
        {% if add_generation_prompt %}<|im_start|>assistant\n{% endif %}
        """
        let b = PromptBuilder(template: strict)
        let wire = [WireMessage(role: "user", content: "hi"),
                    WireMessage(role: "assistant", content: "answer", reasoningContent: "SECRET-R"),
                    WireMessage(role: "user", content: "more")]
        for preserve in [false, true] {
            let (prompt, fallback) = b.render(wire, thinking: true, preserveThinking: preserve)
            #expect(!fallback)
            #expect(!prompt.contains("SECRET-R"))
            #expect(prompt.contains("answer"))
            #expect(prompt.hasSuffix("<|im_start|>assistant\n"))
        }
        let (withCard, cardFallback, _) = b.render(wire, tools: nil, thinking: true, preserveThinking: true, card: "CARD")
        #expect(!cardFallback && !withCard.contains("SECRET-R"))
    }

    @Test func toolTextPathKeepsReasoning() {
        // A template with no tool syntax of its own gets calls as text; the reasoning stays on the message.
        let b = PromptBuilder(template: "{% for m in messages %}[{{ m.reasoning_content }}]{{ m.content }}{% endfor %}")
        let prompt = b.render(Self.step(reasoning: "R1"), tools: JinjaPromptTests.tools, thinking: true).prompt
        #expect(prompt.contains("[R1]"))
    }
}
