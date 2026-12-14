import BismuthCore
import Darwin
import Foundation

/// The helper process's JSON-RPC server: loads GGUF models with llama.cpp and streams tokens. stdout carries only RPC
/// frames; diagnostics go to stderr and never include prompts or replies.
public enum EngineServer {
    /// Serves stdin/stdout until stdin closes, then exits.
    public static func run() async -> Never {
        // Keep stdout for RPC: anything a library prints to fd 1 goes to stderr instead.
        let rpcOut = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: false)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let state = EngineState()
        // Parked here until stdin closes; resumed exactly once by the EOF handler (never dropped unresumed).
        let eof = OneShotGate()
        let channel = StdioChannel(output: rpcOut, onEOF: {
            Task {
                await state.shutdown()
                eof.open()
            }
        })
        let connection = JSONRPCConnection(channel: channel, requestTimeout: .seconds(10))
        await connection.onNotification { method, params in
            if method == EngineMethod.cancel, let id = params?["requestID"]?.stringValue { state.requestCancel(id) }
        }
        await connection.onRequest { method, params in
            if method == EngineMethod.generate, let id = params?["requestID"]?.stringValue { state.registerPending(id) }
            return await state.handle(method, params, connection: connection)
        }
        await connection.start()
        await eof.wait()
        _exit(0)
    }
}

/// A gate one task waits on and another opens; safe whichever happens first, and resumes the waiter exactly once.
final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume()
    }
}

/// Cancel requests, readable from the generation thread without an await. Ids of generations that are pending or
/// running are tracked. The RPC layer runs a request in a Task but handles the notification behind it inline, so a
/// `chat.cancel` can arrive before its generate registers; cancels for unknown ids are therefore remembered in a small
/// bounded window (the last 16) and applied when the id registers. Request ids are unique, so a remembered cancel never
/// hits a later, unrelated generation.
final class CancelFlags: @unchecked Sendable {
    private static let earlyWindow = 16
    private let lock = NSLock()
    private var active: Set<String> = []
    private var cancelled: Set<String> = []
    private var early: [String] = []
    func register(_ id: String) {
        lock.lock()
        active.insert(id)
        if let index = early.firstIndex(of: id) {
            early.remove(at: index)
            cancelled.insert(id)
        }
        lock.unlock()
    }
    func cancel(_ id: String) {
        lock.lock()
        if active.contains(id) {
            cancelled.insert(id)
        } else if !early.contains(id) {
            early.append(id)
            if early.count > Self.earlyWindow { early.removeFirst() }
        }
        lock.unlock()
    }
    func finish(_ id: String) { lock.lock(); active.remove(id); cancelled.remove(id); lock.unlock() }
    func isCancelled(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled.contains(id) }
}

