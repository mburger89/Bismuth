import Foundation

/// Streamable HTTP transport for MCP (use with `MCPClient(framing: .wholeMessages)`).
///
/// Every `send` is a POST. The reply is nothing (202), one JSON message, or an event stream whose events are messages;
/// each message is yielded on `incoming`. After `notifications/initialized` the channel opens a GET stream for
/// server-initiated messages (a 405 means the server has none). It does not reconnect that stream.
///
/// Coupling with `MCPClient`, kept to two spots:
/// - the client tells the channel the negotiated protocol version (`setProtocolVersion`), which is then sent as
///   `MCP-Protocol-Version`;
/// - an HTTP failure of one request reaches the client as a JSON-RPC error with code `httpErrorCode` whose `data` is
///   `{status, body}`; a failure that ends the channel (an expired session, 404) is `failure`.
public final class MCPHTTPChannel: RPCByteChannel, @unchecked Sendable {
    /// Code of the synthesized JSON-RPC error that stands for a non-2xx answer to one request.
    public static let httpErrorCode = -32097
    static let bodyLimit = 500

    public let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let url: URL
    private let headers: [String: String]
    private let session: URLSession

    private let lock = NSLock()
    private var sessionID: String?
    private var protocolVersion: String?
    private var closed = false
    private var failureValue: MCPError?
    private var requestTasks: [Int: Task<Void, Never>] = [:]
    private var streamTask: Task<Void, Never>?

    public init(url: URL, headers: [String: String], session: URLSession = .shared) {
        self.url = url
        self.headers = headers
        self.session = session
        (incoming, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    /// Why the channel ended on its own, if it did (`MCPError.http(status: 404, …)` for an expired session).
    public var failure: MCPError? { lock.lock(); defer { lock.unlock() }; return failureValue }

    /// Set by `MCPClient` after `initialize`; sent on every later request.
    public func setProtocolVersion(_ version: String) {
        lock.lock(); protocolVersion = version; lock.unlock()
    }

    // MARK: - RPCByteChannel

    public func send(_ data: Data) async throws {
        let message = JSONValue.parse(data)
        let method = message?["method"]?.stringValue
        // Only Bismuth's own requests are tracked by id. Its responses to server requests (a ping) carry the server's
        // ids, which may equal one of Bismuth's: tracking those would let the response replace, cancel or fail a call.
        let id = method == nil ? nil : message?["id"].flatMap { $0.doubleValue }.map { Int($0) }
        if method == "notifications/cancelled", let target = message?["params"]?["requestId"]?.doubleValue {
            // Stop reading the answer to the request being cancelled.
            takeRequestTask(Int(target))?.cancel()
        }
        let isInitialized = method == "notifications/initialized"
        let streamOpened = OneShot()
        // Created and stored under the lock, so the task cannot finish (and remove itself) before it is stored.
        lock.withLock {
            let task = Task { [weak self] in
                await self?.post(data, requestID: id, opensStream: isInitialized, streamOpened: streamOpened)
                if let id { self?.removeRequestTask(id) }
            }
            if let id { requestTasks[id] = task }
        }
        // The stream must be up before the client carries on, or an early server message could be missed.
        if isInitialized { await streamOpened.wait(upTo: .seconds(2)) }
    }

    public func close() async {
        let (tasks, stream, wasClosed, sid): ([Task<Void, Never>], Task<Void, Never>?, Bool, String?) = {
            lock.lock(); defer { lock.unlock() }
            let wasClosed = closed
            closed = true
            let tasks = Array(requestTasks.values)
            requestTasks = [:]
            let stream = streamTask
            streamTask = nil
            return (tasks, stream, wasClosed, failureValue == nil ? sessionID : nil)
        }()
        continuation.finish()
        for task in tasks { task.cancel() }
        stream?.cancel()
        guard !wasClosed, let sid else { return }
        var request = makeRequest(method: "DELETE", sessionID: sid)
        request.timeoutInterval = 1 // a courtesy; it must not hold up a quit
        _ = try? await session.data(for: request)
    }

    // MARK: - POST

    private func post(_ body: Data, requestID: Int?, opensStream: Bool, streamOpened: OneShot) async {
        var streamStarted = false
        defer { if !streamStarted { streamOpened.fire() } }
        var request = makeRequest(method: "POST", sessionID: currentSessionID())
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id") { storeSessionID(sid) }
            guard (200..<300).contains(http.statusCode) else {
                let text = await Self.readBody(bytes)
                reportHTTPFailure(status: http.statusCode, body: text, requestID: requestID)
                return
            }
            if opensStream { streamStarted = startStream(streamOpened) }
            guard http.statusCode != 202 else { return }
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if type.contains("text/event-stream") {
                var parser = MCPSSEParser()
                try await Self.consume(bytes, into: &parser) { [weak self] event in self?.yield(event) }
            } else {
                var data = Data()
                for try await byte in bytes { data.append(byte) }
                if !data.isEmpty { continuation.yield(data) }
            }
        } catch is CancellationError {
        } catch {
            if (error as? URLError)?.code == .cancelled { return }
            reportFailure(requestID: requestID, message: error.localizedDescription)
        }
    }

    // MARK: - GET stream

    /// Returns whether a stream task was started (it fires `opened` once the server has answered the GET).
    private func startStream(_ opened: OneShot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, streamTask == nil else { return false }
        streamTask = Task { [weak self] in await self?.runStream(opened) }
        return true
    }

    private func runStream(_ opened: OneShot) async {
        defer { opened.fire() }
        var request = makeRequest(method: "GET", sessionID: currentSessionID())
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            opened.fire()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream") else { return }
            var parser = MCPSSEParser()
            try await Self.consume(bytes, into: &parser) { [weak self] event in self?.yield(event) }
        } catch {}
    }

