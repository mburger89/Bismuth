import Foundation

/// One piece of a model reply after tool-call parsing.
public enum ParsedPiece: Equatable, Sendable {
    case text(String)
    case call(ToolCall)
    /// A `<tool_call>` block that could not become a call. `raw` is the block as the model wrote it.
    case malformed(raw: String, reason: String)
    /// The whole reply was one JSON call written without `<tool_call>` tags (see `ToolCallParser.flush`). The text that
    /// streamed as that JSON must not stay in the reply as assistant text.
    case bareCall(ToolCall)
}

/// Finds `<tool_call>…</tool_call>` blocks in streamed visible text (after `ThinkingSplitter`) and turns them into
/// calls. Text that could still turn into an opening tag is held back, so a tag split across pieces is never shown.
/// Matching works on UTF-8 bytes: the tags are ASCII, so a cut never lands inside a multi-byte character, and each
/// feed costs O(piece), not O(text so far).
public struct ToolCallParser: Sendable {
    private static let open = Array("<tool_call>".utf8)
    private static let close = Array("</tool_call>".utf8)

    private let format: ToolFormat
    private let specs: [String: ToolSpec]
    /// When true a call to a name no spec has still becomes a call, so the app can answer it (with suggestions) instead of
    /// the reply counting as unreadable. Its arguments are not coerced: there is no schema.
    private let acceptsUnknownNames: Bool
    private var inCall = false
    /// True between a whole `<tool_call>` and its end: what streams now is held back. A tag only partly there is not a call yet.
    public var isInCall: Bool { inCall }
    /// Text mode: a trailing run that is a proper prefix of `<tool_call>`.
    private var held: [UInt8] = []
    /// Call mode: bytes after `<tool_call>` so far.
    private var body: [UInt8] = []
    private var nextID = 1
    /// Hermes-style and generic models sometimes write a call as bare or fenced JSON. While the reply could still be
    /// exactly that, a copy of its text is kept here (O(piece) per feed); the text itself still streams out at once, and
    /// `flush` checks once: if the whole reply was one call, it returns `.bareCall` so the caller retracts the streamed
    /// text. A reply that is cut off before `flush` keeps the JSON as text, like any other cut-off reply.
    private var bareViable: Bool
    private var bareStarted = false
    private var bareBuffer: [UInt8] = []
    private static let bareLimit = 16_384

