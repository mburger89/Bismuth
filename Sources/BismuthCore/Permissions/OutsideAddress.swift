import Foundation

/// Whether an address was given to the chat (by the user, a file, a page or a search) or written by the model itself.
public enum OutsideAddress {
    /// A finished `web_search`, `web_read`, `read_file` or `list_directory` call, with what it was asked.
    public struct Source: Sendable {
        public var result: String
        public var arguments: [String: JSONValue]

        public init(result: String, arguments: [String: JSONValue]) {
            self.result = result
            self.arguments = arguments
        }
    }

    /// True when the address, or its host, stands in a user message, or the address stands in a result whose own call
    /// did not ask for it (error texts and "No results for …" repeat what was passed in).
    public static func isKnown(_ url: URL, userTexts: [String], results: [Source]) -> Bool {
        guard let key = key(url), var host = url.host?.lowercased() else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        for text in userTexts where mentions(host, in: text) || addresses(in: text).contains(key) { return true }
        return results.contains { source in
            addresses(in: source.result).contains(key) && !asked(key, in: source.arguments.values)
        }
    }

    /// Scheme and host in lower case, no fragment, no trailing slash, `http` = `https`; path and query exactly. The scheme
    /// is left out of the key. nil for anything but http and https.
    static func key(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = parts.percentEncodedHost?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        var key = ""
        if let user = parts.percentEncodedUser {
            key += user + (parts.percentEncodedPassword.map { ":" + $0 } ?? "") + "@"
        }
        key += host
        if let port = parts.port, port != 80, port != 443 { key += ":\(port)" }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        key += path
        if let query = parts.percentEncodedQuery, !query.isEmpty { key += "?" + query }
        return key
    }

    /// A longer run of text without a break is not read as an address.
    static let maxToken = 8_192

    /// The keys of the http and https addresses written out in `text`.
    static func addresses(in text: String) -> Set<String> {
        var found: Set<String> = []
        for token in text.split(whereSeparator: ends) where token.count <= maxToken {
            var from = token.startIndex
            while let start = token.range(of: "http", options: .caseInsensitive, range: from..<token.endIndex) {
                from = start.upperBound
                let scheme = token[start.lowerBound...].prefix(8).lowercased()
                guard scheme.hasPrefix("http://") || scheme == "https://" else { continue }
                if let url = URL(string: String(trimmed(token[start.lowerBound...]))), let key = key(url) { found.insert(key) }
            }
        }
        return found
    }

    private static func ends(_ character: Character) -> Bool {
        character.isWhitespace || "<>\"'`|\\^{}".contains(character)
    }

    /// Without the punctuation of the sentence or Markdown around it; a closing bracket stays when it has its opening one.
    private static func trimmed(_ token: Substring) -> Substring {
        var token = token
        // Closing brackets without an opening one, counted once.
        var round = token.count(where: { $0 == ")" }) - token.count(where: { $0 == "(" })
        var square = token.count(where: { $0 == "]" }) - token.count(where: { $0 == "[" })
        while let last = token.last {
            if last == ")", round > 0 {
                round -= 1
            } else if last == "]", square > 0 {
                square -= 1
            } else if !".,;:!?*".contains(last) {
                break
            }
            token.removeLast()
        }
        return token
    }

    /// Endings of files that are also internet domains: "read setup.sh" names a file, not a site.
    private static let fileEndings: Set<String> = [
        "am", "app", "as", "bz", "cc", "gd", "md", "ml", "mm", "mov", "pl", "pm", "ps", "pub", "py", "rs", "sh", "so", "st",
        "tf", "zip"
    ]

    /// `host` as a whole name in `text`, not as a part of a longer one. A name without a dot is only a word, and one that
    /// ends like a file counts only in a written-out address.
    private static func mentions(_ host: String, in text: String) -> Bool {
        guard let dot = host.lastIndex(of: ".") else { return false }
        let looksLikeFile = fileEndings.contains(String(host[host.index(after: dot)...]))
        func isName(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "-" }
        let text = text.lowercased()
        var from = text.startIndex
        while let range = text.range(of: host, range: from..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = text[range.upperBound...].prefix(2)
            let startsName = before.map { !isName($0) && $0 != "." } ?? true
            let endsName = after.first.map { !isName($0) && !($0 == "." && after.dropFirst().first.map(isName) == true) } ?? true
            let counts = !looksLikeFile || text[..<range.lowerBound].hasSuffix("://")
            if startsName && endsName && counts { return true }
            from = range.upperBound
        }
        return false
    }

    /// The call asked for this address itself, in whatever spelling.
    private static func asked(_ key: String, in values: some Sequence<JSONValue>) -> Bool {
        values.contains { value in
            switch value {
            case .string(let text): addresses(in: text).contains(key) || text.lowercased().contains(key.lowercased())
            case .array(let items): asked(key, in: items)
            case .object(let fields): asked(key, in: fields.values)
            default: false
            }
        }
    }
}
