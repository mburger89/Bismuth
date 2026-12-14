import Foundation

public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var query: String?
    /// Header names are lowercased. Repeated headers are joined with ", ".
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, query: String? = nil, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

public struct HTTPLimits: Sendable {
    public var maxHeaderBytes: Int
    public var maxBodyBytes: Int
    public var idleTimeout: Duration

    public init(maxHeaderBytes: Int = 65_536, maxBodyBytes: Int = 67_108_864, idleTimeout: Duration = .seconds(60)) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
        self.idleTimeout = idleTimeout
    }

    public static let standard = HTTPLimits()
}

/// Incremental HTTP/1.1 request reader. Feed bytes with `append`, pull requests with `next`. Bytes after one request
/// stay buffered for the next. Throws the `ServeError` to answer with, after which the connection must close.
struct HTTPRequestParser {
    private enum State {
        case head
        case fixedBody(Int)
        case chunkSize
        case chunkData(Int)
        case chunkDataEnd
        case trailers
    }

    private let limits: HTTPLimits
    private let headCheck: (@Sendable (HTTPRequest) -> ServeError?)?
    private var buf: [UInt8] = []
    private var pos = 0
    /// Bytes after `pos` the head scan has already looked through without finding CRLFCRLF; the next scan resumes just
    /// before them (a CRLFCRLF may straddle two reads). Zero once a head is consumed.
    private var headScanned = 0
    private var state = State.head
    private var pending = HTTPRequest(method: "", path: "")
    private var body: [UInt8] = []
    private var sentContinue = false
    private var wantsContinue = false

    init(limits: HTTPLimits, headCheck: (@Sendable (HTTPRequest) -> ServeError?)? = nil) {
        self.limits = limits
        self.headCheck = headCheck
    }

    var bufferedCount: Int { buf.count - pos }

    mutating func append(_ data: Data) {
        if pos > 0, pos >= buf.count / 2 {
            buf.removeFirst(pos)
            pos = 0
        }
        buf.append(contentsOf: data)
    }

    /// True once when the client asked `Expect: 100-continue` and the body is not here yet.
    mutating func takeContinue() -> Bool {
        defer { wantsContinue = false }
        return wantsContinue
    }

    mutating func next() throws -> HTTPRequest? {
        while true {
            switch state {
            case .head:
                guard let end = find(crlfcrlf, from: pos + max(0, headScanned - 3)) else {
                    headScanned = buf.count - pos
                    if buf.count - pos > limits.maxHeaderBytes { throw ServeError.headersTooLarge() }
                    return nil
                }
                headScanned = 0
                if end - pos > limits.maxHeaderBytes { throw ServeError.headersTooLarge() }
                let head = Array(buf[pos..<end])
                pos = end + 4
                try parseHead(head)
            case .fixedBody(let n):
                guard bufferedCount >= n else { return nil }
                let data = Data(buf[pos..<(pos + n)])
                pos += n
                return finish(body: data)
            case .chunkSize:
                guard let end = find(crlf, from: pos) else {
                    if bufferedCount > 1024 { throw ServeError.invalidRequest("Bad chunked encoding.") }
                    return nil
                }
                let line = String(decoding: buf[pos..<end], as: UTF8.self)
                let hex = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
                    .trimmingCharacters(in: .whitespaces)
                guard !hex.isEmpty, hex.utf8.count <= 16, hex.utf8.allSatisfy({ $0.isHexDigit }) else {
                    throw ServeError.invalidRequest("Bad chunked encoding.")
                }
                // 16 hex digits can still overflow Int; that is simply too large.
                guard let size = Int(hex, radix: 16), size <= limits.maxBodyBytes - body.count else {
                    throw ServeError.tooLarge(limit: limits.maxBodyBytes)
                }
                pos = end + 2
                state = size == 0 ? .trailers : .chunkData(size)
            case .chunkData(let n):
                guard bufferedCount >= n else { return nil }
                body.append(contentsOf: buf[pos..<(pos + n)])
                pos += n
                state = .chunkDataEnd
            case .chunkDataEnd:
                guard bufferedCount >= 2 else { return nil }
                guard buf[pos] == 13, buf[pos + 1] == 10 else { throw ServeError.invalidRequest("Bad chunked encoding.") }
                pos += 2
                state = .chunkSize
            case .trailers:
                guard let end = find(crlf, from: pos) else {
                    if bufferedCount > limits.maxHeaderBytes { throw ServeError.headersTooLarge() }
                    return nil
                }
                let empty = end == pos
                pos = end + 2
                if empty { return finish(body: Data(body)) }
            }
        }
    }

    private mutating func finish(body data: Data) -> HTTPRequest {
        var r = pending
        r.body = data
        body = []
        wantsContinue = false
        state = .head
        pending = HTTPRequest(method: "", path: "")
        return r
    }

    private mutating func parseHead(_ head: [UInt8]) throws {
        let text = String(decoding: head, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            throw ServeError.invalidRequest("Malformed request line.")
        }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                throw ServeError.invalidRequest("Malformed header.")
            }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
        let target = String(requestLine[1])
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        pending = HTTPRequest(method: String(requestLine[0]), path: String(parts[0]),
                              query: parts.count > 1 ? String(parts[1]) : nil, headers: headers)
        body = []
        if let rejection = headCheck?(pending) { throw rejection }
        if let te = headers["transfer-encoding"] {
            guard te.lowercased().hasSuffix("chunked") else { throw ServeError.invalidRequest("Unsupported Transfer-Encoding.") }
            state = .chunkSize
        } else if let cl = headers["content-length"] {
            guard let n = Int(cl), n >= 0 else { throw ServeError.invalidRequest("Bad Content-Length.") }
            if n > limits.maxBodyBytes { throw ServeError.tooLarge(limit: limits.maxBodyBytes) }
            state = n == 0 ? .fixedBody(0) : .fixedBody(n)
        } else {
            state = .fixedBody(0)
        }
        if case .fixedBody(0) = state {} else if headers["expect"]?.lowercased() == "100-continue" {
            wantsContinue = true
        }
    }

    private let crlf: [UInt8] = [13, 10]
    private let crlfcrlf: [UInt8] = [13, 10, 13, 10]

    private func find(_ needle: [UInt8], from start: Int) -> Int? {
        let n = needle.count
        guard buf.count - start >= n else { return nil }
        var i = start
        let last = buf.count - n
        while i <= last {
            if buf[i] == needle[0] {
                var ok = true
                for j in 1..<n where buf[i + j] != needle[j] { ok = false; break }
                if ok { return i }
            }
            i += 1
        }
        return nil
    }
}

private extension UInt8 {
    var isHexDigit: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}
