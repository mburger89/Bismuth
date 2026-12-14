// Copied from Alloy Sources/AlloyRPC/RPCFraming.swift at ff5563e
import Foundation

public enum RPCFramingError: Error, Equatable {
    case badHeader
    /// The header block exceeded `RPCFrameDecoder.maxHeaderBytes`.
    case headerTooLarge
    /// `Content-Length` exceeded `RPCFrameDecoder.maxBodyBytes`.
    case bodyTooLarge
}

/// Splits a byte stream into `Content-Length` framed message bodies.
public struct RPCFrameDecoder: Sendable {
    public static let maxHeaderBytes = 8 * 1024
    public static let maxBodyBytes = 64 * 1024 * 1024
    private var buffer = Data()

    public init() {}

    /// Appends `data` and returns every complete body now available, in order.
    public mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var bodies: [Data] = []
        let separator = Data("\r\n\r\n".utf8)
        while true {
            guard let range = buffer.range(of: separator) else {
                if buffer.count > Self.maxHeaderBytes { buffer.removeAll(); throw RPCFramingError.headerTooLarge }
                return bodies
            }
            if range.lowerBound - buffer.startIndex > Self.maxHeaderBytes {
                buffer.removeAll()
                throw RPCFramingError.headerTooLarge
            }
            let header = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
            var length: Int?
            for line in header.split(separator: "\r\n", omittingEmptySubsequences: true) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                if line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                    length = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                }
            }
            guard let length, length >= 0 else {
                buffer.removeAll()
                throw RPCFramingError.badHeader
            }
            if length > Self.maxBodyBytes {
                buffer.removeAll()
                throw RPCFramingError.bodyTooLarge
            }
            let bodyStart = range.upperBound
            guard buffer.endIndex - bodyStart >= length else { return bodies }
            bodies.append(Data(buffer[bodyStart..<(bodyStart + length)]))
            buffer = Data(buffer[(bodyStart + length)...])
        }
    }
}

public enum RPCFrame {
    /// `Content-Length: <utf8 byte count>\r\n\r\n<body>`.
    public static func encode(_ body: Data) -> Data {
        var out = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        out.append(body)
        return out
    }
}

/// How messages are delimited on the wire.
public enum RPCWireFraming: Sendable {
    /// `Content-Length` headers (LSP style, the app-to-engine IPC).
    case contentLength
    /// One JSON message per line (MCP stdio).
    case newlineDelimited
    /// Each incoming chunk is exactly one message and outgoing messages carry no framing (an HTTP channel).
    case wholeMessages
}

/// Splits a byte stream into newline-delimited messages. Blank lines are dropped.
/// Each append scans only the bytes it added and compacts the buffer once, so a line that arrives in many small chunks
/// costs linear time.
public struct NDJSONLineDecoder: Sendable {
    public static let maxLineBytes = 64 * 1024 * 1024
    private var buffer = Data()
    /// Bytes of `buffer` already searched for a newline.
    private var scanned = 0

    public init() {}

    /// Appends `data` and returns every complete non-blank line now available, in order.
    public mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        var lineStart = 0
        var tooLarge = false
        let from = scanned
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var position = from
            while position < raw.count {
                guard let hit = memchr(base + position, Int32(UInt8(ascii: "\n")), raw.count - position) else { break }
                let newline = base.distance(to: UnsafeRawPointer(hit))
                var end = newline
                if end > lineStart, raw[end - 1] == UInt8(ascii: "\r") { end -= 1 }
                if end - lineStart > Self.maxLineBytes { tooLarge = true; return }
                var blank = true
                for index in lineStart..<end where raw[index] != UInt8(ascii: " ") && raw[index] != UInt8(ascii: "\t") {
                    blank = false
                    break
                }
                if !blank { lines.append(Data(bytes: base + lineStart, count: end - lineStart)) }
                lineStart = newline + 1
                position = lineStart
            }
        }
        if tooLarge { buffer.removeAll(); scanned = 0; throw RPCFramingError.bodyTooLarge }
        if lineStart > 0 { buffer = Data(buffer[lineStart...]) }
        scanned = buffer.count
        if buffer.count > Self.maxLineBytes { buffer.removeAll(); scanned = 0; throw RPCFramingError.bodyTooLarge }
        return lines
    }
}
