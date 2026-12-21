import Foundation
import Testing
@testable import BismuthCore

@Suite struct ModelFamilyTests {
    private func family(_ arch: String?, _ names: [String?] = [], template: String? = nil) -> ModelFamily? {
        ModelFamily.of(architecture: arch, names: names, template: template)
    }

    @Test func normalisation() {
        #expect(ModelFamily.normalised("qwen3_5_moe") == "qwen35moe")
        #expect(ModelFamily.normalised("gemma3_text") == "gemma3")
        #expect(ModelFamily.normalised("gpt-oss") == "gptoss")
        #expect(ModelFamily.normalised("gpt_oss") == "gptoss")
        #expect(ModelFamily.normalised("Qwen3.6-35B-A3B") == "qwen3635ba3b")
    }

    @Test func qwen36ByName() {
        #expect(family("qwen35moe", ["Qwen3.6-35B-A3B"]) == .qwen36)
        #expect(family("qwen35moe", ["Qwen3.8-27B"]) == .qwen38)
        #expect(family("qwen35moe", ["model"]) == .qwen35)
        #expect(family("qwen35", [nil]) == .qwen35)
    }

    @Test func qwen38MLX() {
        #expect(family("qwen3_8_moe") == .qwen38)
        #expect(family("qwen3_8") == .qwen38)
    }

    @Test func qwen4Archs() {
        #expect(family("qwen4") == .qwen4)
        #expect(family("qwen4exp") == .qwen4)
    }

    @Test func qwen3Variants() {
        for arch in ["qwen3", "qwen3moe", "qwen3next", "qwen3vl", "qwen3vlmoe"] {
            #expect(family(arch) == .qwen3)
        }
    }

    @Test func qwen25NeedsItsName() {
        #expect(family("qwen2", ["Qwen2.5-7B-Instruct"]) == .qwen25)
        #expect(family("qwen2vl", ["Qwen2.5-VL-7B"]) == .qwen25)
        #expect(family("qwen2", ["QwQ-32B"]) == nil)
    }

    @Test func gemmaVersions() {
        #expect(family("gemma2") == .gemma2)
        #expect(family("gemma3n") == .gemma3)
        #expect(family("gemma3_text") == .gemma3)
        #expect(family("gemma4v") == .gemma4)
        #expect(family("gemma4_unified") == .gemma4)
    }

    @Test func gptOSSBothSpellings() {
        #expect(family("gpt-oss") == .gptOSS)
        #expect(family("gpt_oss") == .gptOSS)
    }

    @Test func deepseekR1DistillByName() {
        #expect(family("llama", ["DeepSeek-R1-Distill-Llama-8B"]) == .deepseekR1)
        #expect(family("qwen2", ["DeepSeek-R1-Distill-Qwen-7B"]) == .deepseekR1)
    }

    @Test func deepseekArchs() {
        #expect(family("deepseek2") == .deepseekV3)
        #expect(family("deepseek41") == .deepseekV4)
        #expect(family("deepseek3") == .deepseekV3)
        #expect(family("deepseek4v") == .deepseekV4)
    }

    @Test func llama3NeedsItsName() {
        #expect(family("llama", ["Meta-Llama-3.1-8B-Instruct"]) == .llama3)
        #expect(family("llama", ["Mistral-Nemo"]) == nil)
        #expect(family("llama4") == .llama4)
    }

    @Test func inklingByTemplate() {
        let template = "{{ '<|content_thinking|>' }} {{ '<|content_invoke_tool_json|>' }}"
        #expect(family("llama", [], template: template) == .inkling2)
        #expect(family("llama", [], template: "<|content_thinking|> only") == nil)
        #expect(family("inkling2") == .inkling2)
        #expect(family("inkling2v") == .inkling2)
    }

    @Test func unknownIsNil() {
        #expect(family("phi3") == nil)
        #expect(family(nil) == nil)
        #expect(family("") == nil)
    }

