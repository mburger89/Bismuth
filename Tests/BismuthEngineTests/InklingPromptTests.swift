import BismuthCore
@testable import BismuthEngine
import BismuthEngineCommon
import Foundation
import Testing

/// The real Inkling 2 chat template (Apache-2.0, from the GGUF of Inkling-2-Mini), rendered through Jinja.
@Suite struct InklingPromptTests {
    static var template: String { JinjaPromptTests.template("inkling2") }

    static let toolTurn = [
        WireMessage(role: "user", content: "Show me a cat."),
        WireMessage(role: "assistant", content: "",
                    toolCalls: [WireToolCall(id: "call_1", name: "web_search", arguments: ["query": .string("cat")])]),
        WireMessage(role: "tool", content: "Found 3 pages", toolCallID: "call_1", name: "web_search"),
    ]

    @Test func fixtureIsTheRealTemplate() {
        #expect(Self.template.contains("<|content_invoke_tool_json|>"))
        #expect(Self.template.contains("reasoning_effort"))
    }

    @Test func detectsTheInklingFormat() {
        #expect(ToolFormatDetector.detect(template: Self.template) == .inklingJSON)
        #expect(ToolFormatDetector.detect(template: JinjaPromptTests.template("qwen3.6")) == .qwenXML)
        #expect(ToolFormatDetector.detect(template: JinjaPromptTests.template("qwen2.5-coder")) == .hermesJSON)
        #expect(ToolFormatDetector.detect(template: "<|content_invoke_tool_json|> only") == .generic)
    }

    @Test func theAppSeesHermesJSON() {
        #expect(ToolFormat.inklingJSON.appFormat == .hermesJSON)
        #expect(ToolFormat.hermesJSON.appFormat == .hermesJSON)
        #expect(ToolFormat.qwenXML.appFormat == .qwenXML)
        #expect(ToolFormat.generic.appFormat == .generic)
    }

    @Test func storedFormatsStillDecode() throws {
        for raw in ["qwenXML", "hermesJSON", "generic", "inklingJSON"] {
            let value = try JSONDecoder().decode(ToolFormat.self, from: Data("\"\(raw)\"".utf8))
            #expect(value.rawValue == raw)
        }
    }

    @Test func rendersAToolTurnWithoutFallback() throws {
        let builder = PromptBuilder(template: Self.template, bosToken: "<|begin_of_text|>", eosToken: "<|content_model_end_sampling|>")
        let (prompt, fallback) = builder.render(Self.toolTurn, tools: JinjaPromptTests.tools, thinking: true)
        #expect(!fallback)
        #expect(prompt.contains("<|message_system|>tool_declare<|content_xml|>["))
        #expect(prompt.contains("<|message_user|><|content_text|>Show me a cat.<|end_message|>"))
        #expect(prompt.contains("<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"args\":{\"query\":\"cat\"}}<|end_message|><|content_model_end_sampling|>"))
        #expect(prompt.hasSuffix("<|message_tool|>web_search<|content_text|>Found 3 pages<|end_message|>"))
        #expect(prompt.contains("Thinking effort level: 0.9<|end_message|>"))
    }

    @Test func toolResultFindsItsNameFromTheCallID() {
        let messages = [Self.toolTurn[0], Self.toolTurn[1],
                        WireMessage(role: "tool", content: "Found", toolCallID: "call_1")]
        let builder = PromptBuilder(template: Self.template)
        let (prompt, fallback) = builder.render(messages, tools: JinjaPromptTests.tools, thinking: true)
        #expect(!fallback)
        #expect(prompt.hasSuffix("<|message_tool|>web_search<|content_text|>Found<|end_message|>"))
    }

    @Test func thinkingOffSetsEffortNone() {
        let builder = PromptBuilder(template: Self.template)
        let on = builder.render(JinjaPromptTests.sysUser, tools: nil, thinking: true)
        let off = builder.render(JinjaPromptTests.sysUser, tools: nil, thinking: false)
        #expect(!on.usedFallback && !off.usedFallback)
        #expect(on.prompt.contains("Thinking effort level: 0.9<|end_message|>"))
        #expect(off.prompt.contains("Thinking effort level: 0<|end_message|>"))
    }

    @Test func effortIsOnlySetWhenThinkingIsOff() {
        let on = PromptBuilder(template: "{{ reasoning_effort is defined }}{{ reasoning_effort }}")
            .render(JinjaPromptTests.sysUser, tools: nil, thinking: true).prompt
        let off = PromptBuilder(template: "{{ reasoning_effort is defined }}{{ reasoning_effort }}")
            .render(JinjaPromptTests.sysUser, tools: nil, thinking: false).prompt
        #expect(on == "False")
        #expect(off == "Truenone")
    }

    @Test func probeKeepsTheInklingFormat() {
        let builder = PromptBuilder(template: Self.template)
        let probe = builder.probe()
        #expect(!probe.usedFallback)
        #expect(probe.toolFormat == .inklingJSON)
        #expect(builder.toolFormat == .inklingJSON)
        #expect(!probe.opensThinking)
    }

    @Test func stablePrefixWithACardHoldsForInkling() {
        let builder = PromptBuilder(template: Self.template)
        _ = builder.probe()
        let prefix = builder.stablePrefix(Self.toolTurn, tools: JinjaPromptTests.tools, thinking: true, card: "[Task card]\nGoal: x")
        #expect(prefix != nil)
    }
}
