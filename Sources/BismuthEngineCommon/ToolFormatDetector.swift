import BismuthCore

/// Works out how a model writes tool calls from the text of its chat template.
package enum ToolFormatDetector {
    /// `.inklingJSON` for Inkling 2's control tokens, `.qwenXML` for `<function=` with `<parameter=`, `.hermesJSON` for `<tool_call>`, else `.generic`.
    package static func detect(template: String?) -> ToolFormat {
        guard let template else { return .generic }
        if template.contains("<|content_invoke_tool_json|>") && template.contains("<|content_thinking|>") { return .inklingJSON }
        if template.contains("<function=") && template.contains("<parameter=") { return .qwenXML }
        if template.contains("<tool_call>") { return .hermesJSON }
        return .generic
    }
}