    @Test func displayNames() {
        let expected: [ModelFamily: String] = [
            .qwen25: "Qwen2.5", .qwen3: "Qwen3", .qwen35: "Qwen3.5", .qwen36: "Qwen3.6", .qwen38: "Qwen3.8",
            .qwen4: "Qwen4", .gemma2: "Gemma 2", .gemma3: "Gemma 3", .gemma4: "Gemma 4", .gptOSS: "gpt-oss",
            .deepseekR1: "DeepSeek R1", .deepseekV3: "DeepSeek V3", .deepseekV4: "DeepSeek V4",
            .llama3: "Llama 3", .llama4: "Llama 4", .inkling2: "Inkling 2",
        ]
        #expect(expected.count == 16)
        for f in ModelFamily.allCases { #expect(f.displayName == expected[f]) }
    }

    @Test func preserveFamilies() {
        #expect(Set(ModelFamily.allCases.filter(\.preservesThinking)) == [.qwen38, .qwen4])
    }

    @Test func templateMarker() {
        #expect(ModelFamily.templateHasPreserveThinking("{% if preserve_thinking %}"))
        #expect(!ModelFamily.templateHasPreserveThinking("plain"))
        #expect(!ModelFamily.templateHasPreserveThinking(nil))
    }

    @Test func ofEntryUsesDisplayName() {
        let info = GGUFInfo(architecture: "qwen35moe", name: nil, blockCount: 1, contextLength: 1,
                            embeddingLength: 1, headCount: 1, headCountKV: [1], fileSize: 1)
        let entry = ModelEntry(id: "m", displayName: "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", source: .folder,
                               fileURL: URL(fileURLWithPath: "/nonexistent/m.gguf"), info: info)
        #expect(ModelFamily.of(entry) == .qwen36)
    }

    @Test func llama3IsAWholeNumber() {
        #expect(family("llama", ["Llama-30B"]) == nil)
        #expect(family("llama", ["llama-3.1-8b"]) == .llama3)
        #expect(family("llama", ["Meta-Llama-3-8B-Instruct"]) == .llama3)
        #expect(family("llama", ["Llama3.2-3B"]) == .llama3)
    }

    @Test func realWorldNames() {
        #expect(family("qwen35moe", ["unsloth/Qwen3.6-35B-A3B-GGUF"]) == .qwen36)
        #expect(family("qwen35moe", ["Qwen3.6-35B-A3B-UD-Q4_K_M"]) == .qwen36)
        #expect(family("qwen35moe", ["Qwen3.50"]) == .qwen35)
        #expect(family("qwen3-5") == .qwen35)
        #expect(family("qwen3_5") == .qwen35)
    }

    @Test func mlxEntryUsesModelType() {
        let info = GGUFInfo(architecture: "qwen3_5_moe", name: nil, blockCount: 1, contextLength: 1,
                            embeddingLength: 1, headCount: 1, headCountKV: [1], fileSize: 1)
        let entry = ModelEntry(id: "m", displayName: "Qwen3.6-35B-A3B-4bit", source: .folder,
                               fileURL: URL(fileURLWithPath: "/nonexistent/m"), info: info, format: .mlx)
        #expect(ModelFamily.of(entry) == .qwen36)
    }
}

@Suite struct TemplateCanThinkTests {
    /// The part of Qwen's chat templates that renders past replies.
    private static let history = """
    {%- for message in messages %}{%- if message.role == "assistant" %}
    {%- set content = message.content.split('</think>')[-1].lstrip('\\n') %}
    {%- set reasoning_content = message.content.split('</think>')[0].split('<think>')[-1] %}
    {{- '<|im_start|>assistant\\n<think>\\n' + reasoning_content + '\\n</think>\\n\\n' + content }}
    {%- endif %}{%- endfor %}
    """

    private func generation(_ prompt: String) -> String {
        Self.history + "\n{%- if add_generation_prompt %}\n    {{- '\(prompt)' }}\n{%- endif %}"
    }

    @Test func instruct2507HistoryOnlyThinkTagCannotThink() {
        #expect(!templateCanThink(generation("<|im_start|>assistant\\n")))
    }

    @Test func coderHasNoThinking() {
        let coder = "{%- for m in messages %}{{ '<|im_start|>' + m.role + '\\n' + m.content + '<|im_end|>\\n' }}{%- endfor %}"
            + "{%- if add_generation_prompt %}{{- '<|im_start|>assistant\\n' }}{%- endif %}"
        #expect(!templateCanThink(coder))
    }

    @Test func hybridAndThinking2507CanThink() {
        #expect(templateCanThink(Self.history + "{%- if enable_thinking is defined and enable_thinking is false %}{%- endif %}"))
        #expect(templateCanThink(generation("<|im_start|>assistant\\n<think>\\n")))
        let shipped = try? String(contentsOfFile: #filePath.replacingOccurrences(
            of: "BismuthCoreTests/Models/ModelFamilyTests.swift", with: "BismuthEngineTests/Fixtures/templates/qwen3.6.jinja"),
                                  encoding: .utf8)
        if let shipped { #expect(templateCanThink(shipped)) }
    }

    @Test func r1DistillClosesOnlyThroughTheFamily() {
        let distill = "{%- if add_generation_prompt %}{{ '<｜Assistant｜>' }}{%- endif %}{{ content.split('</think>')[-1] }}"
        #expect(!templateCanThink(distill))
        #expect(templateCanThink(distill, family: .deepseekR1))
    }

    @Test func harmonyAndEffortCanThink() {
        #expect(templateCanThink("<|start|>assistant<|channel|>analysis<|message|>"))
        #expect(templateCanThink("{{ reasoning_effort }}"))
        #expect(templateCanThink("{% if channel == \"analysis\" %}x{% endif %}"))
    }

    @Test func gemma3AndLlama3DoNot() {
        #expect(!templateCanThink("{{ bos_token }}{% for m in messages %}<start_of_turn>{{ m.role }}\n{{ m.content }}<end_of_turn>\n{% endfor %}{% if add_generation_prompt %}<start_of_turn>model\n{% endif %}"))
        #expect(!templateCanThink("{{- '<|start_header_id|>assistant<|end_header_id|>\n\n' }}{% if add_generation_prompt %}{{ '<|start_header_id|>assistant<|end_header_id|>\n\n' }}{% endif %}"))
        #expect(!templateCanThink(""))
    }

    @Test func nilTemplateKeepsToday() {
        #expect(templateCanThink(nil))
    }
}
