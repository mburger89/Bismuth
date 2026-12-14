import Foundation

/// A search index over MCP tool specs: BM25 over the tool's name, parameter names and description. Pure; build it once
/// per run (or per registry revision) and search it as often as needed.
public struct MCPToolIndex: Sendable {
    private static let k1 = 1.2
    private static let b = 0.75
    private static let nameWeight = 3.0
    private static let parameterWeight = 2.0
    private static let descriptionWeight = 1.0

    private static let stopWords: Set<String> = [
        "the", "be", "to", "of", "and", "a", "in", "that", "have", "i", "it", "for", "not", "on", "with",
        "he", "as", "you", "do", "at", "this", "but", "his", "by", "from", "they", "we", "say", "her", "she",
    ]

    private let specs: [ToolSpec]
    private let servers: [String]
    /// Weighted length of each tool's text.
    private let lengths: [Double]
    private let averageLength: Double
    /// term -> (tool index, weighted frequency)
    private let postings: [String: [(doc: Int, tf: Double)]]

    public init(_ specs: [ToolSpec]) {
        self.specs = specs
        servers = specs.map { ($0.origin?.server ?? "").lowercased() }
        var postings: [String: [(doc: Int, tf: Double)]] = [:]
        var lengths: [Double] = []
        lengths.reserveCapacity(specs.count)
        for (index, spec) in specs.enumerated() {
            var weighted: [String: Double] = [:]
            var length = 0.0
            func add(_ text: String, _ weight: Double) {
                for term in Self.tokens(text) {
                    weighted[term, default: 0] += weight
                    length += weight
                }
            }
            add(spec.name, Self.nameWeight)
            for name in Self.parameterNames(spec) { add(name, Self.parameterWeight) }
            add(spec.description, Self.descriptionWeight)
            for (term, tf) in weighted { postings[term, default: []].append((index, tf)) }
            lengths.append(length)
        }
        self.postings = postings
        self.lengths = lengths
        averageLength = specs.isEmpty ? 1 : max(1, lengths.reduce(0, +) / Double(specs.count))
    }

    /// The best matches for `query`, best first; ties break by name. Only tools that share a term with the query come back.
    public func search(_ query: String, server: String? = nil, limit: Int = 5) -> [ToolSpec] {
        let wanted = server?.lowercased()
        let terms = Set(Self.tokens(query))
        guard !terms.isEmpty, limit > 0 else { return [] }
        var scores: [Int: Double] = [:]
        let count = Double(specs.count)
        for term in terms {
            guard let list = postings[term] else { continue }
            let idf = log(1 + (count - Double(list.count) + 0.5) / (Double(list.count) + 0.5))
            for (doc, tf) in list {
                if let wanted, servers[doc] != wanted { continue }
                let norm = Self.k1 * (1 - Self.b + Self.b * lengths[doc] / averageLength)
                scores[doc, default: 0] += idf * tf * (Self.k1 + 1) / (tf + norm)
            }
        }
        let ranked = scores.sorted { a, b in
            a.value != b.value ? a.value > b.value : specs[a.key].name < specs[b.key].name
        }
        return ranked.prefix(limit).map { specs[$0.key] }
    }

    // MARK: - Tokens

    /// Lowercase terms: split on non-alphanumerics, `_` and camelCase; stop words dropped; a trailing `ing`, `es` or `s` stripped.
    static func tokens(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        func flush() {
            if !current.isEmpty { words.append(current) }
            current = ""
        }
        for ch in text {
            guard ch.isLetter || ch.isNumber else { flush(); previous = nil; continue }
            // camelCase boundary: a capital after a lowercase letter or digit.
            if ch.isUppercase, let previous, previous.isLowercase || previous.isNumber { flush() }
            current.append(ch)
            previous = ch
        }
        flush()
        var out: [String] = []
        for word in words {
            let lower = word.lowercased()
            if stopWords.contains(lower) { continue }
            out.append(stem(lower))
        }
        return out
    }

    private static func stem(_ word: String) -> String {
        if word.count > 5, word.hasSuffix("ing") { return String(word.dropLast(3)) }
        if word.count > 4, word.hasSuffix("es") {
            let base = word.dropLast(2)
            if base.hasSuffix("s") || base.hasSuffix("x") || base.hasSuffix("z") || base.hasSuffix("ch") || base.hasSuffix("sh") {
                return String(base)
            }
        }
        if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") { return String(word.dropLast(1)) }
        return word
    }

    private static func parameterNames(_ spec: ToolSpec) -> [String] {
        guard case .object(let root) = spec.parameters, case .object(let properties)? = root["properties"] else { return [] }
        return properties.keys.sorted()
    }

    // MARK: - Rendering

    /// What `find_tools` returns for `specs`: one block per tool, whole tools dropped from the end to fit `maxChars`.
    public static func render(_ specs: [ToolSpec], maxChars: Int = 4_800) -> String {
        var out = ""
        for spec in specs {
            let block = renderBlock(spec)
            let joined = out.isEmpty ? block : out + "\n" + block
            if joined.count > maxChars {
                // Keep the best match even when it alone is too long: its description and parameters are cut to fit.
                if out.isEmpty { out = String(block.prefix(maxChars)) }
                break
            }
            out = joined
        }
        return out
    }

    private static func renderBlock(_ spec: ToolSpec) -> String {
        let server = spec.origin?.server ?? ""
        let description = cut(collapse(spec.description), to: 300)
        var line = "\(spec.name) (\(server)): \(description)"
        line += "\n  parameters: " + compactParameters(spec.parameters)
        return line
    }

    private static func compactParameters(_ schema: JSONValue) -> String {
        var result: [String: JSONValue] = [:]
        if case .object(let root) = schema {
            if case .object(let properties)? = root["properties"] {
                var kept: [String: JSONValue] = [:]
                for (name, value) in properties {
                    guard case .object(let fields) = value else { kept[name] = .object([:]); continue }
                    var small: [String: JSONValue] = [:]
                    if let type = fields["type"] { small["type"] = type }
                    if let values = fields["enum"] { small["enum"] = values }
                    if case .string(let text)? = fields["description"] { small["description"] = .string(cut(collapse(text), to: 80)) }
                    kept[name] = .object(small)
                }
                result["properties"] = .object(kept)
            }
            if let required = root["required"] { result["required"] = required }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(JSONValue.object(result))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func cut(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "\u{2026}"
    }
}
