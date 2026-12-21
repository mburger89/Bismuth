import BismuthCore
import BismuthEngineCommon
import Foundation

/// Renders chat messages into a prompt with the model's own chat template, run through Jinja. When Jinja cannot render it
/// the builder falls back to `llama_chat_apply_template`, then to ChatML. The rendering lives in `PromptRenderer`
/// (shared with the MLX engine); this wrapper adds the llama.cpp legacy path.
public struct PromptBuilder {
    private let renderer: PromptRenderer

    /// `template` is `llama_model_chat_template(model, nil)`. `bosToken` and `eosToken` are the vocab's token texts.
    /// `strftimeNow` replaces the template's `strftime_now`; nil uses the real clock.
    public init(template: String?, bosToken: String = "", eosToken: String = "",
                strftimeNow: (@Sendable (String) -> String)? = nil) {
        renderer = PromptRenderer(template: template, bosToken: bosToken, eosToken: eosToken, strftimeNow: strftimeNow,
                                  legacyRender: LlamaChatTemplate.apply)
    }

    /// How the model writes tool calls: from its template when Jinja can parse it, else `.generic`.
    public var toolFormat: ToolFormat { renderer.toolFormat }

    func probe() -> (usedFallback: Bool, toolFormat: ToolFormat, opensThinking: Bool) { renderer.probe() }

    public func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false, card: String?)
        -> (prompt: String, usedFallback: Bool, cardSuffix: String?) {
        renderer.render(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking, card: card)
    }

    public func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool, preserveThinking: Bool = false)
        -> (prompt: String, usedFallback: Bool) {
        renderer.render(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking)
    }

    func renderJinja(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false, addGenerationPrompt: Bool) -> String? {
        renderer.renderJinja(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking,
                             addGenerationPrompt: addGenerationPrompt)
    }

    public func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false, card: String) -> String? {
        renderer.stablePrefix(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking, card: card)
    }

    static func insertingMarkers(_ messages: [WireMessage], marker: String, clipFrames: Int? = nil) -> [WireMessage] {
        PromptRenderer.insertingMarkers(messages, marker: marker, clipFrames: clipFrames)
    }
}
