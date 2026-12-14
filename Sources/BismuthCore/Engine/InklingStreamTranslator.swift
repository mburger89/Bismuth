import Foundation

/// Translates the raw output of Inkling 2 into the canonical stream the app's parsers read.
///
/// Inkling writes in control tokens: `<|message_model|><|content_thinking|>…<|end_message|>` for thinking,
/// `<|content_text|>` for the answer, and `<|message_model|>NAME<|content_invoke_tool_json|>{json}<|end_message|>` for a
/// call. The engine renders those tokens as text and feeds the pieces here; what comes out is `<think>…</think>`, plain
/// answer text and Hermes `<tool_call>\n{"name": …, "arguments": …}\n</tool_call>` blocks, so `ThinkingSplitter`,
/// `ToolCallParser` and `ServeOutputParser` work on it unchanged.
///
/// Markers and JSON may arrive split across pieces. Only a trailing run that could still become a marker is held back, and
/// a call is emitted the moment its JSON object is complete.
public struct InklingStreamTranslator: Sendable {
    private enum Mode {
        /// Before any marker: text passes through.
        case idle
        /// After `<|message_model|>`: the text up to the next marker is a header (the tool name).
        case header
        case thinking
        case text
        /// After `<|content_invoke_tool_json|>`: collecting the call's JSON object.
        case tool
        /// The call is emitted; anything up to the next marker (a stray brace) is dropped.
        case afterTool
    }

    private static let maxMarker = 40
    /// Markers with a meaning here.
    private static let messageModel = "message_model"
    private static let contentThinking = "content_thinking"
    private static let contentText = "content_text"
    private static let invokeTool = "content_invoke_tool_json"
    private static let endMessage = "end_message"
    private static let endSampling = "content_model_end_sampling"
    /// Other control tokens of the special-token range, dropped without a trace.
    private static let controlPrefixes = ["content_", "message_", "unused", "end_", "begin_", "endoftext"]
    /// A header longer than this, or with whitespace in it, is text and not a tool name.
    private static let headerLimit = 128

    private var mode = Mode.idle
    private var buffer = ""
    private var header = ""
    private var json = ""
    private var jsonDepth = 0
    private var jsonInString = false
    private var jsonEscaped = false
    private var emittedText = false

    public init() {}

    /// Takes the next piece of raw output; returns the translated text that is now certain (possibly empty).
    public mutating func feed(_ piece: String) -> String {
        buffer += piece
        return process(final: false)
    }

    /// The end of the stream: whatever was held back, and any call still being collected.
    public mutating func finish() -> String {
        var out = process(final: true)
        out += closeBlock(streamEnded: true)
        return out
    }

    // MARK: - Scanning

    private mutating func process(final: Bool) -> String {
        var out = ""
        while !buffer.isEmpty {
            guard let lt = buffer.firstIndex(of: "<") else {
                out += plain(buffer)
                buffer = ""
                break
            }
            if lt > buffer.startIndex {
                out += plain(String(buffer[..<lt]))
                buffer = String(buffer[lt...])
            }
            switch scanMarker() {
            case .marker(let name, let length):
                buffer = String(buffer.dropFirst(length))
                out += handle(marker: name)
            case .needMore:
                if final {
                    out += plain(buffer)
                    buffer = ""
                }
                return out
            case .notAMarker:
                out += plain("<")
                buffer = String(buffer.dropFirst())
            }
        }
        return out
    }

    private enum Scan {
        case marker(name: String, length: Int)
        case needMore
        case notAMarker
    }

    /// Looks at the buffer, which starts with `<`: a whole `<|name|>` marker, the start of one, or something else.
    private func scanMarker() -> Scan {
        var count = 1  // the "<"
        var name = ""
        var state = 0  // 0: expect "|", 1: name, 2: saw closing "|"
        for ch in buffer.dropFirst() {
            count += 1
            switch state {
            case 0:
                guard ch == "|" else { return .notAMarker }
                state = 1
            case 1:
                if ch == "|" {
                    guard !name.isEmpty else { return .notAMarker }
                    state = 2
                } else if ch.isASCII, ch.isLowercase || ch.isNumber || ch == "_" {
                    name.append(ch)
                    if count > Self.maxMarker { return .notAMarker }
                } else {
                    return .notAMarker
                }
            default:
                if ch == ">" { return Self.isControl(name) ? .marker(name: name, length: count) : .notAMarker }
                return .notAMarker
            }
        }
        // Ran out of text inside a possible marker.
        return count <= Self.maxMarker ? .needMore : .notAMarker
    }

    private static func isControl(_ name: String) -> Bool {
        controlPrefixes.contains { name.hasPrefix($0) }
    }

