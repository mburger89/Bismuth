import Foundation

/// The GBNF grammar that constrains a JSON tool call, `<tool_call>{"name": ..., "arguments": {...}}</tool_call>`.
/// It is lazy: the engine switches it on only once the model writes `<tool_call>`, so plain replies stay unconstrained.
public enum ToolGrammar {
    /// The pattern that wakes the lazy grammar. Group 1 is the text the grammar takes over from: the marker and what the token
    /// completing it carries after it, to the end of the text. llama does not mask that token, and throws (ending the process)
    /// when the grammar can't take the rest, so only a start of the opening (`ws "{" ws "\"name\"" ws ":" ws "\""`) matches.
    public static let triggerPattern = #"(<tool_call>(?: |\n[ \t]{0,20})?(?:\{(?: |\n[ \t]{0,20})?(?:"(?:n(?:a(?:m(?:e(?:"(?: |\n[ \t]{0,20})?"#
        + #"(?::(?: |\n[ \t]{0,20})?"?)?)?)?)?)?)?)?)?)$"#

    /// Inkling 2 starts a call with this token; the lazy grammar wakes on it (a trigger token, not a text pattern).
    public static let inklingTriggerToken = "<|content_invoke_tool_json|>"

    /// The grammar for calls to `tools`: `name` is one of their names (or of `extraNames`), `object` is any JSON object.
    /// `.inklingJSON` gives Inkling's own shape: the trigger token, `{"name": ..., "args": {...}}`, `<|end_message|>`, and
    /// more calls after `<|message_model|>NAME`.
    public static func gbnf(for tools: [ToolSpec], extraNames: [String] = [], format: ToolFormat = .hermesJSON) -> String {
        var all = tools.map(\.name)
        let known = Set(all)
        all += extraNames.filter { !known.contains($0) }
        let names = nameRule(all)
        let head: String
        if format == .inklingJSON {
            head = """
            root ::= call ( "<|message_model|>" \(nameRule(all, quoted: false)) call )*
            call ::= "\(inklingTriggerToken)" ws "{" ws "\\"name\\"" ws ":" ws name ws "," ws "\\"args\\"" ws ":" ws object ws "}" ws "<|end_message|>"
            """
        } else {
            head = #"root ::= "<tool_call>" ws "{" ws "\"name\"" ws ":" ws name ws "," ws "\"arguments\"" ws ":" ws object ws "}" ws "</tool_call>""#
        }
        // The value, string and number rules follow llama.cpp's grammars/json.gbnf (MIT).
        return """
        \(head)
        name ::= \(names)
        object ::= "{" ws ( string ws ":" ws value ( ws "," ws string ws ":" ws value )* )? ws "}"
        array ::= "[" ws ( value ( ws "," ws value )* )? ws "]"
        value ::= object | array | string | number | "true" | "false" | "null"
        string ::= "\\"" ( [^"\\\\\\x7F\\x00-\\x1F] | "\\\\" ( ["\\\\bfnrt] | "u" [0-9a-fA-F]{4} ) )* "\\""
        number ::= "-"? ( [0-9] | [1-9] [0-9]{0,15} ) ( "." [0-9]+ )? ( [eE] [-+]? [0-9]+ )?
        ws ::= | " " | "\\n" [ \\t]{0,20}

        """
    }

    /// The right-hand side of the `name` rule: the quoted name, one of `names`. The names go in as a prefix trie with chains
    /// of single-child nodes joined into one literal, so after a few characters only the names that still match have a live
    /// parse stack; a flat alternation keeps one per name at every character.
    public static func nameRule(_ names: [String], quoted: Bool = true) -> String {
        guard !names.isEmpty else { return quoted ? "string" : "[^<]+" }
        let root = Trie()
        for name in Set(names).sorted() {
            var node = root
            for ch in name {
                if let next = node.children[ch] { node = next } else {
                    let next = Trie()
                    node.children[ch] = next
                    node = next
                }
            }
            node.terminal = true
        }
        return quoted ? "\"\\\"\" " + group(root) + " \"\\\"\"" : group(root)
    }

    private final class Trie {
        var children: [Character: Trie] = [:]
        var terminal = false
    }

    /// `( a | b ... )`, with `?` when a name ends here and others go on.
    private static func group(_ node: Trie) -> String {
        var alternatives: [String] = []
        for (key, first) in node.children.sorted(by: { $0.key < $1.key }) {
            var label = String(key)
            var child = first
            while child.children.count == 1, !child.terminal, let (next, after) = child.children.first {
                label.append(next)
                child = after
            }
            alternatives.append(literal(label) + (child.children.isEmpty ? "" : " " + group(child)))
        }
        return "(" + alternatives.joined(separator: " | ") + ")" + (node.terminal && !node.children.isEmpty ? "?" : "")
    }

    private static func literal(_ text: String) -> String { "\"" + escape(text) + "\"" }

    /// Escapes a name for use inside a GBNF string literal.
    private static func escape(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
