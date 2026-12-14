import Foundation

/// One Server-Sent Event, as the stream delivered it.
public struct MCPSSEEvent: Equatable, Sendable {
    public var event: String?
    /// The `data:` lines joined with `\n`.
    public var data: String
    /// The stream's last event id when this event was dispatched.
    public var id: String?

    public init(event: String? = nil, data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Incremental parser for a `text/event-stream` body. Feed it bytes in any chunking; it returns the events that completed.
/// Handles `\n`, `\r\n` and lone `\r` line endings, `:` comments, multi-line `data:`, `event:`, `id:`, and ignores
/// `retry:` and unknown fields. An event with no `data:` line is not dispatched.
public struct MCPSSEParser: Sendable {
    private var line: [UInt8] = []
    private var lastWasCR = false
    private var atStart = true
    private var dataLines: [String] = []
    private var eventName: String?
    public private(set) var lastEventID: String?

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [MCPSSEEvent] {
        var events: [MCPSSEEvent] = []
        for byte in bytes {
            if byte == 0x0A, lastWasCR { lastWasCR = false; continue } // the LF of a CRLF
            lastWasCR = byte == 0x0D
            if byte == 0x0A || byte == 0x0D {
                if let event = endLine() { events.append(event) }
            } else {
                line.append(byte)
            }
        }
        return events
    }

    private mutating func endLine() -> MCPSSEEvent? {
        defer { line.removeAll(keepingCapacity: true) }
        var bytes = line[...]
        if atStart {
            atStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        }
        if bytes.isEmpty { return dispatch() }
        if bytes.first == UInt8(ascii: ":") { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        var field = text, value = ""
        if let colon = text.firstIndex(of: ":") {
            field = String(text[..<colon])
            value = String(text[text.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        }
        switch field {
        case "data": dataLines.append(value)
        case "event": eventName = value
        case "id": if !value.contains("\0") { lastEventID = value }
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> MCPSSEEvent? {
        defer { dataLines = []; eventName = nil }
        guard !dataLines.isEmpty else { return nil }
        return MCPSSEEvent(event: eventName, data: dataLines.joined(separator: "\n"), id: lastEventID)
    }
}
