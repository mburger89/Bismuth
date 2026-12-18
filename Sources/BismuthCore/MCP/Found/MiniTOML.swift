import Foundation

/// A small TOML subset reader for Codex's `config.toml`. Values are `String`, `Int`, `Bool`, `[Any]`,
/// `[String: Any]`. Dates, floats and array-of-tables throw `.unsupported`; bad syntax throws `.malformed`.
public enum MiniTOML {
    public enum Error: Swift.Error, Equatable {
        case unsupported(line: Int)
        case malformed(line: Int)
    }

    public static func parse(_ text: String) throws -> [String: Any] {
        var parser = Parser(Array(text.unicodeScalars))
        return try parser.document()
    }

    private struct Parser {
        let s: [Unicode.Scalar]
        var pos = 0
        init(_ scalars: [Unicode.Scalar]) { s = scalars }

        var line: Int { 1 + s[0..<min(pos, s.count)].reduce(0) { $0 + ($1 == "\n" ? 1 : 0) } }
        func malformed() -> Error { .malformed(line: line) }
        func unsupported() -> Error { .unsupported(line: line) }
        var peek: Unicode.Scalar? { pos < s.count ? s[pos] : nil }
        func peek(_ offset: Int) -> Unicode.Scalar? { pos + offset < s.count ? s[pos + offset] : nil }

        mutating func skipSpaces() {
            while let c = peek, c == " " || c == "\t" { pos += 1 }
        }
        mutating func skipComment() {
            if peek == "#" { while let c = peek, c != "\n" { pos += 1 } }
        }
        /// Whitespace, newlines and comments (used between statements and inside arrays).
        mutating func skipBlank() {
            while let c = peek {
                if c == " " || c == "\t" || c == "\n" || c == "\r" { pos += 1 } else if c == "#" { skipComment() } else { break }
            }
        }

        mutating func document() throws -> [String: Any] {
            var root: [String: Any] = [:]
            var current: [String] = []
            while true {
                skipBlank()
                guard let c = peek else { return root }
                if c == "[" {
                    if peek(1) == "[" { throw unsupported() }
                    pos += 1
                    let path = try keyPath(until: "]")
                    guard peek == "]" else { throw malformed() }
                    pos += 1
                    try endOfStatement()
                    try ensureTable(&root, path[...])
                    current = path
                } else {
                    let path = try keyPath(until: "=")
                    guard peek == "=" else { throw malformed() }
                    pos += 1
                    skipSpaces()
                    let value = try parseValue(depth: 0)
                    try endOfStatement()
                    try set(&root, (current + path)[...], value)
                }
            }
        }

        mutating func endOfStatement() throws {
            skipSpaces()
            skipComment()
            if peek == "\r" { pos += 1 }
            guard peek == nil || peek == "\n" else { throw malformed() }
        }

        /// Dotted key: bare or quoted parts separated by `.`, ending before `terminator`.
        mutating func keyPath(until terminator: Unicode.Scalar) throws -> [String] {
            var parts: [String] = []
            while true {
                skipSpaces()
                guard let c = peek else { throw malformed() }
                if c == "\"" {
                    parts.append(try basicString())
                } else if c == "'" {
                    parts.append(try literalString())
                } else {
                    let start = pos
                    while let d = peek, d.isBareKey { pos += 1 }
                    guard pos > start else { throw malformed() }
                    parts.append(String(String.UnicodeScalarView(s[start..<pos])))
                }
                skipSpaces()
                // Cap the part count: set/ensureTable recurse once per part.
                if parts.count > 64 { throw malformed() }
                if peek == "." { pos += 1; continue }
                if peek == terminator { return parts }
                throw malformed()
            }
        }

        func set(_ dict: inout [String: Any], _ path: ArraySlice<String>, _ value: Any) throws {
            guard let key = path.first else { throw malformed() }
            if path.count == 1 {
                if dict[key] != nil { throw malformed() }
                dict[key] = value
                return
            }
            var child = (dict[key] as? [String: Any]) ?? [:]
            if dict[key] != nil, !(dict[key] is [String: Any]) { throw malformed() }
            dict[key] = nil
            try set(&child, path.dropFirst(), value)
            dict[key] = child
        }

        func ensureTable(_ dict: inout [String: Any], _ path: ArraySlice<String>) throws {
            guard let key = path.first else { return }
            if dict[key] != nil, !(dict[key] is [String: Any]) { throw malformed() }
            var child = (dict[key] as? [String: Any]) ?? [:]
            dict[key] = nil
            try ensureTable(&child, path.dropFirst())
            dict[key] = child
        }