    // MARK: - Helpers

    private func makeRequest(method: String, sessionID: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 24 * 3600 // the connection enforces its own timeouts
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        lock.lock(); let version = protocolVersion; lock.unlock()
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }

    private func currentSessionID() -> String? { lock.lock(); defer { lock.unlock() }; return sessionID }
    private func storeSessionID(_ id: String) { lock.lock(); sessionID = id; lock.unlock() }
    private func removeRequestTask(_ id: Int) { lock.lock(); requestTasks[id] = nil; lock.unlock() }
    private func takeRequestTask(_ id: Int) -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return requestTasks.removeValue(forKey: id)
    }

    /// An event with no data (a primer some servers send first) carries no message.
    private func yield(_ event: MCPSSEEvent) {
        guard !event.data.isEmpty else { return }
        continuation.yield(Data(event.data.utf8))
    }

    private static func readBody(_ bytes: URLSession.AsyncBytes) async -> String {
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= 4 * bodyLimit { break }
            }
        } catch {}
        return String(String(decoding: data, as: UTF8.self).prefix(bodyLimit))
    }

    /// Feeds the stream to `parser` a line at a time, so an event is delivered as soon as its blank line arrives.
    private static func consume(_ bytes: URLSession.AsyncBytes, into parser: inout MCPSSEParser,
                                _ deliver: (MCPSSEEvent) -> Void) async throws {
        var chunk: [UInt8] = []
        for try await byte in bytes {
            chunk.append(byte)
            if byte == 0x0A || byte == 0x0D || chunk.count >= 65536 {
                for event in parser.feed(chunk) { deliver(event) }
                chunk.removeAll(keepingCapacity: true)
            }
        }
        for event in parser.feed(chunk) { deliver(event) }
    }

    private func reportHTTPFailure(status: Int, body: String, requestID: Int?) {
        if status == 404, currentSessionID() != nil {
            // The server forgot the session: end the channel so the owner reconnects on next use.
            lock.lock()
            if failureValue == nil { failureValue = .http(status: status, body: body) }
            lock.unlock()
            continuation.finish()
            return
        }
        guard let requestID else { return }
        yieldError(requestID, JSONRPCError(code: Self.httpErrorCode, message: "The server answered with HTTP \(status).",
                                           data: .object(["status": .number(Double(status)), "body": .string(body)])))
    }

    private func reportFailure(requestID: Int?, message: String) {
        guard let requestID else { return }
        yieldError(requestID, JSONRPCError(code: -32096, message: message))
    }

    private func yieldError(_ id: Int, _ error: JSONRPCError) {
        var err: [String: JSONValue] = ["code": .number(Double(error.code)), "message": .string(error.message)]
        if let data = error.data { err["data"] = data }
        let reply: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "error": .object(err)])
        if let data = try? JSONEncoder().encode(reply) { continuation.yield(data) }
    }
}

/// A flag that can be waited for, with a bound.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        lock.lock()
        fired = true
        let all = waiters
        waiters = []
        lock.unlock()
        for waiter in all { waiter.resume() }
    }

    func wait(upTo limit: Duration) async {
        let timer = Task { [self] in
            try? await Task.sleep(for: limit)
            fire()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
        timer.cancel()
    }
}
