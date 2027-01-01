@testable import BismuthCore
import Foundation
import Testing

@Suite struct ToolGrammarTests {
    static func spec(_ name: String) -> ToolSpec {
        ToolSpec(name: name, description: "", parameters: .object([:]), isReadOnly: true, group: .files)
    }

    @Test func grammarListsToolNames() {
        let gbnf = ToolGrammar.gbnf(for: [Self.spec("read_file"), Self.spec("web_search")])
        let nameRule = gbnf.split(separator: "\n").first { $0.hasPrefix("name ::=") }.map(String.init) ?? ""
        #expect(nameRule == "name ::= \"\\\"\" (\"read_file\" | \"web_search\") \"\\\"\"")
        #expect(gbnf.contains("\"<tool_call>\" ws \"{\" ws \"\\\"name\\\"\" ws \":\" ws name ws \",\" ws \"\\\"arguments\\\"\" ws \":\" ws object ws \"}\" ws \"</tool_call>\""))
    }

    /// ToolGrammarTriggerTests runs it in llama; here only that nothing but a call's start can follow the marker (ICU, not llama's regex).
    @Test func triggerPatternEndsAtTheOpeningOfACall() throws {
        let regex = try NSRegularExpression(pattern: ToolGrammar.triggerPattern)
        // ICU's `$` also matches before a last newline, so the match must reach the end.
        func matches(_ text: String) -> Bool {
            let whole = NSRange(text.startIndex..., in: text)
            return regex.firstMatch(in: text, range: whole).map { NSMaxRange($0.range) == whole.length } ?? false
        }
        #expect(["<tool_call>", "Sure. <tool_call>\n", "<tool_call>x <tool_call>{\"name\": \""].allSatisfy(matches))
        #expect(!["<tool_call", "<tool_call>\"", "<tool_call>\n\n", "<tool_call>{}", "<tool_call>{\"name\": \"x"].contains(where: matches))
    }

    // MARK: - The trie rule accepts what the flat rule did

    /// A tiny matcher for the subset the name rule uses: literals, groups, `|` and `?`.
    private indirect enum Node {
        case literal(String)
        case group([[Node]])
        case optional(Node)
    }

    private struct Parser {
        let chars: [Character]
        var i = 0
        init(_ text: String) { chars = Array(text) }

        mutating func alternatives() -> [[Node]] {
            var out: [[Node]] = [sequence()]
            while i < chars.count, chars[i] == "|" { i += 1; out.append(sequence()) }
            return out
        }

        mutating func sequence() -> [Node] {
            var out: [Node] = []
            while i < chars.count {
                let c = chars[i]
                if c == " " { i += 1; continue }
                if c == "|" || c == ")" { break }
                var node: Node
                if c == "(" {
                    i += 1
                    node = .group(alternatives())
                    i += 1   // the closing )
                } else {
                    i += 1   // the opening quote
                    var text = ""
                    while chars[i] != "\"" {
                        if chars[i] == "\\" { i += 1 }
                        text.append(chars[i])
                        i += 1
                    }
                    i += 1
                    node = .literal(text)
                }
                if i < chars.count, chars[i] == "?" { i += 1; node = .optional(node) }
                out.append(node)
            }
            return out
        }
    }

    private static func ends(_ nodes: [Node], _ text: [Character], from start: Int) -> Set<Int> {
        var positions: Set<Int> = [start]
        for node in nodes {
            var next: Set<Int> = []
            for p in positions {
                switch node {
                case .literal(let lit):
                    let l = Array(lit)
                    if p + l.count <= text.count, Array(text[p..<(p + l.count)]) == l { next.insert(p + l.count) }
                case .group(let alts):
                    for alt in alts { next.formUnion(ends(alt, text, from: p)) }
                case .optional(let inner):
                    next.insert(p)
                    next.formUnion(ends([inner], text, from: p))
                }
            }
            positions = next
        }
        return positions
    }

    private static func accepts(_ rule: String, _ text: String) -> Bool {
        var parser = Parser(rule)
        let alternatives = parser.alternatives()
        let chars = Array(text)
        return alternatives.contains { ends($0, chars, from: 0).contains(chars.count) }
    }

