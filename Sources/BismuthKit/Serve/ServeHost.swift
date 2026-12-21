import BismuthCore
import Foundation
import Observation

enum ServeStatus: Equatable {
    case off
    case serving(port: UInt16)
    case failed(String)
}

/// The local OpenAI-style server: it owns the listener, takes each request through the shared engine turn line, runs it on
/// the engine and writes the reply in the shape the client asked for. All app state is touched on the main actor.
@MainActor @Observable
final class ServeHost {
    /// Where one request is in its life; decides how a hang-up ends it.
    enum Phase { case starting, waiting, loading, generating, ended }

    /// One request being served.
    @MainActor final class Run {
        let id = UUID()
        let client: String
        var task: Task<Void, Never>?
        var phase = Phase.starting
        var clientIsGone = false
        var stopped = false
        var engineRequestID: String?
        var lastWrite = ContinuousClock.now
        /// The request body, until decoding takes it: a waiting or generating request must not hold up to 64 MB.
        var body: Data?
        func takeBody() -> Data { defer { body = nil }; return body ?? Data() }

        init(client: String) { self.client = client }
    }

    @ObservationIgnored private weak var app: AppModel?
    private let port: UInt16
    private let requiredKey: String?

    private(set) var status = ServeStatus.off
    /// The client whose request holds the engine's turn.
    var generatingClient: String?
    private(set) var loadingModel: String?
    private(set) var activity = ServeActivity()
    var waitingCount: Int { app?.turnLine.waitingAPICount ?? 0 }

    /// How long a stream may stay silent before `: waiting` goes out.
    @ObservationIgnored var keepAliveInterval: Duration = .seconds(10)
    /// Tests only: called with the time from the request reaching the handler to the engine call.
    @ObservationIgnored var onGenerateCalled: ((Duration) -> Void)?
    /// Tests only: holds a request after the handler and before `accept`, and one while it is still `.starting`.
    @ObservationIgnored var testAcceptGate: (@Sendable () async -> Void)?
    @ObservationIgnored var testDecodeGate: (@Sendable () async -> Void)?
    /// Tests only: whether any request being served still holds its body.
    var anyRunHoldsBody: Bool { runs.values.contains { $0.body != nil } }
    /// Tests only: the phase of every request being served.
    var activePhases: [Phase] { runs.values.map(\.phase) }
    /// Tests only: whether each request being served has seen its client leave.
    var activeClientGone: [Bool] { runs.values.map(\.clientIsGone) }
    /// Tests only: sees the error `accept` refuses a request with. Nil in production.
    @ObservationIgnored var testRefusal: (@MainActor (ServeError) -> Void)?

    @ObservationIgnored private var server: HTTPServer?
    @ObservationIgnored private var runs: [UUID: Run] = [:]
    @ObservationIgnored private var currentRun: Run?

    init(app: AppModel, port: UInt16, requiredKey: String?) {
        self.app = app
        self.port = port
        self.requiredKey = requiredKey
    }

    // MARK: Start and stop

    /// Opens the listener and returns the bound port. A host starts again with a fresh listener each time.
    func start() async throws -> UInt16 {
        server?.stop()
        let bound = BoundPort()
        bound.value = port
        let key = requiredKey
        let listener = HTTPServer(port: port,
                                  headCheck: { ServeGuard.checkHead($0, port: bound.value, requiredKey: key) },
                                  handler: { [weak self] request, writer in Self.route(request, writer, host: self) })
        server = listener
        do {
            let actual = try await listener.start()
            bound.value = actual
            status = .serving(port: actual)
            return actual
        } catch {
            server = nil
            if case HTTPServerError.portInUse(let p) = error {
                status = .failed("Can't serve: port \(p) is in use. Choose another port.")
            } else {
                status = .failed("Can't serve: \(error)")
            }
            throw error
        }
    }

    /// Closes the listener and ends every request that is still running.
    func stop() {
        server?.stop()
        server = nil
        for run in runs.values {
            run.stopped = true
            cancel(run)
        }
        status = .off
    }

    /// The Stop button: ends the reply that is generating now, and tells its client the reply was interrupted.
    func stopCurrent() {
        guard let run = currentRun else { return }
        run.stopped = true
        cancel(run)
    }

