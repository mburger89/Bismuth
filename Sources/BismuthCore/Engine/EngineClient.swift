import Foundation

public enum EngineError: Error, Equatable, Sendable {
    /// The helper process died (or was killed); `reason` is the tail of its stderr.
    case crashed(reason: String)
    /// Too many crashes inside the restart window; the engine is not respawned.
    case restartLimit
    /// No engine is running and none was requested.
    case notStarted
    /// The client was stopped on purpose while the call was open.
    case stopped
    case protocolMismatch(got: Int)
    case launchFailed(String)
    case rpc(JSONRPCError)
    case decoding(String)
}

/// Routes `chat.token` notifications to the open `generate` streams. Notifications are yielded synchronously from the
/// connection's read loop, so every piece reaches its stream before the final result does.
private final class TokenRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [String: AsyncThrowingStream<GenerateEvent, Error>.Continuation] = [:]

    func register(_ id: String, _ sink: AsyncThrowingStream<GenerateEvent, Error>.Continuation) {
        lock.lock(); defer { lock.unlock() }
        sinks[id] = sink
    }

    func unregister(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        sinks[id] = nil
    }

    func yield(_ id: String, _ text: String) {
        lock.lock()
        let sink = sinks[id]
        lock.unlock()
        sink?.yield(.text(text))
    }

    func failAll(_ error: EngineError) {
        lock.lock()
        let all = sinks
        sinks = [:]
        lock.unlock()
        for (_, sink) in all { sink.finish(throwing: error) }
    }
}