    // MARK: - Modes

    private mutating func handle(marker name: String) -> String {
        switch name {
        case Self.messageModel:
            let out = closeBlock(streamEnded: false)
            mode = .header
            header = ""
            return out
        case Self.contentThinking:
            var out = closeHeaderOrBlock()
            mode = .thinking
            out += "<think>"
            return out
        case Self.contentText:
            var out = closeHeaderOrBlock()
            mode = .text
            if emittedText { out += "\n\n" }
            return out
        case Self.invokeTool:
            let name = header.trimmingCharacters(in: .whitespacesAndNewlines)
            var out = ""
            if mode != .header { out += closeBlock(streamEnded: false) }
            header = name
            mode = .tool
            json = ""
            jsonDepth = 0
            jsonInString = false
            jsonEscaped = false
            return out
        case Self.endMessage, Self.endSampling:
            return closeBlock(streamEnded: false)
        default:
            return ""  // an unrecognised control token
        }
    }

    /// A content marker after `<|message_model|>` ends the header; after anything else it ends that block first.
    private mutating func closeHeaderOrBlock() -> String {
        if mode == .header {
            header = ""
            mode = .idle
            return ""
        }
        return closeBlock(streamEnded: false)
    }

    /// Ends the current block. A call whose JSON never completed is passed through for the parser to report.
    private mutating func closeBlock(streamEnded: Bool) -> String {
        defer { mode = .idle }
        switch mode {
        case .thinking:
            return streamEnded ? "" : "</think>"
        case .text:
            return ""
        case .tool:
            let raw = json.trimmingCharacters(in: .whitespacesAndNewlines)
            json = ""
            return raw.isEmpty ? "" : Self.block(raw, header: header)
        default:
            return ""
        }
    }

    /// Routes plain text (no markers in it) by mode.
    private mutating func plain(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        switch mode {
        case .idle, .text:
            emittedText = true
            return text
        case .thinking:
            return text
        case .header:
            header += text
            if header.count > Self.headerLimit || header.contains(where: { $0.isWhitespace }) {
                // Not a tool name: the model is writing plain text without a content marker.
                let shown = header
                header = ""
                mode = .text
                emittedText = true
                return shown
            }
            return ""
        case .tool:
            return collectJSON(text)
        case .afterTool:
            return ""
        }
    }

    /// Adds text to the call's JSON, and emits the call once its top-level object closes.
    private mutating func collectJSON(_ text: String) -> String {
        for ch in text {
            json.append(ch)
            if jsonInString {
                if jsonEscaped { jsonEscaped = false } else if ch == "\\" { jsonEscaped = true } else if ch == "\"" { jsonInString = false }
                continue
            }
            switch ch {
            case "\"": jsonInString = true
            case "{": jsonDepth += 1
            case "}":
                jsonDepth -= 1
                if jsonDepth == 0 {
                    // The object is complete; what follows (a stray brace, `<|end_message|>`) is not part of the call.
                    let call = Self.block(json.trimmingCharacters(in: .whitespacesAndNewlines), header: header)
                    json = ""
                    mode = .afterTool
                    return call
                }
            default: break
            }
        }
        return ""
    }

    // MARK: - The call

    /// The `<tool_call>` block for the raw JSON of one call. JSON that does not parse is passed through as it is.
    private static func block(_ raw: String, header: String) -> String {
        guard let data = firstObject(in: raw)?.data(using: .utf8), let value = JSONValue.parse(data),
              case .object(let fields) = value else {
            return "<tool_call>\n\(raw)\n</tool_call>"
        }
        let name = fields["name"]?.stringValue ?? header
        guard !name.isEmpty else { return "<tool_call>\n\(raw)\n</tool_call>" }
        let arguments: JSONValue
        if let args = fields["args"], args != .null {
            arguments = args
        } else if let args = fields["arguments"], args != .null {
            arguments = args
        } else {
            // The small model writes the arguments at the top level: whatever is left after `name` and `description`.
            var rest = fields
            for key in ["name", "description", "args", "arguments"] { rest[key] = nil }
            arguments = .object(rest)
        }
        return "<tool_call>\n{\"name\": \(ServeJSON.quote(name)), \"arguments\": \(compact(arguments))}\n</tool_call>"
    }

    /// The first balanced `{…}` of the text, which drops a stray brace after it; nil when it never balances.
    private static func firstObject(in text: String) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var started = false
        var result = ""
        for ch in text {
            if !started {
                if ch.isWhitespace { continue }
                guard ch == "{" else { return nil }
                started = true
            }
            result.append(ch)
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            if ch == "\"" { inString = true }
            else if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return result }
            }
        }
        return nil
    }

    private static func compact(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
