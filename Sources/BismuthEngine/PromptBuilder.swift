import BismuthCore
import BismuthEngineCommon
import Foundation

/// Renders chat messages into a prompt with the model's own chat template, run through Jinja. When Jinja cannot render it
/// the builder falls back to `llama_chat_apply_template`, then to ChatML. The rendering lives in `PromptRenderer`
/// (shared with the MLX engine); this wrapper adds the llama.cpp legacy path.
public struct PromptBuilder {
    private let renderer: PromptRenderer

    typealias CardPlacement = PromptRenderer.CardPlacement

    /// `template` is `llama_model_chat_template(model, nil)`. `bosToken` and `eosToken` are the vocab's token texts.
    /// `strftimeNow` replaces the template's `strftime_now`; nil uses the real clock.
    public init(template: String?, bosToken: String = "", eosToken: String = "",
                strftimeNow: (@Sendable (String) -> String)? = nil) {
        renderer = PromptRenderer(template: template, bosToken: bosToken, eosToken: eosToken, strftimeNow: strftimeNow,
                                  legacyRender: LlamaChatTemplate.apply)
    }

    /// Where the task card goes; `.ownMessage` before `probe()` runs, and on the legacy and ChatML paths.
    var cardPlacement: CardPlacement { renderer.cardPlacement }

    /// How the model writes tool calls: from its template when Jinja can parse it, else `.generic`.
    public var toolFormat: ToolFormat { renderer.toolFormat }

    func probe() -> (usedFallback: Bool, toolFormat: ToolFormat, opensThinking: Bool) { renderer.probe() }

    public func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String?)
        -> (prompt: String, usedFallback: Bool, cardSuffix: String?) {
        renderer.render(messages, tools: tools, thinking: thinking, card: card)
    }

    public func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool)
        -> (prompt: String, usedFallback: Bool) {
        renderer.render(messages, tools: tools, thinking: thinking)
    }

    func renderJinja(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, addGenerationPrompt: Bool) -> String? {
        renderer.renderJinja(messages, tools: tools, thinking: thinking, addGenerationPrompt: addGenerationPrompt)
    }

    public func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String) -> String? {
        renderer.stablePrefix(messages, tools: tools, thinking: thinking, card: card)
    }

    static func insertingMarkers(_ messages: [WireMessage], marker: String) -> [WireMessage] {
        PromptRenderer.insertingMarkers(messages, marker: marker)
    }
}
