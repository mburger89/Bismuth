import BismuthCore
@testable import BismuthEngine
import BismuthEngineCommon
import Foundation
import Testing

@Suite struct JinjaPromptTests {
    // MARK: Fixtures

    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func template(_ name: String) -> String {
        (try? String(contentsOf: fixtures.appendingPathComponent("templates/\(name).jinja"), encoding: .utf8)) ?? ""
    }

    static func golden(_ name: String, _ case: String) -> String {
        (try? String(contentsOf: fixtures.appendingPathComponent("goldens/\(name)-\(`case`).txt"), encoding: .utf8)) ?? ""
    }

    /// The BOS and EOS texts of each model, as read from its GGUF.
    static let tokens: [String: (bos: String, eos: String)] = [
        "qwen3.6": ("<|endoftext|>", "<|im_end|>"),
        "nemotron3-nano-4b": ("<s>", "<|im_end|>"),
        "qwen2.5-coder": ("<|endoftext|>", "<|im_end|>"),
    ]

    static let tools: [ToolSpec] = [
        ToolSpec(name: "read_file", description: "Read a text file.",
                 parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["path": .object(["type": .string("string"), "description": .string("File path")])]),
                    "required": .array([.string("path")]),
                 ]), isReadOnly: true, group: .files),
        ToolSpec(name: "web_search", description: "Search the web.",
                 parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object(["type": .string("string"), "description": .string("Search query")]),
                        "limit": .object(["type": .string("integer"), "description": .string("Result count")]),
                    ]),
                    "required": .array([.string("query")]),
                 ]), isReadOnly: true, group: .web),
    ]

    static let sysUser = [
        WireMessage(role: "system", content: "Be brief."),
        WireMessage(role: "user", content: "Hi"),
    ]

    static let toolTurn = [
        WireMessage(role: "user", content: "What is in notes.txt?"),
        WireMessage(role: "assistant", content: "",
                    toolCalls: [WireToolCall(id: "call_1", name: "read_file", arguments: ["path": .string("notes.txt")])]),
        WireMessage(role: "tool", content: "Buy milk", toolCallID: "call_1", name: "read_file"),
    ]

    struct Case: CustomTestStringConvertible, Sendable {
        var template: String
        var name: String
        var testDescription: String { "\(template)-\(name)" }

        func render() -> (prompt: String, usedFallback: Bool) {
            let t = JinjaPromptTests.tokens[template]!
            let builder = PromptBuilder(template: JinjaPromptTests.template(template), bosToken: t.bos, eosToken: t.eos)
            switch name {
            case "plain": return builder.render(JinjaPromptTests.sysUser, tools: nil, thinking: true)
            case "tools": return builder.render(JinjaPromptTests.sysUser, tools: JinjaPromptTests.tools, thinking: true)
            case "toolTurn": return builder.render(JinjaPromptTests.toolTurn, tools: JinjaPromptTests.tools, thinking: true)
            default: return builder.render(JinjaPromptTests.sysUser, tools: nil, thinking: false)
            }
        }
    }

    static let cases: [Case] = ["qwen3.6", "nemotron3-nano-4b", "qwen2.5-coder"].flatMap { template in
        ["plain", "tools", "toolTurn", "noThinking"].map { Case(template: template, name: $0) }
    }

    // MARK: Tests

    @Test(arguments: cases) func rendersMatchGoldens(_ item: Case) {
        let (prompt, fallback) = item.render()
        #expect(!fallback)
        #expect(prompt == Self.golden(item.template, item.name))
    }

    @Test func detectsFormats() {
        #expect(ToolFormatDetector.detect(template: Self.template("qwen3.6")) == .qwenXML)
        #expect(ToolFormatDetector.detect(template: Self.template("nemotron3-nano-4b")) == .qwenXML)
        #expect(ToolFormatDetector.detect(template: Self.template("qwen2.5-coder")) == .hermesJSON)
        #expect(ToolFormatDetector.detect(template: nil) == .generic)
        #expect(ToolFormatDetector.detect(template: "{{ messages }}") == .generic)
    }

    @Test func brokenTemplateFallsBack() {
        let (prompt, fallback) = PromptBuilder(template: "{% for %}").render(Self.sysUser, tools: nil, thinking: true)
        #expect(fallback)
        #expect(prompt == "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n")
    }

    @Test func raiseExceptionFallsBack() {
        let (_, fallback) = PromptBuilder(template: "{{ raise_exception('no') }}").render(Self.sysUser, tools: nil, thinking: true)
        #expect(fallback)
    }

    @Test func genericInjectsToolPrompt() {
        let (prompt, fallback) = PromptBuilder(template: "{{ messages }}").render(Self.sysUser, tools: Self.tools, thinking: true)
        #expect(!fallback)
        #expect(prompt.contains("<tools>"))
        #expect(prompt.contains("\"name\": \"<tool name>\""))
        #expect(prompt.contains("{\"name\":\"read_file\",\"description\":\"Read a text file.\",\"parameters\":"))
        #expect(prompt.contains("Be brief."))
    }

    @Test func genericAddsASystemMessageWhenThereIsNone() {
        let messages = Array(Self.toolTurn.prefix(1))
        let (prompt, _) = PromptBuilder(template: "{% for m in messages %}[{{ m.role }}]{{ m.content }}{% endfor %}")
            .render(messages, tools: Self.tools, thinking: true)
        #expect(prompt.hasPrefix("[system]You can call tools."))
        #expect(prompt.hasSuffix("[user]What is in notes.txt?"))
    }

    @Test func legacyPathWrapsToolMessagesAsUser() {
        // A template llama.cpp recognises as ChatML but that Jinja cannot parse takes the legacy path.
        let broken = "<|im_start|> {% for %}"
        let (prompt, fallback) = PromptBuilder(template: broken).render(Self.toolTurn, tools: Self.tools, thinking: true)
        #expect(!fallback)
        #expect(prompt.contains("<tools>"))
        #expect(prompt.contains("<|im_start|>user\n<tool_response>\nBuy milk\n</tool_response><|im_end|>"))
        #expect(prompt.contains("<tool_call>\n{\"name\": \"read_file\", \"arguments\": {\"path\":\"notes.txt\"}}\n</tool_call>"))
    }

    @Test func prefixIsStableAcrossToolSteps() throws {
        let t = Self.tokens["qwen3.6"]!
        let builder = PromptBuilder(template: Self.template("qwen3.6"), bosToken: t.bos, eosToken: t.eos)
        let head = Array(Self.sysUser)
        let later = head + [
            WireMessage(role: "assistant", content: "",
                        toolCalls: [WireToolCall(id: "call_1", name: "read_file", arguments: ["path": .string("a.txt")])]),
            WireMessage(role: "tool", content: "text", toolCallID: "call_1", name: "read_file"),
        ]
        let first = builder.renderJinja(head, tools: Self.tools, thinking: true, addGenerationPrompt: false)
        let second = builder.renderJinja(later, tools: Self.tools, thinking: true, addGenerationPrompt: true)
        let a = try #require(first)
        let b = try #require(second)
        #expect(b.hasPrefix(a))
    }

    @Test func toolFormatOfBuilder() {
        #expect(PromptBuilder(template: Self.template("qwen3.6")).toolFormat == .qwenXML)
        #expect(PromptBuilder(template: Self.template("qwen2.5-coder")).toolFormat == .hermesJSON)
        #expect(PromptBuilder(template: "{% for %}").toolFormat == .generic)
        #expect(PromptBuilder(template: nil).toolFormat == .generic)
    }
}

