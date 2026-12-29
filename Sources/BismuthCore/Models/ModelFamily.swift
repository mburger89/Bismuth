import Foundation

/// The model families Bismuth knows recommended settings for. Recognised from the architecture, the names and the
/// chat template, so recommended sampling and the reasoning switches share one answer.
public enum ModelFamily: String, Sendable, Equatable, CaseIterable, Codable {
    case qwen25, qwen3, qwen35, qwen36, qwen38, qwen4, gemma2, gemma3, gemma4, gptOSS,
         deepseekR1, deepseekV3, deepseekV4, llama3, llama4, inkling2

    /// Rules are checked first to last. nil when nothing matches.
    public static func of(architecture: String?, names: [String?], template: String?) -> ModelFamily? {
        let arch = architecture.map(normalised) ?? ""
        let rawNames = names.compactMap { $0 }
        let names = rawNames.map(normalised)
        // "Llama 3", "Llama-3.1" and "Llama3" count; "Llama-30B" does not. Checked on the raw name, because
        // normalising joins "3.1" into "31" and the boundary after the 3 is lost.
        let llama3Named = rawNames.contains {
            $0.lowercased().range(of: "llama[-_. ]?3(?![0-9])", options: .regularExpression) != nil
        }
        func named(_ part: String) -> Bool { names.contains { $0.contains(part) } }

        // 1. A DeepSeek R1 distill keeps the R1 name whatever its architecture.
        if named("deepseekr1") { return .deepseekR1 }

        // 2. Architecture.
        switch arch {
        case "qwen2", "qwen2vl", "qwen25vl":
            if named("qwen25") { return .qwen25 }
        case "qwen3", "qwen3moe", "qwen3next", "qwen3vl", "qwen3vlmoe": return .qwen3
        case "qwen35", "qwen35moe":
            if named("qwen38") { return .qwen38 }
            if named("qwen36") { return .qwen36 }
            return .qwen35
        case "qwen38", "qwen38moe": return .qwen38
        case "qwen4", "qwen4exp": return .qwen4
        case "gemma2": return .gemma2
        case "gemma3", "gemma3n": return .gemma3
        case "gemma4", "gemma4v", "gemma4unified": return .gemma4
        case "gptoss": return .gptOSS
        case "deepseek2", "deepseek3", "deepseek32", "deepseekv2", "deepseekv3": return .deepseekV3
        case "deepseek4", "deepseek41", "deepseek4v", "deepseek41v": return .deepseekV4
        case "llama":
            if llama3Named { return .llama3 }
        case "llama4": return .llama4
        case "inkling2", "inkling2v": return .inkling2
        default: break
        }

        // 3. The Inkling 2 template markers (the ones ToolFormatDetector uses).
        if let template, template.contains("<|content_thinking|>"), template.contains("<|content_invoke_tool_json|>") {
            return .inkling2
        }
        return nil
    }

    /// An MLX entry is covered too: its `info.architecture` carries the config.json `model_type`.
    public static func of(_ model: ModelEntry) -> ModelFamily? {
        of(architecture: model.info?.architecture, names: [model.info?.name, model.displayName],
           template: model.info?.chatTemplate)
    }

    public var displayName: String {
        switch self {
        case .qwen25: "Qwen2.5"
        case .qwen3: "Qwen3"
        case .qwen35: "Qwen3.5"
        case .qwen36: "Qwen3.6"
        case .qwen38: "Qwen3.8"
        case .qwen4: "Qwen4"
        case .gemma2: "Gemma 2"
        case .gemma3: "Gemma 3"
        case .gemma4: "Gemma 4"
        case .gptOSS: "gpt-oss"
        case .deepseekR1: "DeepSeek R1"
        case .deepseekV3: "DeepSeek V3"
        case .deepseekV4: "DeepSeek V4"
        case .llama3: "Llama 3"
        case .llama4: "Llama 4"
        case .inkling2: "Inkling 2"
        }
    }

    /// Families whose template can keep the current turn's reasoning (`preserve_thinking`).
    public var preservesThinking: Bool { self == .qwen38 || self == .qwen4 }

    /// Lowercased, with `_ - .` and spaces removed and a trailing `text` dropped.
    static func normalised(_ text: String) -> String {
        var out = String(text.lowercased().filter { !"_-. ".contains($0) })
        if out.hasSuffix("text") { out.removeLast(4) }
        return out
    }

    public static func templateHasPreserveThinking(_ template: String?) -> Bool {
        template?.contains("preserve_thinking") ?? false
    }
}

/// Whether a model can think, judged from its chat template (the text it renders for the reply to come). It can when:
/// the template names `enable_thinking`, `reasoning_effort` or a harmony analysis channel anywhere; or `<think>` is in the
/// generation prompt (the text after the last `add_generation_prompt`, the whole template when it has none); or the family
/// is DeepSeek R1 (a distill's template only closes `</think>`); or there is no template. A `<think>` or `</think>` that
/// only shapes how past replies are rendered does not count.
public func templateCanThink(_ template: String?, family: ModelFamily? = nil) -> Bool {
    if family == .deepseekR1 { return true }
    guard let template else { return true }
    // A literal search: `contains` walks the text one character at a time, and a template is many kilobytes.
    let marks = ["enable_thinking", "reasoning_effort", "<|channel|>analysis", "\"analysis\"", "'analysis'"]
    if marks.contains(where: { template.range(of: $0, options: .literal) != nil }) { return true }
    let marker = "add_generation_prompt"
    let prompt = template.range(of: marker, options: [.backwards, .literal]).map { template[$0.upperBound...] } ?? Substring(template)
    return prompt.range(of: "<think>", options: .literal) != nil
}