actor EngineState {
    private struct Loaded {
        var model: LlamaModel
        var generation: LlamaGeneration
        var prompts: PromptBuilder
        var path: String
        var toolFormat: ToolFormat = .generic
        /// Set once a render that fell back to ChatML has been logged for this load.
        var loggedFallback = false
        /// The projector, loaded on the first image request; nil means no valid projector (text-only).
        var projector: LazyLoad<VisionSupport>?
    }

    private nonisolated let cancels = CancelFlags()
    private let queue = DispatchQueue(label: "bismuth.engine.generate", qos: .userInitiated)
    private var loaded: Loaded?
    private var running: String?
    private var idle: [CheckedContinuation<Void, Never>] = []

    nonisolated func requestCancel(_ id: String) { cancels.cancel(id) }
    /// Called before the generate request is handed to the actor, so a cancel that follows right behind it is not lost.
    nonisolated func registerPending(_ id: String) { cancels.register(id) }

    func handle(_ method: String, _ params: JSONValue?, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        switch method {
        case EngineMethod.hello:
            return .success(Self.encode(HelloResult(protocolVersion: 1, llamaBuild: LlamaRuntime.buildInfo)))
        case EngineMethod.load:
            guard let p: LoadParams = Self.decode(params) else { return .failure(Self.badParams) }
            return await load(p)
        case EngineMethod.unload:
            await shutdown()
            return .success(.null)
        case EngineMethod.status:
            return .success(Self.encode(StatusResult(residentBytes: Self.residentBytes(), loadedModelPath: loaded?.path)))
        case EngineMethod.generate:
            guard let p: GenerateParams = Self.decode(params) else {
                // The id was registered at dispatch; without a decodable request nothing else will clear it.
                if let id = params?["requestID"]?.stringValue { cancels.finish(id) }
                return .failure(Self.badParams)
            }
            return await generate(p, connection: connection)
        default:
            return .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "Method not found: \(method)"))
        }
    }

    // MARK: - Load / unload

    /// Stops a running generation and frees the model and context.
    func shutdown() async {
        if let running { cancels.cancel(running) }
        await waitUntilIdle()
        loaded = nil
    }

    private func load(_ p: LoadParams) async -> Result<JSONValue, JSONRPCError> {
        await shutdown()
        let started = ContinuousClock.now
        // Loading blocks for seconds (disk, Metal): keep it off the cooperative pool.
        let result: Result<Loaded, Error> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let model = try LlamaModel(path: p.path, gpuLayers: p.gpuLayers)
                    let generation = try LlamaGeneration(model: model, contextLength: p.contextLength, kvCache: p.kvCache)
                    // The projector itself loads on the first image request; here only its header is checked.
                    var projector: LazyLoad<VisionSupport>?
                    if let path = p.projectorPath, !path.isEmpty {
                        if ProjectorCheck.isProjector(path: path) {
                            projector = LazyLoad { VisionSupport(projectorPath: path, model: model) }
                        } else {
                            Self.diagnostic("projector is not a valid projector file; model stays text-only")
                        }
                    }
                    continuation.resume(returning: .success(Loaded(model: model, generation: generation,
                                                                   prompts: PromptBuilder(template: model.chatTemplate, bosToken: model.bosToken,
                                                                                          eosToken: model.eosToken), path: p.path,
                                                                   projector: projector)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        switch result {
        case .failure(let error):
            Self.diagnostic("load failed: \(error)")
            return .failure(JSONRPCError(code: -32000, message: "\(error)"))
        case .success(var new):
            // Only a template Jinja renders (plain and tool turns) can speak its own tool format; the rest use `.generic`.
            let (fallback, format, opensThinking) = new.prompts.probe()
            new.toolFormat = format
            loaded = new
            let ms = started.duration(to: .now).seconds * 1000
            Self.diagnostic("loaded in \(Int(ms)) ms, context \(new.generation.contextLength), template fallback \(fallback)")
            return .success(Self.encode(LoadResult(loadMilliseconds: ms, contextLength: new.generation.contextLength,
                                                   chatTemplateFallback: fallback,
                                                   toolFormat: format.appFormat, canSeeImages: new.projector != nil,
                                                   opensThinking: opensThinking)))
        }
    }

    // MARK: - Generate

    private func generate(_ p: GenerateParams, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        guard let loaded else {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32001, message: "no model loaded"))
        }
        guard running == nil else {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32002, message: "a generation is already running"))
        }
        if let message = Self.imageError(for: p.messages, canSeeImages: loaded.projector != nil) {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32003, message: message))
        }
        let imagePaths = Self.imagePaths(in: p.messages)
        if !imagePaths.isEmpty, loaded.projector?.hasFailed == true {
            cancels.finish(p.requestID)
            return .failure(Self.projectorFailure)
        }
        running = p.requestID
        defer {
            running = nil
            cancels.finish(p.requestID)
            let waiting = idle
            idle = []
            for waiter in waiting { waiter.resume() }
        }
        let projector = loaded.projector
        let sent = projector == nil ? p.messages : PromptBuilder.insertingMarkers(p.messages, marker: VisionSupport.defaultMarker)
        let (prompt, usedFallback, _) = loaded.prompts.render(sent, tools: p.tools, thinking: p.thinking, card: p.taskCard)
        // Only a hybrid model's engine uses it (to checkpoint before the card), and only a text prompt has a token position for it.
        let stablePrefix = p.taskCard.flatMap { card in
            loaded.generation.needsCheckpoints && imagePaths.isEmpty
                ? loaded.prompts.stablePrefix(sent, tools: p.tools, thinking: p.thinking, card: card) : nil
        }
        if usedFallback, !loaded.loggedFallback {
            self.loaded?.loggedFallback = true
            Self.diagnostic("prompt rendered with the ChatML fallback; template of \((loaded.path as NSString).lastPathComponent) failed")
        }
        // Qwen-style XML calls have no JSON grammar; the others get the lazy `<tool_call>` one when the app asks for it.
        let grammar: String? = if p.toolGrammar == true, let tools = p.tools, !tools.isEmpty, loaded.toolFormat != .qwenXML {
            ToolGrammar.gbnf(for: tools, extraNames: p.grammarToolNames ?? [], format: loaded.toolFormat)
        } else {
            nil
        }
        let inkling = loaded.toolFormat == .inklingJSON
        let trigger: LlamaGeneration.GrammarTrigger = inkling ? .token(ToolGrammar.inklingTriggerToken) : .pattern(ToolGrammar.triggerPattern)
        // Pieces go through a stream so the decode thread never waits on the connection.
        let (pieces, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
        let forwarder = Task {
            let encoder = JSONEncoder()
            for await text in pieces {
                guard let params = try? encoder.encode(TokenNote(requestID: p.requestID, text: text)) else { continue }
                var body = Data("{\"jsonrpc\":\"2.0\",\"method\":\"\(EngineMethod.token)\",\"params\":".utf8)
                body.append(params)
                body.append(UInt8(ascii: "}"))
                try? await connection.notify(encodedBody: body)
            }
        }
        let cancels = cancels
        let id = p.requestID
        let generation = loaded.generation
        let outcome: Result<GenerateResult, Error> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    // The first image of this load creates the projector here, on the generation queue.
                    var vision: VisionSupport?
                    if !imagePaths.isEmpty {
                        vision = projector?.get()
                        if vision == nil { throw ProjectorUnavailable() }
                    }
                    let result = try generation.run(prompt: prompt, sampling: p.sampling, grammar: grammar, grammarTrigger: trigger, translateInkling: inkling, vision: vision, imagePaths: imagePaths, stablePrefix: stablePrefix,
                                                    isCancelled: { cancels.isCancelled(id) },
                                                    emit: { sink.yield($0) })
                    continuation.resume(returning: .success(result))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        sink.finish()
        await forwarder.value  // every piece is queued before the result is
        switch outcome {
        case .success(let result): return .success(Self.encode(result))
        case .failure(let error) where error is ProjectorUnavailable:
            return .failure(Self.projectorFailure)
        case .failure(let error):
            Self.diagnostic("generate failed: \(error)")
            return .failure(JSONRPCError(code: -32003, message: "\(error)"))
        }
    }

    /// The error for a request that carries images when no projector is loaded; nil when the request can go ahead.
    static func imageError(for messages: [WireMessage], canSeeImages: Bool) -> String? {
        !canSeeImages && !imagePaths(in: messages).isEmpty ? "This model can't see images." : nil
    }

    /// Every image path in the messages, in prompt order.
    static func imagePaths(in messages: [WireMessage]) -> [String] {
        messages.flatMap { $0.imagePaths ?? [] }
    }

    private func waitUntilIdle() async {
        if running == nil { return }
        await withCheckedContinuation { idle.append($0) }
    }

    // MARK: - Helpers

    private struct ProjectorUnavailable: Error {}
    private static let projectorFailure = JSONRPCError(code: EngineErrorCode.projectorLoadFailed,
                                                       message: "The model's image support couldn't be loaded.")
    private static let badParams = JSONRPCError(code: -32602, message: "bad params")

    static func diagnostic(_ line: String) {
        FileHandle.standardError.write(Data("bismuth-engine: \(line)\n".utf8))
    }

    private static func encode(_ value: some Encodable) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value), let json = JSONValue.parse(data) else { return .null }
        return json
    }

    private static func decode<T: Decodable>(_ value: JSONValue?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}