/// UI-side client of the `bismuth-engine` helper: spawns it, speaks JSON-RPC over its stdio and supervises it.
public actor EngineClient {
    public static let maxRestarts = 3
    public static let restartWindow: Duration = .seconds(300)
    static let stderrReasonLimit = 400
    /// `load`, `unload` (it waits for a running prefill to reach a cancel check) and `generate` have no request timeout; this is the connection's "forever".
    private static let noTimeout: Duration = .seconds(60 * 60 * 24 * 365)
    private static let log = BismuthLog.logger(.engine)

    private struct Session {
        var id: Int
        var process: ServerProcess
        var connection: JSONRPCConnection
    }

    public nonisolated let defaultExecutable: URL
    public private(set) var currentExecutable: URL
    private let environment: [String: String]
    public private(set) var state: EngineState = .stopped
    private var session: Session?
    private var generation = 0
    private var hello: HelloResult?
    private var startTask: Task<HelloResult, Error>?
    private var restartTimes: [ContinuousClock.Instant] = []
    private var stateSinks: [UUID: AsyncStream<EngineState>.Continuation] = [:]
    private let router = TokenRouter()

    private let helloTimeout: Duration

    public init(executable: URL, environment: [String: String] = [:]) {
        self.init(executable: executable, environment: environment, helloTimeout: .seconds(10))
    }

    /// `helloTimeout` is shortened by tests that need a hello that never answers.
    init(executable: URL, environment: [String: String], helloTimeout: Duration) {
        self.defaultExecutable = executable
        self.currentExecutable = executable
        self.environment = environment
        self.helloTimeout = helloTimeout
    }

    /// The helper's process id while one is running.
    public var processID: Int32? { session?.process.processIdentifier }

    /// The tail of the helper's stderr while one is running (bench diagnostics; with BISMUTH_ENGINE_DEBUG=1 it holds the per-chunk lines).
    public var helperStderrTail: String { session?.process.stderrTail ?? "" }

    // MARK: - Lifecycle

    public func start() async throws -> HelloResult {
        if state == .ready, let hello { return hello }
        if let startTask { return try await startTask.value }
        if case .crashed = state {
            let now = ContinuousClock.now
            restartTimes.removeAll { $0.duration(to: now) >= Self.restartWindow }
            guard restartTimes.count < Self.maxRestarts else { throw EngineError.restartLimit }
            restartTimes.append(now)
        }
        let task = Task { try await self.spawnAndHandshake() }
        startTask = task
        defer { startTask = nil }
        return try await task.value
    }

    public func stop() async {
        generation += 1
        startTask?.cancel()
        let old = session
        session = nil
        hello = nil
        setState(.stopped)
        router.failAll(.stopped)
        if let old {
            await old.process.stop(grace: .seconds(2))
            await old.connection.close()
        }
    }

    /// Same URL: nothing. Another URL: `stop()`, then later starts launch `url`. Restart bookkeeping is untouched.
    public func setExecutable(_ url: URL) async {
        guard url != currentExecutable else { return }
        currentExecutable = url
        await stop()
    }

    public func stateChanges() -> AsyncStream<EngineState> {
        let (stream, continuation) = AsyncStream<EngineState>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        stateSinks[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSink(id) }
        }
        return stream
    }

    private func removeSink(_ id: UUID) { stateSinks[id] = nil }

    private func setState(_ new: EngineState) {
        guard state != new else { return }
        state = new
        for (_, sink) in stateSinks { sink.yield(new) }
    }

    private func spawnAndHandshake() async throws -> HelloResult {
        generation += 1
        let gen = generation
        setState(.starting)
        var env = ProcessInfo.processInfo.environment
        env.merge(environment) { _, new in new }
        let process: ServerProcess
        do {
            process = try ServerProcess(executable: currentExecutable.path, arguments: [], environment: env,
                                        currentDirectory: URL(fileURLWithPath: "/"), processGroup: true)
        } catch {
            Self.log.error("engine launch failed")
            setState(.crashed(reason: "launch failed: \(error)"))
            throw EngineError.launchFailed("\(error)")
        }
        let connection = JSONRPCConnection(channel: process, requestTimeout: .seconds(10))
        let router = router
        await connection.onNotification { method, params in
            guard method == EngineMethod.token, let params, let note: TokenNote = try? Self.decode(params) else { return }
            router.yield(note.requestID, note.text)
        }
        await connection.start()
        let current = Session(id: gen, process: process, connection: connection)
        // A stop() during the hops above found no session to kill: tear this helper down ourselves.
        guard generation == gen else {
            await process.stop(grace: .seconds(1))
            await connection.close()
            throw EngineError.stopped
        }
        session = current
        let exits = process.exited
        Task { [weak self] in
            for await code in exits { await self?.processExited(current, code: code) }
        }
        do {
            let result: HelloResult = try await call(current, EngineMethod.hello, params: Optional<Int>.none, timeout: helloTimeout)
            guard result.protocolVersion == 1 else {
                await abandon(current, reason: "protocol version \(result.protocolVersion)")
                throw EngineError.protocolMismatch(got: result.protocolVersion)
            }
            guard generation == gen else { throw EngineError.stopped }
            hello = result
            setState(.ready)
            return result
        } catch let error as EngineError {
            if error == .stopped {
                // stop() already tore the session down; make sure nothing of this spawn survives.
                await process.stop(grace: .seconds(1))
                await connection.close()
            } else {
                await abandon(current, reason: "handshake failed: \(error)")
            }
            throw error
        } catch {
            await abandon(current, reason: "handshake failed: \(error)")
            throw EngineError.crashed(reason: "handshake failed")
        }
    }

    // MARK: - Calls

    public func load(_ p: LoadParams) async throws -> LoadResult {
        _ = try await start()
        return try await call(try liveSession(), EngineMethod.load, params: p, timeout: Self.noTimeout)
    }

    public func unload() async throws {
        let _: JSONValue = try await call(try liveSession(), EngineMethod.unload, params: Optional<Int>.none, timeout: Self.noTimeout)
    }

    public func status() async throws -> StatusResult {
        try await call(try liveSession(), EngineMethod.status, params: Optional<Int>.none, timeout: nil)
    }

    /// Streams text pieces, then the result; throws `EngineError.crashed` if the helper dies, `.rpc` for an engine error.
    public func generate(_ p: GenerateParams) -> AsyncThrowingStream<GenerateEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: GenerateEvent.self)
        let live: Session
        do { live = try liveSession() } catch {
            continuation.finish(throwing: error)
            return stream
        }
        let id = p.requestID
        let router = router
        router.register(id, continuation)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result: GenerateResult = try await self.call(live, EngineMethod.generate, params: p, timeout: Self.noTimeout)
                router.unregister(id)
                continuation.yield(.finished(result))
                continuation.finish()
            } catch {
                router.unregister(id)
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { [weak self] termination in
            router.unregister(id)
            guard case .cancelled = termination else { return }
            task.cancel()
            Task { await self?.cancel(requestID: id) }
        }
        return stream
    }

    public func cancel(requestID: String) async {
        guard let live = session else { return }
        try? await live.connection.notify(EngineMethod.cancel, .object(["requestID": .string(requestID)]))
    }

    private func liveSession() throws -> Session {
        switch state {
        case .ready:
            if let session { return session }
            throw EngineError.notStarted
        case .crashed(let reason): throw EngineError.crashed(reason: reason)
        case .stopped, .starting: throw EngineError.notStarted
        }
    }

    private func call<P: Encodable & Sendable, R: Decodable>(_ s: Session, _ method: String, params: P?,
                                                              timeout: Duration?) async throws -> R {
        let value: JSONValue
        do {
            let encoded = try params.map { try Self.encode($0) }
            value = try await s.connection.request(method, encoded, timeout: timeout)
        } catch let error as JSONRPCError {
            if error == .connectionClosed || error.code == JSONRPCError.connectionClosed.code {
                throw await disconnected(s)
            }
            throw EngineError.rpc(error)
        }
        return try Self.decode(value)
    }

    // MARK: - Supervision

    /// The connection to `s` ended. If that was not a deliberate stop, the helper crashed: wait for its exit status and
    /// stderr, mark the engine crashed and answer with the error to throw.
    private func disconnected(_ s: Session) async -> EngineError {
        await s.process.stop(grace: .seconds(1))
        for await _ in s.process.exited { break }
        if s.id != generation { return .stopped }
        let reason = Self.reason(for: s.process)
        markCrashed(s, reason: reason)
        return .crashed(reason: reason)
    }

    private func processExited(_ s: Session, code: Int32) async {
        guard s.id == generation else { return }
        var reason = Self.reason(for: s.process)
        if reason.isEmpty { reason = "engine exited with status \(code)" }
        markCrashed(s, reason: reason)
    }

    private func markCrashed(_ s: Session, reason: String) {
        guard s.id == generation, state == .ready || state == .starting else { return }
        Self.log.error("engine process ended unexpectedly")
        session = nil
        hello = nil
        setState(.crashed(reason: reason))
        router.failAll(.crashed(reason: reason))
        Task { await s.connection.close() }
    }

    /// Gives up on a helper that started but is unusable (bad handshake), killing it and marking the engine crashed.
    private func abandon(_ s: Session, reason: String) async {
        await s.process.stop(grace: .seconds(1))
        for await _ in s.process.exited { break }
        markCrashed(s, reason: reason)
    }

    private static func reason(for process: ServerProcess) -> String {
        let tail = process.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(tail.suffix(stderrReasonLimit))
    }

    // MARK: - Coding

    private static func encode(_ value: some Encodable) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        guard let json = JSONValue.parse(data) else { throw EngineError.decoding("unencodable params") }
        return json
    }

    private static func decode<T: Decodable>(_ value: JSONValue) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) } catch {
            throw EngineError.decoding("\(error)")
        }
    }
}
