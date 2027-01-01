import BismuthCore
import Foundation

/// Text in a message is text. A model's control tokens are written by the chat template only, so wherever a message, tool
/// or card holds the text of one, a mark goes after its first scalar and the prompt is tokenised in pieces
/// (``PieceEncoding``). The model reads the same characters.
package struct ControlTokenGuard: Sendable {
    package struct Request: Sendable {
        package var messages: [WireMessage]
        package var tools: [ToolSpec]?
        package var card: String?
        /// The character at each cut; nil when nothing was found, and then the other fields are the input unchanged.
        package var mark: Unicode.Scalar?
    }

    /// The token texts looked for.
    package let tokens: [String]
    private let trie: Trie
    /// Private-use scalars the template or a token holds: never the mark.
    private let taken: Set<UInt32>

    /// What assistant text keeps: templates split on these.
    private static let markup: Set<[UInt8]> = Set(["<think>", "</think>", "<tool_call>", "</tool_call>"].map { Array($0.utf8) })
    private static let toolMarkers = ["<think>", "</think>", "<tool_call>", "</tool_call>", "<tool_response>", "</tool_response>"]

    /// `control`: every control and unknown token's text. `userDefined`: the other added tokens. Some vocabularies list
    /// runs of newlines or HTML tags there, so only those count that do not begin like a word and that the template (or
    /// tool calling) writes. `<|…|>` always counts: some templates put a role between the brackets.
    package init(control: [String], userDefined: [String], template: String?) {
        let written = userDefined.filter { token in
            guard let first = token.unicodeScalars.first.map(Character.init),
                  !first.isLetter, !first.isNumber, !first.isWhitespace else { return false }
            let inTemplate = template?.range(of: token, options: .literal) != nil
            let isBracketed = (token.hasPrefix("<|") && token.hasSuffix("|>")) || (token.hasPrefix("<｜") && token.hasSuffix("｜>"))
            return inTemplate || isBracketed || Self.toolMarkers.contains { $0.range(of: token, options: .literal) != nil }
        }
        let tokens = (control + written).filter { $0.unicodeScalars.dropFirst().first != nil }
        var trie = Trie()
        for token in tokens { trie.insert(Array(token.utf8), markup: Self.markup.contains(Array(token.utf8))) }
        self.tokens = tokens
        self.trie = trie
        var taken: Set<UInt32> = []
        for text in tokens + [template ?? ""] { Self.collectPrivateUse(text, into: &taken) }
        self.taken = taken
    }

    package func protect(messages: [WireMessage], tools: [ToolSpec]?, card: String?) -> Request {
        var mark: Unicode.Scalar?
        let guarded = Self.mapText(messages: messages, tools: tools, card: card) { text, scope in
            let cuts = self.cuts(text, scope: scope)
            guard !cuts.isEmpty else { return text }
            let scalar = mark ?? self.freeScalar(messages: messages, tools: tools, card: card)
            mark = scalar
            return Self.inserting(scalar, into: text, at: cuts)
        }
        guard let mark else { return Request(messages: messages, tools: tools, card: card, mark: nil) }
        return Request(messages: guarded.messages, tools: guarded.tools, card: guarded.card, mark: mark)
    }

    /// The bytes compared while scanning `text`, so a test can show the cost without a clock.
    package func scanSteps(_ text: String) -> Int {
        var steps = 0
        _ = cuts(text, scope: Scope(), steps: &steps)
        return steps
    }

    // MARK: - Scanning

    private struct Scope {
        var keepsMarkup = false
        /// An occurrence counts when it ends after this UTF-8 offset.
        var from = 0
    }

    private struct Trie: Sendable {
        struct Node: Sendable {
            var next: [UInt8: Int] = [:]
            var ends = false
            var markup = false
        }

        var nodes: [Node] = []
        var roots = [Int](repeating: -1, count: 256)

        mutating func insert(_ bytes: [UInt8], markup: Bool) {
            guard let first = bytes.first else { return }
            if roots[Int(first)] < 0 {
                roots[Int(first)] = nodes.count
                nodes.append(Node())
            }
            var at = roots[Int(first)]
            for byte in bytes.dropFirst() {
                if let next = nodes[at].next[byte] {
                    at = next
                } else {
                    nodes[at].next[byte] = nodes.count
                    at = nodes.count
                    nodes.append(Node())
                }
            }
            nodes[at].ends = true
            nodes[at].markup = markup
        }
    }

    private func cuts(_ text: String, scope: Scope) -> [Int] {
        var steps = 0
        return cuts(text, scope: scope, steps: &steps)
    }

    /// The UTF-8 offsets after the first scalar of every occurrence, overlapping ones too, in order. One walk down the
    /// trie per start, so the cost does not depend on how many tokens there are.
    private func cuts(_ text: String, scope: Scope, steps: inout Int) -> [Int] {
        guard !trie.nodes.isEmpty, scope.from < Int.max else { return [] }
        var text = text
        return text.withUTF8 { bytes in
            var found: [Int] = []
            for start in bytes.indices {
                var at = trie.roots[Int(bytes[start])]
                guard at >= 0 else { continue }
                var end = start + 1
                while true {
                    steps += 1
                    let node = trie.nodes[at]
                    if node.ends, end > scope.from, !(scope.keepsMarkup && node.markup) {
                        // A match starts on a lead byte, which says how long the first scalar is.
                        found.append(start + max(1, (~bytes[start]).leadingZeroBitCount))
                        break
                    }
                    guard end < bytes.count, let next = node.next[bytes[end]] else { break }
                    at = next
                    end += 1
                }
            }
            return found
        }
    }

    private static func inserting(_ mark: Unicode.Scalar, into text: String, at cuts: [Int]) -> String {
        var text = text
        let markBytes = Array(String(mark).utf8)
        return text.withUTF8 { bytes in
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count + cuts.count * markBytes.count)
            var done = 0
            for cut in cuts {
                out += bytes[done..<cut]
                out += markBytes
                done = cut
            }
            out += bytes[done...]
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: - The mark

    private static func collectPrivateUse(_ text: String, into set: inout Set<UInt32>) {
        for scalar in text.unicodeScalars where scalar.value >= 0xE000 { set.insert(scalar.value) }
    }

    /// The first private-use scalar that no string of the request, the template or a token holds.
    private func freeScalar(messages: [WireMessage], tools: [ToolSpec]?, card: String?) -> Unicode.Scalar {
        var used = taken
        _ = Self.mapText(messages: messages, tools: tools, card: card) { text, _ in
            Self.collectPrivateUse(text, into: &used)
            return text
        }
        for range in [0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD] as [ClosedRange<UInt32>] {
            for value in range where !used.contains(value) {
                if let scalar = Unicode.Scalar(value) { return scalar }
            }
        }
        // Unreachable: that takes a request holding all 137,468 private-use scalars.
        return "\u{E000}"
    }

    // MARK: - Where text comes from

    /// Every string of a request that reaches the template, with what may stay in it.
    private static func mapText(messages: [WireMessage], tools: [ToolSpec]?, card: String?,
                                _ change: (String, Scope) -> String) -> (messages: [WireMessage], tools: [ToolSpec]?, card: String?) {
        let all = Scope()
        func value(_ json: JSONValue) -> JSONValue {
            switch json {
            case .string(let text): .string(change(text, all))
            case .array(let items): .array(items.map { value($0) })
            case .object(let fields): .object(object(fields))
            default: json
            }
        }
        func object(_ fields: [String: JSONValue]) -> [String: JSONValue] {
            Dictionary(fields.map { (change($0.key, all), value($0.value)) }, uniquingKeysWith: { first, _ in first })
        }
        let newMessages = messages.map { original in
            var message = original
            var own = all
            if message.role == "assistant" { own.keepsMarkup = true }
            if message.role == "system" { own.from = plainStart(message) }
            message.content = change(message.content, own)
            message.reasoningContent = message.reasoningContent.map { change($0, own) }
            message.toolCalls = message.toolCalls?.map { call in
                WireToolCall(id: change(call.id, all), name: change(call.name, all), arguments: object(call.arguments))
            }
            message.toolCallID = message.toolCallID.map { change($0, all) }
            message.name = message.name.map { change($0, all) }
            return message
        }
        let newTools = tools?.map { original in
            var tool = original
            tool.name = change(tool.name, all)
            tool.description = change(tool.description, all)
            tool.parameters = value(tool.parameters)
            return tool
        }
        return (newMessages, newTools, card.map { change($0, all) })
    }

    /// Where a system message stops being the user's: nowhere without `plainTextFrom`, the start when that is not a
    /// character boundary of the content.
    private static func plainStart(_ message: WireMessage) -> Int {
        guard let offset = message.plainTextFrom else { return Int.max }
        let utf8 = message.content.utf8
        guard offset >= 0, offset <= utf8.count,
              utf8.index(utf8.startIndex, offsetBy: offset).samePosition(in: message.content) != nil else { return 0 }
        // At the very end there is nothing to cut.
        return offset == utf8.count ? Int.max : offset
    }
}