    public init(format: ToolFormat, specs: [ToolSpec], acceptsUnknownNames: Bool = false) {
        self.acceptsUnknownNames = acceptsUnknownNames
        self.format = format
        self.specs = Dictionary(specs.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        bareViable = format != .qwenXML
    }

    /// Keeps the reply text while it can still be one bare JSON call. It stops being a candidate at the first
    /// character that is not whitespace, `{` or a backtick, at a `<tool_call>` block, or when it grows too long.
    private mutating func trackBare(_ text: String) {
        guard bareViable else { return }
        if !bareStarted {
            guard let first = text.utf8.first(where: { $0 != 32 && $0 != 10 && $0 != 13 && $0 != 9 }) else { return }
            guard first == UInt8(ascii: "{") || first == UInt8(ascii: "`") else { bareViable = false; return }
            bareStarted = true
        }
        bareBuffer.append(contentsOf: text.utf8)
        if bareBuffer.count > Self.bareLimit { bareViable = false; bareBuffer = [] }
    }

    /// The call, when the whole reply is exactly one JSON object (or one ```json fence around it) naming an offered tool.
    private func bareCall() -> ToolCall? {
        guard bareViable, bareStarted else { return nil }
        var text = String(decoding: bareBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            // One fence, with or without line breaks: ```json {...}``` or ```\n{...}\n```.
            guard text.hasSuffix("```"), text.count >= 6 else { return nil }
            var inner = String(text.dropFirst(3).dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.lowercased().hasPrefix("json") { inner = String(inner.dropFirst(4)) }
            text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix("{"), let value = JSONValue.parse(Data(text.utf8)), case .object = value,
              value["arguments"] != nil, case .success(let (name, arguments)) = parseJSONCall(text),
              specs[name] != nil else { return nil }
        return ToolCall(id: "call-\(nextID)", name: name, arguments: arguments)
    }

    /// Takes the next piece of reply text. Returns whatever is now certain; never an empty text piece.
    public mutating func feed(_ text: String) -> [ParsedPiece] {
        trackBare(text)
        // Fast path: nothing held, no tag start possible.
        if !inCall, held.isEmpty, !text.utf8.contains(UInt8(ascii: "<")) {
            return text.isEmpty ? [] : [.text(text)]
        }
        var out: [ParsedPiece] = []
        var rest = ArraySlice(Array(text.utf8))
        while !rest.isEmpty {
            if !inCall {
                let buf = held + rest
                held = []
                if let i = Self.find(Self.open, in: buf, from: 0) {
                    Self.emitText(buf[..<i], into: &out)
                    inCall = true
                    bareViable = false
                    bareBuffer = []
                    rest = buf[(i + Self.open.count)...]
                } else {
                    var keep = 0
                    for k in stride(from: min(Self.open.count - 1, buf.count), through: 1, by: -1)
                    where buf.suffix(k).elementsEqual(Self.open.prefix(k)) {
                        keep = k
                        break
                    }
                    held = Array(buf.suffix(keep))
                    Self.emitText(buf[..<(buf.count - keep)], into: &out)
                    rest = []
                }
            } else {
                let old = body.count
                body.append(contentsOf: rest)
                if let i = Self.find(Self.close, in: body, from: max(0, old - (Self.close.count - 1))) {
                    let block = body[..<i]
                    rest = ArraySlice(Array(body[(i + Self.close.count)...]))
                    out.append(parse(block))
                    body = []
                    inCall = false
                } else {
                    rest = []
                }
            }
        }
        return out
    }

    /// Ends the reply: held-back text comes out as text, an unclosed call as malformed.
    public mutating func flush() -> [ParsedPiece] {
        var out: [ParsedPiece] = []
        defer { bareViable = false; bareBuffer = [] }
        if !inCall, let call = bareCall() { return [.bareCall(call)] }
        if inCall {
            let raw = "<tool_call>" + String(decoding: body, as: UTF8.self)
            out.append(.malformed(raw: raw, reason: "unfinished tool call"))
        } else {
            Self.emitText(held[...], into: &out)
        }
        inCall = false
        held = []
        body = []
        return out
    }

    // MARK: Scanning

    private static func emitText(_ bytes: ArraySlice<UInt8>, into out: inout [ParsedPiece]) {
        if !bytes.isEmpty { out.append(.text(String(decoding: bytes, as: UTF8.self))) }
    }

    /// Index of the first occurrence of `needle` in `hay` at or after `from`.
    private static func find(_ needle: [UInt8], in hay: some RandomAccessCollection<UInt8>,
                             from: Int) -> Int? {
        let n = needle.count, h = hay.count
        guard h >= n, from <= h - n else { return nil }
        let base = hay.startIndex
        var i = from
        while i <= h - n {
            let start = hay.index(base, offsetBy: i)
            if hay[start] == needle[0] {
                var j = 1
                while j < n, hay[hay.index(start, offsetBy: j)] == needle[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: Parsing a complete block

    private mutating func parse(_ block: ArraySlice<UInt8>) -> ParsedPiece {
        let inner = String(decoding: block, as: UTF8.self)
        let raw = "<tool_call>" + inner + "</tool_call>"
        let result: Result<(String, [String: JSONValue]), ParseFailure>
        switch format {
        case .qwenXML: result = parseQwen(inner)
        case .hermesJSON, .generic, .inklingJSON: result = parseJSONCall(inner)
        }
        switch result {
        case .failure(let f):
            return .malformed(raw: raw, reason: f.reason)
        case .success(let (name, arguments)):
            let call = ToolCall(id: "call-\(nextID)", name: name, arguments: arguments)
            nextID += 1
            return .call(call)
        }
    }

    private struct ParseFailure: Error { var reason: String }

    private func parseJSONCall(_ inner: String) -> Result<(String, [String: JSONValue]), ParseFailure> {
        guard let value = JSONValue.parse(Data(inner.utf8)), case .object = value else {
            return .failure(ParseFailure(reason: "tool call is not a JSON object"))
        }
        guard let name = value["name"]?.stringValue else {
            return .failure(ParseFailure(reason: "tool call has no name"))
        }
        guard specs[name] != nil || acceptsUnknownNames else { return .failure(ParseFailure(reason: "no tool named \(name)")) }
        switch value["arguments"] {
        case nil, .null?:
            return .success((name, [:]))
        case .object(let o)?:
            return .success((name, o))
        case .string(let s)?:
            guard let parsed = JSONValue.parse(Data(s.utf8)), let o = parsed.objectValue else {
                return .failure(ParseFailure(reason: "arguments is not a JSON object"))
            }
            return .success((name, o))
        default:
            return .failure(ParseFailure(reason: "arguments is not a JSON object"))
        }
    }

    private func parseQwen(_ inner: String) -> Result<(String, [String: JSONValue]), ParseFailure> {
        guard let fn = inner.range(of: "<function="),
              let nameEnd = inner.range(of: ">", range: fn.upperBound..<inner.endIndex) else {
            return .failure(ParseFailure(reason: "no <function=NAME> in tool call"))
        }
        let name = inner[fn.upperBound..<nameEnd.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = specs[name]
        guard spec != nil || acceptsUnknownNames else { return .failure(ParseFailure(reason: "no tool named \(name)")) }
        let properties = spec?.parameters["properties"]
        var arguments: [String: JSONValue] = [:]
        var cursor = nameEnd.upperBound
        while let p = inner.range(of: "<parameter=", range: cursor..<inner.endIndex) {
            guard let pEnd = inner.range(of: ">", range: p.upperBound..<inner.endIndex),
                  let vEnd = inner.range(of: "</parameter>", range: pEnd.upperBound..<inner.endIndex) else {
                return .failure(ParseFailure(reason: "unterminated parameter"))
            }
            let key = inner[p.upperBound..<pEnd.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = String(inner[pEnd.upperBound..<vEnd.lowerBound])
            let type = properties?[key]?["type"]?.stringValue ?? "string"
            // `task_update`'s plan is the one array that may be plain text; the tool reads it line by line.
            let isTextPlan = name == TaskUpdate.spec.name && key == TaskUpdate.planParameter
            switch Self.coerce(raw, type: type, textIfNotJSON: isTextPlan) {
            case .success(let v): arguments[key] = v
            case .failure(let f): return .failure(ParseFailure(reason: "parameter \(key): \(f.reason)"))
            }
            cursor = vEnd.upperBound
        }
        return .success((name, arguments))
    }

    /// Turns a parameter's text into a value of the schema type. Strings lose one leading and one trailing newline.
    private static func coerce(_ raw: String, type: String, textIfNotJSON: Bool = false) -> Result<JSONValue, ParseFailure> {
        var text = Substring(raw)
        if text.first == "\n" { text = text.dropFirst() }
        if text.last == "\n" { text = text.dropLast() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "integer":
            if let i = Int(trimmed) { return .success(.number(Double(i))) }
            if let d = Double(trimmed), d == d.rounded(), d.isFinite { return .success(.number(d)) }
            return .failure(ParseFailure(reason: "not an integer"))
        case "number":
            if let d = Double(trimmed), d.isFinite { return .success(.number(d)) }
            return .failure(ParseFailure(reason: "not a number"))
        case "boolean":
            switch trimmed.lowercased() {
            case "true": return .success(.bool(true))
            case "false": return .success(.bool(false))
            default: return .failure(ParseFailure(reason: "not a boolean"))
            }
        case "object":
            if let v = JSONValue.parse(Data(trimmed.utf8)), case .object = v { return .success(v) }
            return .failure(ParseFailure(reason: "not a JSON object"))
        case "array":
            if let v = JSONValue.parse(Data(trimmed.utf8)), case .array = v { return .success(v) }
            if textIfNotJSON { return .success(.string(String(text))) }
            return .failure(ParseFailure(reason: "not a JSON array"))
        default:
            return .success(.string(String(text)))
        }
    }
}