    /// Waits until no request is running, or `limit` passes.
    func waitUntilIdle(within limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !runs.isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Ends a request: one in the line leaves it, one generating is cancelled in the engine (its stream then ends with a
    /// cancelled result, so the engine is idle before the turn is released).
    private func cancel(_ run: Run) {
        switch run.phase {
        case .starting, .waiting: run.task?.cancel()
        case .generating:
            if let id = run.engineRequestID, let engine = app?.engine { Task { await engine.cancel(requestID: id) } }
        default: break
        }
    }

    private func clientGone(_ run: Run) {
        guard !run.stopped else { return }
        run.clientIsGone = true
        cancel(run)
    }

    // MARK: Routing (runs on the listener's queue; nothing here blocks)

    private final class BoundPort: @unchecked Sendable {
        private let lock = NSLock()
        private var port: UInt16 = 0
        var value: UInt16 {
            get { lock.withLock { port } }
            set { lock.withLock { port = newValue } }
        }
    }

    private nonisolated static let jsonHeaders = [("Content-Type", "application/json")]

    private nonisolated static func route(_ request: HTTPRequest, _ writer: HTTPResponseWriter, host: ServeHost?) {
        let received = ContinuousClock.now
        var path = request.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let method = request.method.uppercased()
        guard let host else { sendError(.engine("Bismuth is shutting down."), writer); return }
        switch (method, path) {
        case ("GET", "/"), ("GET", "/v1"):
            writer.respond(status: 200, headers: jsonHeaders, body: Data(#"{"ok":true,"name":"Bismuth"}"#.utf8))
        case ("GET", "/v1/models"), ("GET", "/models"):
            Task { @MainActor in host.listModels(writer) }
        case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
            Task { @MainActor in
                await host.testAcceptGate?()
                host.accept(request, writer, api: .chatCompletions, received: received)
            }
        case ("POST", "/v1/responses"), ("POST", "/responses"):
            Task { @MainActor in
                await host.testAcceptGate?()
                host.accept(request, writer, api: .responses, received: received)
            }
        default:
            sendError(.notFound(path: path), writer)
        }
    }

    private nonisolated static func sendError(_ error: ServeError, _ writer: HTTPResponseWriter) {
        var headers = jsonHeaders
        if let retry = error.retryAfter { headers.append(("Retry-After", String(retry))) }
        writer.respond(status: error.status, headers: headers, body: error.body())
    }

    private func listModels(_ writer: HTTPResponseWriter) {
        let data: [[String: Any]] = (app?.serveModels() ?? []).map {
            ["id": $0.slug, "object": "model", "created": 0, "owned_by": "bismuth"]
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["object": "list", "data": data, "models": [Any]()])) ?? Data()
        writer.respond(status: 200, headers: Self.jsonHeaders, body: body)
    }

    private func accept(_ request: HTTPRequest, _ writer: HTTPResponseWriter, api: ServeAPI, received: ContinuousClock.Instant) {
        guard server != nil else {
            let refusal = ServeError.serverStopping()
            testRefusal?(refusal)
            Self.sendError(refusal, writer)
            return
        }
        // Every request being served, in whatever phase, counts: decoding and waiting requests hold memory too.
        if runs.count >= Self.maxRuns {
            let refusal = ServeError.overloaded("Bismuth is already serving \(Self.maxRuns) requests. Try again shortly.")
            testRefusal?(refusal)
            Self.sendError(refusal, writer)
            return
        }
        let client = ServeClientName.from(userAgent: request.header("user-agent"), originator: request.header("originator"))
        let run = Run(client: client)
        run.body = request.body
        var request = request
        request.body = Data()   // the run holds the only reference, and gives it up when decoding finishes
        runs[run.id] = run
        run.task = Task { [weak self] in
            guard let self else { return }
            await ServeRequestPipeline(host: self, run: run, request: request, writer: writer, api: api, received: received).execute()
            run.phase = .ended
            runs[run.id] = nil
        }
        writer.onClientGone = { [weak self] in
            Task { @MainActor in if let self { self.clientGone(run) } }
        }
    }

    /// The most requests in any phase at once.
    static let maxRuns = 32

    // MARK: Pipeline support

    fileprivate var appModel: AppModel? { app }

    fileprivate func setCurrent(_ run: Run) { currentRun = run }

    /// Generation began: only now does the window say the client is generating.
    fileprivate func setGenerating(_ run: Run) { if currentRun === run { generatingClient = run.client } }

    fileprivate func clearCurrent(_ run: Run) {
        if currentRun === run {
            currentRun = nil
            generatingClient = nil
        }
    }

    fileprivate func setLoading(_ name: String?) { loadingModel = name }

    fileprivate func record(_ entry: ServeActivityEntry) { activity.record(entry) }

    fileprivate static func respondError(_ error: ServeError, _ writer: HTTPResponseWriter) {
        sendError(error, writer)
    }

    fileprivate static var sseHeaders: [(String, String)] {
        [("Content-Type", "text/event-stream"), ("Cache-Control", "no-cache")]
    }

    fileprivate static var jsonResponseHeaders: [(String, String)] { jsonHeaders }
}

// MARK: - One request

/// Both API encoders behind one type.
private enum ServeEncoder {
    case chat(ServeChatCompletionsEncoder)
    case responses(ServeResponsesEncoder)

    mutating func opening() -> Data {
        switch self {
        case .chat(let e): return e.opening()
        case .responses(var e): defer { self = .responses(e) }; return e.opening()
        }
    }

    mutating func encode(_ delta: ServeDelta) -> Data {
        switch self {
        case .chat(var e): defer { self = .chat(e) }; return e.encode(delta)
        case .responses(var e): defer { self = .responses(e) }; return e.encode(delta)
        }
    }

    mutating func finish(_ end: ServeFinish) -> Data {
        switch self {
        case .chat(var e): defer { self = .chat(e) }; return e.finish(end)
        case .responses(var e): defer { self = .responses(e) }; return e.finish(end)
        }
    }
}

/// Everything one API request does, in order: decode, resolve, queue, load, generate, answer, record.
@MainActor
private struct ServeRequestPipeline {
    let host: ServeHost
    let run: ServeHost.Run
    let request: HTTPRequest
    let writer: HTTPResponseWriter
    let api: ServeAPI
    let received: ContinuousClock.Instant

    private static let maxWaiting = 8
    private static let inlineDecodeLimit = 64 * 1024

    func execute() async {
        guard let app = host.appModel else { return }
        let begin = ContinuousClock.now
        let date = Date()
        var model = ""
        var loadSeconds: Double?
        var skipped: [String] = []
        var result: GenerateResult?
        var streamStarted = false
        var encoder: ServeEncoder?
        var parser: ServeOutputParser?
        var ticker: Task<Void, Never>?

        let imageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-serve", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            ticker?.cancel()
            // The image folder goes on every path; the folder only exists when the request carried images.
            if FileManager.default.fileExists(atPath: imageRoot.path) { try? FileManager.default.removeItem(at: imageRoot) }
            app.turnLine.withdraw(run.id)
            host.clearCurrent(run)
            host.setLoading(nil)
        }

        func emit(_ data: Data) {
            guard !data.isEmpty else { return }
            if writer.write(data) { run.lastWrite = .now } else { run.clientIsGone = true }
        }

        func record(_ ended: ServeOutcome) {
            // A server stop is not a client hang-up, even when closing the sockets made the writes fail.
            let outcome = (ended == .cancelledByClient && run.stopped) ? ServeOutcome.stoppedInBismuth : ended
            let ms = begin.duration(to: .now).components
            let reread = result.flatMap { r in r.cachedPromptTokens.map { max(0, r.promptTokens - $0) } }
            host.record(ServeActivityEntry(
                date: date, client: run.client, model: model, promptTokens: result?.promptTokens,
                outputTokens: result?.generatedTokens, durationMs: Int(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000),
                outcome: outcome, loadSeconds: loadSeconds, rereadTokens: reread, skipped: skipped))
        }

        /// Ends the request: the stream gets its last events, a plain request its status and body.
        func conclude(_ end: ServeFinish, flush: Bool = true) {
            guard !run.clientIsGone else { return }
            if streamStarted {
                if flush, var p = parser {
                    for delta in p.finish() { emit(encoder?.encode(delta) ?? Data()) }
                }
                emit(encoder?.finish(end) ?? Data())
                writer.finish()
            } else if case .failed(let error) = end {
                ServeHost.respondError(error, writer)
            } else {
                var e = encoder
                var body = Data()
                if flush, var p = parser { for delta in p.finish() { _ = e?.encode(delta) } }
                body = e?.finish(end) ?? Data()
                writer.respond(status: ServeHTTPStatus.forNonStreaming(end), headers: ServeHost.jsonResponseHeaders, body: body)
            }
        }

        func failEarly(_ error: ServeError) {
            if !run.clientIsGone { ServeHost.respondError(error, writer) }
            record(run.clientIsGone ? .cancelledByClient : .error(code: error.code))
        }

        // 3. Decode
        if let gate = host.testDecodeGate { await gate() }
        let decoded: ServeRequest
        do {
            let body = run.takeBody(), api = api, root = imageRoot
            if body.count < Self.inlineDecodeLimit {
                decoded = try ServeRequestDecoder.decode(body, api: api, imageRoot: root)
            } else {
                decoded = try await Task.detached { try ServeRequestDecoder.decode(body, api: api, imageRoot: root) }.value
            }
        } catch {
            failEarly((error as? ServeError) ?? .invalidRequest("Bismuth could not read the request."))
            return
        }
        model = decoded.model
        skipped = decoded.skipped

        // 4. Resolve the model, and refuse images it cannot see
        let entry: ModelEntry
        switch app.resolveServeModel(decoded.model) {
        case .failure(let error): failEarly(error); return
        case .success(let found): entry = found
        }
        model = entry.displayName
        if decoded.messages.contains(where: { !($0.imagePaths ?? []).isEmpty }),
           !entry.canSee, entry.knownVisionModel == nil {
            failEarly(.invalidRequest("\(entry.displayName) can't read images."))
            return
        }

        // 5. The line has room
        if app.turnLine.waitingAPICount >= Self.maxWaiting { failEarly(.overloaded()); return }

        // 6. A streaming request answers at once, then keeps the connection warm while it waits
        var enc = Self.makeEncoder(api, decoded)
        if decoded.stream {
            writer.startStream(status: 200, headers: ServeHost.sseHeaders)
            streamStarted = true
            run.lastWrite = .now
            emit(enc.opening())
            let interval = host.keepAliveInterval
            let run = run, writer = writer
            ticker = Task { @MainActor in
                while !Task.isCancelled {
                    let idle = run.lastWrite.duration(to: .now)
                    if idle >= interval {
                        guard writer.write(Data(": waiting\n\n".utf8)) else { return }
                        run.lastWrite = .now
                    } else {
                        try? await Task.sleep(for: interval - idle)
                    }
                }
            }
        }
        encoder = enc

        // 7. Wait for the turn (not when the client left, or the server stopped, while the body was decoding)
        if run.clientIsGone || run.stopped || Task.isCancelled {
            conclude(.stoppedInBismuth(nil), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
            return
        }
        run.phase = .waiting
        let holder = EngineTurnLine.Holder(id: run.id, label: run.client, isChat: false)
        let granted = await app.turnLine.take(holder)
        guard granted else {
            conclude(.stoppedInBismuth(nil), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
            return
        }
        host.setCurrent(run)
        if run.clientIsGone || run.stopped {
            conclude(.stoppedInBismuth(nil), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
            return
        }

        // 8. Load the model if it is not the loaded one
        run.phase = .loading
        host.setLoading(entry.displayName)
        let loadStart = ContinuousClock.now
        let wasLoaded = app.loadedModelID == entry.id
        let failure = await app.loadForServe(entry, client: run.client)
        host.setLoading(nil)
        let loadElapsed = loadStart.duration(to: .now).components
        let seconds = Double(loadElapsed.seconds) + Double(loadElapsed.attoseconds) / 1e18
        if !wasLoaded || seconds > 0.05 { loadSeconds = seconds }
        if let failure {
            conclude(.failed(.loadFailed(failure)), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .error(code: "server_error"))
            return
        }
        if run.clientIsGone || run.stopped {
            conclude(.stoppedInBismuth(nil), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
            return
        }

        // 9. The engine request
        let current = app.modelSettings(for: entry)   // resolved: never saved
        let thinking = decoded.thinking ?? current.thinking
        let settings = app.modelSettings(for: entry, thinking: thinking)
        var sampling = settings.sampling
        if let p = decoded.presencePenalty { sampling.presencePenalty = p }
        if let t = decoded.temperature { sampling.temperature = t }
        if let p = decoded.topP { sampling.topP = p }
        if let m = decoded.maxTokens { sampling.maxTokens = m }
        if let s = decoded.seed { sampling.seed = s }
        let tools = decoded.toolChoiceNone ? [] : decoded.tools
        let requestID = UUID().uuidString
        let params = GenerateParams(requestID: requestID, messages: decoded.messages, sampling: sampling, thinking: thinking,
                                    tools: tools.isEmpty ? nil : tools, toolGrammar: tools.isEmpty ? nil : true, taskCard: nil)
        parser = ServeOutputParser(format: app.loadedToolFormat, tools: tools,
                                   startsInThinking: app.loadedOpensThinking && thinking)

        // 10 and 11. Generate
        run.engineRequestID = requestID
        run.phase = .generating
        host.setGenerating(run)
        app.sleepGuard.runStarted()
        host.onGenerateCalled?(received.duration(to: .now))
        var thrown: Error?
        do {
            for try await batch in await app.engine.generateBatches(params) {
                for event in batch {
                    switch event {
                    case .text(let text):
                        // The client is gone and the engine is already cancelled: drop the rest, but still read on to
                        // the finish event, which may sit later in this very batch.
                        if run.clientIsGone { continue }
                        guard var p = parser else { break }
                        var out = Data()
                        for delta in p.feed(text) { out += encoder?.encode(delta) ?? Data() }
                        parser = p
                        emit(out)
                        if run.clientIsGone { cancelEngine(app, requestID) }
                    case .finished(let r):
                        result = r
                    }
                }
            }
        } catch {
            thrown = error
        }
        app.sleepGuard.runEnded()
        run.phase = .ended
        // The engine is done with this request: the next one may go.
        app.turnLine.release(run.id)
        host.clearCurrent(run)

        // 12. Answer and record
        if let thrown {
            var message = (thrown as? EngineError).map { "The model engine stopped: \($0)" } ?? "The model engine failed."
            if case .rpc(let rpc)? = thrown as? EngineError, rpc.code == EngineErrorCode.engineNeedsReload {
                app.engineDidStop()   // the engine dropped the load; the next request loads the model again
                message = rpc.message
            }
            conclude(.failed(.engine(message)), flush: false)
            record(run.clientIsGone ? .cancelledByClient : .error(code: "server_error"))
        } else if let r = result {
            switch r.stopReason {
            case .endOfText, .maxTokens:
                conclude(.completed(r))
                record(run.clientIsGone ? .cancelledByClient : .done)
            case .cancelled:
                conclude(.stoppedInBismuth(r))
                record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
            case .contextFull:
                let length = app.loadedContextLength > 0 ? app.loadedContextLength : settings.contextLength
                conclude(.failed(.contextFull(model: entry.displayName, tokens: length)), flush: false)
                record(run.clientIsGone ? .cancelledByClient : .error(code: "context_length_exceeded"))
            case .error:
                conclude(.failed(.engine("The model stopped with an error.")), flush: false)
                record(run.clientIsGone ? .cancelledByClient : .error(code: "server_error"))
            }
        } else if run.clientIsGone || run.stopped {
            conclude(.stoppedInBismuth(nil))
            record(run.clientIsGone ? .cancelledByClient : .stoppedInBismuth)
        } else {
            conclude(.failed(.engine("The model ended the reply early.")), flush: false)
            record(.error(code: "server_error"))
        }
    }

    private func cancelEngine(_ app: AppModel, _ id: String) {
        let engine = app.engine
        Task { await engine.cancel(requestID: id) }
    }

    private static func makeEncoder(_ api: ServeAPI, _ r: ServeRequest) -> ServeEncoder {
        let created = Int(Date().timeIntervalSince1970)
        switch api {
        case .chatCompletions:
            return .chat(ServeChatCompletionsEncoder(model: r.model, stream: r.stream, includeUsage: r.includeUsage,
                                                     toolNames: r.toolNames, created: created))
        case .responses:
            return .responses(ServeResponsesEncoder(model: r.model, stream: r.stream, toolNames: r.toolNames, created: created,
                                                capSetByClient: r.maxTokens != nil))
        }
    }
}