    /// What the rule was before: one quoted literal per name.
    private static func flat(_ names: [String]) -> String { names.map { "\"\\\"\($0)\\\"\"" }.joined(separator: " | ") }

    @Test func trieAcceptsExactlyTheNamesOfTheFlatRule() {
        let names = ["read_file", "read_files", "read", "web_search", "web_open", "web", "x", "tool-1", "tool_1"]
        let trie = ToolGrammar.nameRule(names), flat = Self.flat(names)
        let probes = names.map { "\"\($0)\"" } + ["\"rea\"", "\"read_\"", "\"read_filess\"", "\"web_\"", "\"\"", "read", "\"y\"",
                                                 "\"tool_\"", "\"tool-1\"x", "\"web_openx\""]
        for probe in probes {
            #expect(Self.accepts(trie, probe) == Self.accepts(flat, probe), "\(probe)")
        }
        #expect(names.allSatisfy { Self.accepts(trie, "\"\($0)\"") })
        #expect(!Self.accepts(trie, "\"rea\"") && !Self.accepts(trie, "\"web_\""))
    }

    @Test func fiveHundredNamesSharingPrefixes() {
        var names = (0..<500).map { "tool_\($0)" }
        names += ["github_create_issue", "github_create_issue_comment", "github_create_pr", "tool"]
        let trie = ToolGrammar.nameRule(names), flat = Self.flat(names)
        for name in names { #expect(Self.accepts(trie, "\"\(name)\""), "\(name)") }
        for bad in ["tool_", "tool_500", "tool_12x", "too", "github_create", "github_create_issue_", "tool_0 ", "Tool_1", ""] {
            #expect(!Self.accepts(trie, "\"\(bad)\""), "\(bad)")
            #expect(Self.accepts(flat, "\"\(bad)\"") == false)
        }
        // The trie is much smaller than the flat list, and no literal of it repeats a long shared prefix.
        #expect(trie.count < flat.count / 2)
    }

    @Test func extraNamesJoinTheGrammarOnce() {
        let gbnf = ToolGrammar.gbnf(for: [Self.spec("a_tool")], extraNames: ["a_tool", "b_tool"])
        let rule = gbnf.split(separator: "\n").first { $0.hasPrefix("name ::=") }.map { String($0.dropFirst("name ::= ".count)) } ?? ""
        #expect(Self.accepts(rule, "\"a_tool\"") && Self.accepts(rule, "\"b_tool\"") && !Self.accepts(rule, "\"c_tool\""))
    }
}

@Suite struct InklingGrammarTests {
    static func spec(_ name: String) -> ToolSpec {
        ToolSpec(name: name, description: "", parameters: .object([:]), isReadOnly: true, group: .files)
    }

    @Test func triggerIsTheInvokeToken() {
        #expect(ToolGrammar.inklingTriggerToken == "<|content_invoke_tool_json|>")
    }

    @Test func inklingGrammarForcesNameAndArgs() throws {
        let gbnf = ToolGrammar.gbnf(for: [Self.spec("read_file"), Self.spec("web_search")], format: .inklingJSON)
        let call = try #require(gbnf.split(separator: "\n").first { $0.hasPrefix("call ::=") }.map(String.init))
        let root = try #require(gbnf.split(separator: "\n").first { $0.hasPrefix("root ::=") }.map(String.init))
        #expect(root.hasPrefix("root ::= call"))
        #expect(call.hasPrefix("call ::= \"<|content_invoke_tool_json|>\" ws \"{\" ws \"\\\"name\\\"\" ws \":\" ws name ws \",\" ws \"\\\"args\\\"\" ws \":\" ws object ws \"}\" ws \"<|end_message|>\""))
        let nameRule = gbnf.split(separator: "\n").first { $0.hasPrefix("name ::=") }.map(String.init) ?? ""
        #expect(nameRule == "name ::= \"\\\"\" (\"read_file\" | \"web_search\") \"\\\"\"")
        #expect(!gbnf.contains("<tool_call>"))
    }

    @Test func hermesGrammarIsUnchangedByTheFormatParameter() {
        let tools = [Self.spec("a")]
        #expect(ToolGrammar.gbnf(for: tools, format: .hermesJSON) == ToolGrammar.gbnf(for: tools))
    }
}
