import Dispatch
import Foundation
import Network

public enum HTTPServerError: Error, Equatable {
    case portInUse(UInt16)
    case failed(String)
}

private func reasonPhrase(_ status: Int) -> String {
    switch status {
    case 100: "Continue"
    case 200: "OK"
    case 400: "Bad Request"
    case 401: "Unauthorized"
    case 403: "Forbidden"
    case 404: "Not Found"
    case 408: "Request Timeout"
    case 413: "Content Too Large"
    case 415: "Unsupported Media Type"
    case 429: "Too Many Requests"
    case 431: "Request Header Fields Too Large"
    case 500: "Internal Server Error"
    case 503: "Service Unavailable"
    default: "Status"
    }
}

/// Sends one response, either whole (`respond`) or as a chunked stream (`startStream`, `write`, `finish`).
/// Safe to call from any thread, at any time after the handler was invoked.
public final class HTTPResponseWriter: @unchecked Sendable {
    private enum Phase { case fresh, streaming, done }

    private let connection: NWConnection
    private let keepAlive: Bool
    private let onFinished: @Sendable () -> Void
    private let onGone: @Sendable () -> Void

    private let lock = NSLock()
    private var phase = Phase.fresh
    private var gone = false
    private var goneFired = false
    private var goneHandler: (@Sendable () -> Void)?

    init(connection: NWConnection, keepAlive: Bool, onFinished: @escaping @Sendable () -> Void,
         onGone: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.keepAlive = keepAlive
        self.onFinished = onFinished
        self.onGone = onGone
    }

    /// Fires once when the peer closes or a write fails. Set after the fact, it fires at once if already gone.
    public var onClientGone: (@Sendable () -> Void)? {
        get { lock.withLock { goneHandler } }
        set {
            let fire: (@Sendable () -> Void)? = lock.withLock {
                goneHandler = newValue
                if gone, !goneFired, newValue != nil { goneFired = true; return newValue }
                return nil
            }
            fire?()
        }
    }

    public var isClientGone: Bool { lock.withLock { gone } }

    public func respond(status: Int, headers: [(String, String)] = [], body: Data = Data()) {
        guard begin(.done, from: .fresh) else { return }
        var h = headers
        h.append(("Content-Length", String(body.count)))
        var out = head(status: status, headers: h)
        out.append(body)
        sendFinal(out)
    }

    public func startStream(status: Int, headers: [(String, String)] = []) {
        guard begin(.streaming, from: .fresh) else { return }
        var h = headers
        h.append(("Transfer-Encoding", "chunked"))
        send(head(status: status, headers: h), final: false)
    }

    /// Sends one chunk. Returns false once the client is gone, or when no stream is open.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        let ok: Bool = lock.withLock {
            guard phase == .streaming, !gone else { return false }
            guard !data.isEmpty else { return true }
            var out = Data(String(data.count, radix: 16).utf8)
            out.append(contentsOf: [13, 10])
            out.append(data)
            out.append(contentsOf: [13, 10])
            sendLocked(out, final: false)
            return true
        }
        return ok
    }

    public func finish() {
        guard begin(.done, from: .streaming) else { return }
        sendFinal(Data("0\r\n\r\n".utf8))
    }

    // MARK: Internals

    private func begin(_ to: Phase, from: Phase) -> Bool {
        lock.withLock {
            guard phase == from else { return false }
            phase = to
            return true
        }
    }

    private func head(status: Int, headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(reasonPhrase(status))\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if !keepAlive { s += "Connection: close\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }

    private func send(_ data: Data, final: Bool) {
        lock.withLock { sendLocked(data, final: final) }
    }

    /// Caller holds `lock`, which keeps the order of sends equal to the order of calls.
    private func sendLocked(_ data: Data, final: Bool) {
        if gone { return }
        connection.send(content: data, contentContext: .defaultMessage, isComplete: false,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.markGone(); self.onGone() } else if final { self.onFinished() }
        })
    }

    private func sendFinal(_ data: Data) {
        let wasGone: Bool = lock.withLock {
            if gone { return true }
            sendLocked(data, final: true)
            return false
        }
        if wasGone { onFinished() }
    }

    func markGone() {
        let fire: (@Sendable () -> Void)? = lock.withLock {
            if gone { return nil }
            gone = true
            if !goneFired, let h = goneHandler { goneFired = true; return h }
            return nil
        }
        fire?()
    }
}