        mutating func parseValue(depth: Int) throws -> Any {
            guard depth < 64 else { throw malformed() }
            guard let c = peek else { throw malformed() }
            switch c {
            case "\"":
                if peek(1) == "\"", peek(2) == "\"" { return try multilineBasic() }
                return try basicString()
            case "'":
                if peek(1) == "'", peek(2) == "'" { return try multilineLiteral() }
                return try literalString()
            case "[": return try array(depth: depth)
            case "{": return try inlineTable(depth: depth)
            default: return try scalarToken()
            }
        }

        mutating func scalarToken() throws -> Any {
            let start = pos
            while let c = peek, !(c == "," || c == "]" || c == "}" || c == "#" || c == " " || c == "\t" || c == "\n" || c == "\r") { pos += 1 }
            let token = String(String.UnicodeScalarView(s[start..<pos]))
            if token == "true" { return true }
            if token == "false" { return false }
            if let n = Int(token) { return n }
            if let f = token.unicodeScalars.first, f.properties.numericType != nil || f == "+" || f == "-" || f == "." {
                throw unsupported()
            }
            if token == "inf" || token == "nan" { throw unsupported() }
            throw malformed()
        }

        mutating func array(depth: Int) throws -> [Any] {
            pos += 1
            var items: [Any] = []
            while true {
                skipBlank()
                guard let c = peek else { throw malformed() }
                if c == "]" { pos += 1; return items }
                items.append(try parseValue(depth: depth + 1))
                skipBlank()
                if peek == "," { pos += 1; continue }
                guard peek == "]" else { throw malformed() }
            }
        }

        mutating func inlineTable(depth: Int) throws -> [String: Any] {
            pos += 1
            var table: [String: Any] = [:]
            skipSpaces()
            if peek == "}" { pos += 1; return table }
            while true {
                let path = try keyPath(until: "=")
                pos += 1 // '='
                skipSpaces()
                let value = try parseValue(depth: depth + 1)
                try set(&table, path[...], value)
                skipSpaces()
                if peek == "," { pos += 1; continue }
                guard peek == "}" else { throw malformed() }
                pos += 1
                return table
            }
        }

        mutating func literalString() throws -> String {
            pos += 1
            let start = pos
            while let c = peek, c != "'" {
                if c == "\n" { throw malformed() }
                pos += 1
            }
            guard peek == "'" else { throw malformed() }
            defer { pos += 1 }
            return String(String.UnicodeScalarView(s[start..<pos]))
        }

        mutating func multilineLiteral() throws -> String {
            pos += 3
            if peek == "\r", peek(1) == "\n" { pos += 2 } else if peek == "\n" { pos += 1 }
            let start = pos
            while pos < s.count {
                if s[pos] == "'", peek(1) == "'", peek(2) == "'" {
                    let out = String(String.UnicodeScalarView(s[start..<pos]))
                    pos += 3
                    return out
                }
                pos += 1
            }
            throw malformed()
        }

        mutating func basicString() throws -> String {
            pos += 1
            var out = String.UnicodeScalarView()
            while let c = peek {
                if c == "\"" { pos += 1; return String(out) }
                if c == "\n" { throw malformed() }
                if c == "\\" { try escape(into: &out) } else { out.append(c); pos += 1 }
            }
            throw malformed()
        }

        mutating func multilineBasic() throws -> String {
            pos += 3
            if peek == "\r", peek(1) == "\n" { pos += 2 } else if peek == "\n" { pos += 1 }
            var out = String.UnicodeScalarView()
            while let c = peek {
                if c == "\"", peek(1) == "\"", peek(2) == "\"" { pos += 3; return String(out) }
                if c == "\\" {
                    // Line-ending backslash trims the newline and following whitespace.
                    var look = pos + 1
                    while look < s.count, s[look] == " " || s[look] == "\t" || s[look] == "\r" { look += 1 }
                    if look < s.count, s[look] == "\n" {
                        pos = look
                        while let d = peek, d == " " || d == "\t" || d == "\n" || d == "\r" { pos += 1 }
                        continue
                    }
                    try escape(into: &out)
                } else {
                    out.append(c)
                    pos += 1
                }
            }
            throw malformed()
        }

        mutating func escape(into out: inout String.UnicodeScalarView) throws {
            pos += 1 // backslash
            guard let e = peek else { throw malformed() }
            pos += 1
            switch e {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "b": out.append("\u{8}")
            case "f": out.append("\u{c}")
            case "\"": out.append("\"")
            case "\\": out.append("\\")
            case "u", "U":
                let count = e == "u" ? 4 : 8
                guard pos + count <= s.count else { throw malformed() }
                let hex = String(String.UnicodeScalarView(s[pos..<pos + count]))
                guard let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) else { throw malformed() }
                out.append(scalar)
                pos += count
            default: throw malformed()
            }
        }
    }
}

private extension Unicode.Scalar {
    var isBareKey: Bool {
        (self >= "a" && self <= "z") || (self >= "A" && self <= "Z") || (self >= "0" && self <= "9") || self == "_" || self == "-"
    }
}