@Suite struct ToolFormatProbeTests {
    /// Looks like Qwen XML, but throws as soon as it sees a tool message.
    static let throwsOnToolTurn = """
        {%- for m in messages -%}{%- if m.role == 'tool' -%}{{ nope.nope() }}{%- endif -%}{{ m.content }}{%- endfor -%}
        <function= <parameter=
        """

    @Test func templateThatThrowsOnToolTurnIsGeneric() {
        let builder = PromptBuilder(template: Self.throwsOnToolTurn)
        #expect(builder.toolFormat == .qwenXML)
        let probe = builder.probe()
        #expect(!probe.usedFallback)
        #expect(probe.toolFormat == .generic)
    }

    @Test func renderUsesTheProbedFormat() {
        let builder = PromptBuilder(template: Self.throwsOnToolTurn)
        _ = builder.probe()
        #expect(builder.toolFormat == .generic)
        let sample = ToolSpec(name: "zzz_tool", description: "d", parameters: .object(["type": .string("object")]),
                              isReadOnly: true, group: .files)
        // Generic: the tools go in as text, never through the template's own tools variable.
        let sent = builder.renderJinja([WireMessage(role: "user", content: "x")], tools: [sample], thinking: true,
                                       addGenerationPrompt: true)
        #expect(sent?.contains("<tools>") == true)
    }

    @Test func templateThatRendersToolTurnKeepsItsFormat() {
        let builder = PromptBuilder(template: JinjaPromptTests.template("qwen3.6"))
        #expect(builder.probe().toolFormat == .qwenXML)
        #expect(PromptBuilder(template: JinjaPromptTests.template("qwen2.5-coder")).probe().toolFormat == .hermesJSON)
        #expect(PromptBuilder(template: nil).probe().toolFormat == .generic)
    }
}