/// One accepted connection. Everything here runs on the server's serial queue.
private final class HTTPConnection: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let limits: HTTPLimits
    private let handler: @Sendable (HTTPRequest, HTTPResponseWriter) -> Void
    private var parser: HTTPRequestParser
    private var busy = false
    private var receiving = false
    private var closed = false
    private var writer: HTTPResponseWriter?
    private var idle: DispatchSourceTimer?
    var onClosed: (@Sendable (HTTPConnection) -> Void)?

    init(connection: NWConnection, queue: DispatchQueue, limits: HTTPLimits,
         headCheck: (@Sendable (HTTPRequest) -> ServeError?)?,
         handler: @escaping @Sendable (HTTPRequest, HTTPResponseWriter) -> Void) {
        self.connection = connection
        self.queue = queue
        self.limits = limits
        self.handler = handler
        parser = HTTPRequestParser(limits: limits, headCheck: headCheck)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        armIdle()
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        idle?.cancel()
        idle = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        writer?.markGone()
        writer = nil
        onClosed?(self)
        onClosed = nil
    }

    private func armIdle() {
        idle?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        let c = limits.idleTimeout.components
        t.schedule(deadline: .now() + .seconds(Int(c.seconds)) + .nanoseconds(Int(c.attoseconds / 1_000_000_000)))
        t.setEventHandler { [weak self] in self?.close() }
        t.resume()
        idle = t
    }

    private func receive() {
        guard !closed, !receiving else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            self.receiving = false
            if let data, !data.isEmpty {
                self.parser.append(data)
                if !self.busy { self.armIdle(); self.process() }
            }
            if error != nil || complete { self.close(); return }
            if !self.busy || self.parser.bufferedCount < self.limits.maxHeaderBytes { self.receive() }
        }
    }

    private func process() {
        while !busy, !closed {
            do {
                guard let request = try parser.next() else {
                    if parser.takeContinue() {
                        connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                    }
                    return
                }
                dispatch(request)
            } catch let e as ServeError {
                sendErrorAndClose(e)
                return
            } catch {
                sendErrorAndClose(.invalidRequest("Malformed request."))
                return
            }
        }
    }

    private func dispatch(_ request: HTTPRequest) {
        busy = true
        idle?.cancel()
        idle = nil
        let keepAlive = !(request.header("connection")?.lowercased().contains("close") ?? false)
        let w = HTTPResponseWriter(
            connection: connection, keepAlive: keepAlive,
            onFinished: { [weak self] in
                guard let self else { return }
                self.queue.async { self.responseFinished(keepAlive: keepAlive) }
            },
            onGone: { [weak self] in
                guard let self else { return }
                self.queue.async { self.close() }
            })
        writer = w
        handler(request, w)
    }

    private func responseFinished(keepAlive: Bool) {
        guard !closed else { return }
        busy = false
        writer = nil
        if !keepAlive { close(); return }
        armIdle()
        process()
        receive()
    }

    private func sendErrorAndClose(_ e: ServeError) {
        busy = true
        idle?.cancel()
        idle = nil
        let body = e.body()
        var head = "HTTP/1.1 \(e.status) \(reasonPhrase(e.status))\r\nContent-Type: application/json\r\n"
        if let retry = e.retryAfter { head += "Retry-After: \(retry)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        connection.send(content: out, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            // Let the client read the answer before the socket goes away.
            self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { self.close() }
        })
    }
}

/// A loopback-only HTTP/1.1 listener on Network.framework. The handler runs on the server's own serial queue, so it
/// must not block; it may hand the writer to any thread and call it later.
public final class HTTPServer: @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let limits: HTTPLimits
    private let headCheck: (@Sendable (HTTPRequest) -> ServeError?)?
    private let handler: @Sendable (HTTPRequest, HTTPResponseWriter) -> Void
    private let queue = DispatchQueue(label: "bismuth.serve.http")

    private let lock = NSLock()
    private var listener: NWListener?
    private var started = false
    private var stopped = false
    // Touched on `queue` only.
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]

    /// `headCheck` sees each request's method, path and headers (body empty) before its body is read. A returned error
    /// is sent at once and the connection closes without reading the body.
    public init(host: String = "127.0.0.1", port: UInt16, limits: HTTPLimits = .standard,
                headCheck: (@Sendable (HTTPRequest) -> ServeError?)? = nil,
                handler: @escaping @Sendable (HTTPRequest, HTTPResponseWriter) -> Void) {
        self.host = host
        self.port = port
        self.limits = limits
        self.headCheck = headCheck
        self.handler = handler
    }

    /// Opens the listener and returns the bound port (so port 0 gives an ephemeral one). A server starts once: a second
    /// `start()`, or one after `stop()`, throws `.failed`. A `stop()` while starting makes `start()` throw.
    public func start() async throws -> UInt16 {
        try lock.withLock {
            if stopped { throw HTTPServerError.failed("stopped") }
            if started { throw HTTPServerError.failed("already started") }
            started = true
        }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw Self.map(error, port: port)
        }
        let wasStopped: Bool = lock.withLock {
            self.listener = listener
            return stopped
        }
        if wasStopped { listener.cancel(); throw HTTPServerError.failed("stopped") }
        listener.newConnectionHandler = { [weak self] nw in self?.accept(nw) }

        let requested = port
        let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.take() { cont.resume(returning: listener.port?.rawValue ?? requested) }
                case .failed(let e), .waiting(let e):
                    if once.take() {
                        listener.cancel()
                        cont.resume(throwing: Self.map(e, port: requested))
                    }
                case .cancelled:
                    if once.take() { cont.resume(throwing: HTTPServerError.failed("stopped")) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return bound
    }

    public func stop() {
        let l = lock.withLock { () -> NWListener? in
            let l = listener
            listener = nil
            stopped = true
            return l
        }
        l?.cancel()
        queue.async {
            for c in self.connections.values { c.close() }
            self.connections.removeAll()
        }
    }

    private func accept(_ nw: NWConnection) {
        let c = HTTPConnection(connection: nw, queue: queue, limits: limits, headCheck: headCheck, handler: handler)
        let id = ObjectIdentifier(c)
        connections[id] = c
        c.onClosed = { [weak self] _ in self?.connections[id] = nil }
        c.start()
    }

    private static func map(_ error: Error, port: UInt16) -> HTTPServerError {
        if let nw = error as? NWError, case .posix(let code) = nw, code == .EADDRINUSE { return .portInUse(port) }
        return .failed(String(describing: error))
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
}
