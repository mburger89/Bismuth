import Foundation

/// Finds a call of the model standing word for word in something the chat read, in any form a reply could start it from.
/// Calls are compared, not text: the same name and equal arguments, so spacing and argument order don't matter.
/// Text that goes over a bound counts as a match, so it asks.
public enum QuotedCall {
    /// How many blocks, and how many JSON calls of the tool, one result may hold.
    static let maxPerResult = 64
    /// How long one JSON object naming the tool may be.
    private static let maxObject = 65_536
    private static let open = "<tool_call>"
    private static let close = "</tool_call>"
    private static let inklingMarker = "<|content_invoke_tool_json|>"

    public static func matches(_ call: ToolCall, in results: [String], spec: ToolSpec) -> Bool {
        results.contains { matches(call, calls(named: call.name, in: $0, spec: spec)) }
    }

    static func matches(_ call: ToolCall, _ quoted: [ToolCall]?) -> Bool {
        quoted.map { $0.contains { $0.arguments == call.arguments } } ?? true
    }

    /// The calls of the tool `name` that a reply repeating `result` could make; nil when a bound was exceeded.
    static func calls(named name: String, in result: String, spec: ToolSpec) -> [ToolCall]? {
        var texts = [result]
        if result.contains(inklingMarker) {
            var translator = InklingStreamTranslator()
            let translated = translator.feed(result)
            texts.append(translated + translator.finish())
        }
        var found: [ToolCall] = []
        for text in texts {
            guard let blocks = blocks(in: text), let objects = objects(named: name, in: text, spec: spec) else { return nil }
            found += blocks.flatMap { parse(open + $0 + close, name: name, spec: spec) }
            // Read through as one reply too: a block there runs from the first opening tag.
            if !blocks.isEmpty { found += parse(text, name: name, spec: spec) }
            found += objects
        }
        return found
    }

    /// The inside of each closed block, from the nearest opening tag.
    private static func blocks(in text: String) -> [String]? {
        var blocks: [String] = []
        var rest = text[...]
        while let end = rest.range(of: close) {
            if let start = rest[..<end.lowerBound].range(of: open, options: .backwards) {
                guard blocks.count < maxPerResult else { return nil }
                blocks.append(String(rest[start.upperBound..<end.lowerBound]))
            }
            rest = rest[end.upperBound...]
        }
        return blocks
    }

    /// The calls a reply of this text makes, with the tool's types and as plain strings (a call to a tool that was not sent
    /// keeps its strings). Fed a block at a time, so the parser never copies the rest again and again.
    private static func parse(_ text: String, name: String, spec: ToolSpec) -> [ToolCall] {
        let format: ToolFormat = text.contains("<function=") ? .qwenXML : .hermesJSON
        var pieces = text.components(separatedBy: close)
        let last = pieces.removeLast()
        pieces = pieces.map { $0 + close } + [last]
        var calls: [ToolCall] = []
        for specs in [[spec], []] {
            var parser = ToolCallParser(format: format, specs: specs, acceptsUnknownNames: true)
            for piece in pieces.flatMap({ parser.feed($0) }) + parser.flush() {
                switch piece {
                case .call(let call), .bareCall(let call):
                    if call.name == name { calls.append(call) }
                default: break
                }
            }
        }
        return calls
    }

    /// The calls written as JSON objects anywhere in the text: the model can repeat one as its whole reply. Every `{` that
    /// can open an object is tried, so nothing in front of it can hide it; the bytes looked at are bounded.
    private static func objects(named name: String, in text: String, spec: ToolSpec) -> [ToolCall]? {
        // `\u` can spell either word.
        guard text.contains("\"name\"") || text.contains("\\u") else { return [] }
        let bytes = Array(text.utf8)
        var budget = 8 * bytes.count + 2_000_000
        var calls: [ToolCall] = []
        var count = 0
        for start in bytes.indices where bytes[start] == UInt8(ascii: "{") && opensObject(bytes, after: start) {
            var depth = 0
            var inString = false
            var escaped = false
            var end = start
            while end < bytes.count {
                let byte = bytes[end]
                budget -= 1
                if budget < 0 { return nil }
                if end - start >= maxObject {
                    if String(decoding: bytes[start..<end], as: UTF8.self).contains("\"\(name)\"") { return nil }
                    break
                }
                if inString {
                    // A string holds no raw line break: this is not JSON.
                    if byte < 0x20 { break }
                    if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true }
                    else if byte == UInt8(ascii: "\"") { inString = false }
                } else if byte == UInt8(ascii: "\"") {
                    inString = true
                } else if byte == UInt8(ascii: "{") {
                    depth += 1
                } else if byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        let found = call(String(decoding: bytes[start...end], as: UTF8.self), name: name, spec: spec)
                        if !found.isEmpty {
                            count += 1
                            if count > maxPerResult { return nil }
                            calls += found
                        }
                        break
                    }
                }
                end += 1
            }
        }
        return calls
    }

    private static func opensObject(_ bytes: [UInt8], after brace: Int) -> Bool {
        var next = brace + 1
        while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
        return next < bytes.count && bytes[next] == UInt8(ascii: "\"")
    }

    /// One object as the call of `name`: with "arguments", or as Inkling also writes it, with "args" or the arguments
    /// beside the name.
    private static func call(_ object: String, name: String, spec: ToolSpec) -> [ToolCall] {
        guard object.contains(name) || object.contains("\\"), case .object(var fields)? = JSONValue.parse(Data(object.utf8)),
              fields["name"]?.stringValue == name else { return [] }
        if fields["arguments"] != nil {
            return parse(object, name: name, spec: spec) + parse(open + object + close, name: name, spec: spec)
        }
        let arguments: JSONValue
        if let args = fields["args"] {
            arguments = args
        } else {
            fields["name"] = nil
            fields["description"] = nil
            guard !fields.isEmpty else { return [] }
            arguments = .object(fields)
        }
        let block: JSONValue = .object(["name": .string(name), "arguments": arguments])
        guard let data = try? JSONEncoder().encode(block) else { return [] }
        return parse(open + String(decoding: data, as: UTF8.self) + close, name: name, spec: spec)
    }
}

/// ``QuotedCall`` off the main actor, parsing each stored result once.
public actor QuotedCallCache {
    public static let shared = QuotedCallCache()

    private struct Key: Hashable {
        var chat: UUID
        var block: String
        var name: String
        var length: Int
        var hash: Int
    }

    private static let limit = 4_000
    private var parsed: [Key: [ToolCall]?] = [:]

    public func matches(_ call: ToolCall, chatID: UUID, results: [(blockID: String, text: String)], spec: ToolSpec) -> Bool {
        results.contains { result in
            // A block id can be used again after a retry, so the text is part of the key.
            let key = Key(chat: chatID, block: result.blockID, name: call.name, length: result.text.utf8.count,
                          hash: result.text.hashValue)
            if let calls = parsed[key] { return QuotedCall.matches(call, calls) }
            let calls = QuotedCall.calls(named: call.name, in: result.text, spec: spec)
            if parsed.count >= Self.limit { parsed = [:] }
            parsed[key] = calls
            return QuotedCall.matches(call, calls)
        }
    }
}
