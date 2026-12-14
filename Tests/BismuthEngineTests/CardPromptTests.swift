import BismuthCore
@testable import BismuthEngine
import Foundation
import Testing

@Suite struct CardPromptTests {
    static let names = ["qwen3.6", "nemotron3-nano-4b", "qwen2.5-coder"]

    static func builder(_ name: String) -> PromptBuilder {
        let t = JinjaPromptTests.tokens[name]!
        let builder = PromptBuilder(template: JinjaPromptTests.template(name), bosToken: t.bos, eosToken: t.eos)
        _ = builder.probe()
        return builder
    }

    static func card(now: String) -> String {
        """
        [Task card — kept by Bismuth for this chat. Not a message from the user.]
        Goal: tidy the notes (set by the user)
        Now: \(now)
        [End of task card]
        """
    }

    static let call = WireMessage(role: "assistant", content: "",
                                  toolCalls: [WireToolCall(id: "call_1", name: "read_file", arguments: ["path": .string("a.txt")])])
    static let result = WireMessage(role: "tool", content: "Buy milk", toolCallID: "call_1", name: "read_file")
    static let call2 = WireMessage(role: "assistant", content: "",
                                   toolCalls: [WireToolCall(id: "call_2", name: "read_file", arguments: ["path": .string("b.txt")])])
    static let result2 = WireMessage(role: "tool", content: "Buy eggs", toolCallID: "call_2", name: "read_file")

    @Test(arguments: names) func cardRendersLastAsUserTurn(_ name: String) throws {
        let b = Self.builder(name)
        #expect(b.cardPlacement == .ownMessage)
        let card = Self.card(now: "reading")
        let (prompt, fallback, _) = b.render(JinjaPromptTests.toolTurn, tools: JinjaPromptTests.tools, thinking: true, card: card)
        #expect(!fallback)
        let occurrences = prompt.components(separatedBy: "Goal: tidy the notes").count - 1
        #expect(occurrences == 1)
        let tool = try #require(prompt.range(of: "Buy milk"))
        let cardAt = try #require(prompt.range(of: "[Task card"))
        #expect(tool.upperBound <= cardAt.lowerBound)
        let bare = b.render(Array(JinjaPromptTests.toolTurn.prefix(1)), tools: nil, thinking: true, card: nil).prompt
        let generation = try #require(bare.range(of: "<|im_start|>assistant", options: .backwards)).lowerBound
        #expect(prompt.hasSuffix(String(bare[generation...])))
    }

    struct Last: Sendable, CustomTestStringConvertible {
        var label: String
        var history: [WireMessage]
        var testDescription: String { label }
    }

    static let lasts: [Last] = {
        let head = JinjaPromptTests.sysUser
        func tool(_ text: String) -> [WireMessage] {
            head + [call, WireMessage(role: "tool", content: text, toolCallID: "call_1", name: "read_file")]
        }
        return [
            Last(label: "empty tool result", history: tool("")),
            Last(label: "short result also in the card", history: tool("ok")),
            Last(label: "one char result", history: tool("o")),
            Last(label: "result repeated earlier", history: head + [
                WireMessage(role: "user", content: "Buy milk"), call,
                WireMessage(role: "tool", content: "Buy milk", toolCallID: "call_1", name: "read_file"),
            ]),
            Last(label: "tool last", history: head + [call, result]),
            Last(label: "assistant with content earlier", history: head + [
                WireMessage(role: "assistant", content: "Sure, reading it."),
                WireMessage(role: "user", content: "go"), call, result,
            ]),
        ]
    }()

    static func cardWithToolText() -> String { card(now: "o ok user a") }

    @Test(arguments: names, lasts) func prefixStableAcrossSteps(_ name: String, _ last: Last) throws {
        let b = Self.builder(name)
        let card = Self.cardWithToolText()
        let stable = try #require(b.stablePrefix(last.history, tools: JinjaPromptTests.tools, thinking: true, card: card))
        let full = b.render(last.history, tools: JinjaPromptTests.tools, thinking: true, card: card).prompt
        #expect(full.hasPrefix(stable))
        #expect(!stable.contains("[Task card"))
        let next = last.history + [Self.call2, Self.result2]
        let n1 = b.render(next, tools: JinjaPromptTests.tools, thinking: true, card: Self.card(now: "other")).prompt
        #expect(n1.hasPrefix(stable))
        // Most of the history is kept: the prefix reaches into the last message.
        #expect(stable.count > full.count / 2)
    }

    @Test(arguments: names) func consecutiveUserMessagesRender(_ name: String) {
        let b = Self.builder(name)
        let messages = [
            WireMessage(role: "system", content: "Be brief."),
            WireMessage(role: "user", content: "request"),
            WireMessage(role: "user", content: "[Summary of earlier work]"),
            Self.call, Self.result,
        ]
        let out = b.render(messages, tools: JinjaPromptTests.tools, thinking: true, card: Self.card(now: "x"))
        #expect(!out.usedFallback)
        #expect(out.prompt.contains("[Summary of earlier work]"))
    }

    @Test(arguments: names) func cardSuffixStartsWithWrapper(_ name: String) {
        let b = Self.builder(name)
        let out = b.render(JinjaPromptTests.toolTurn, tools: JinjaPromptTests.tools, thinking: true, card: Self.card(now: "x"))
        #expect(out.cardSuffix?.hasPrefix("[Task card — kept by Bismuth") == true)
    }

    @Test func appendedWhenTrailingUserThrows() {
        // The comment makes the detector see a Hermes-style template, so tool messages stay `tool`.
        let template = """
        {#- <tool_call> -#}
        {%- for m in messages -%}
        {%- if m.role == 'user' and loop.previtem is defined and loop.previtem.role == 'tool' -%}{{ raise_exception('no') }}{%- endif -%}
        [{{ m.role }}]{{ m.content }}
        {% endfor -%}
        {%- if add_generation_prompt %}[assistant]{% endif -%}
        """
        let b = PromptBuilder(template: template)
        _ = b.probe()
        #expect(b.cardPlacement == .appendedToLast)
        let out = b.render(JinjaPromptTests.toolTurn, tools: nil, thinking: true, card: "[Task card — kept by Bismuth x]\n[End of task card]")
        #expect(!out.usedFallback)
        #expect(out.prompt.contains("Buy milk\n\n[Task card — kept by Bismuth x]\n[End of task card]"))
        #expect(!out.prompt.contains("[user][Task card"))
    }

    @Test(arguments: names) func noCardMatchesGoldens(_ name: String) {
        let b = Self.builder(name)
        for (label, messages, tools) in [("plain", JinjaPromptTests.sysUser, nil as [ToolSpec]?),
                                         ("tools", JinjaPromptTests.sysUser, JinjaPromptTests.tools),
                                         ("toolTurn", JinjaPromptTests.toolTurn, JinjaPromptTests.tools)] {
            let out = b.render(messages, tools: tools, thinking: true, card: nil)
            #expect(out.prompt == JinjaPromptTests.golden(name, label))
            #expect(out.cardSuffix == nil)
        }
    }
}
