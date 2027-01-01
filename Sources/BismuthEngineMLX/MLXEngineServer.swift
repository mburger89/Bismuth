import BismuthCore
import BismuthEngineCommon
import Foundation

/// The MLX helper process's JSON-RPC server. stdout carries only RPC frames; diagnostics go to stderr and never include
/// prompts or replies.
public enum MLXEngineServer {
    /// Serves stdin/stdout until stdin closes, then exits.
    public static func run() async -> Never {
        await EngineHost.run(MLXEngineState())
    }
}

actor MLXEngineState: EngineBackend {
    private static let prefix = "bismuth-engine-mlx"
    private nonisolated let cancels = CancelFlags()
    private var loaded: MLXLoadedModel?
    private var running: String?

    private nonisolated let tasks = GenerateTasks()

    /// Cancels the flag (checked between tokens) and the generating task (checked between prefill chunks).
    nonisolated func requestCancel(_ id: String) { cancels.cancel(id); tasks.cancel(id) }
    nonisolated func registerPending(_ id: String) { cancels.register(id) }

    func handle(_ method: String, _ params: JSONValue?, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        switch method {
        case EngineMethod.hello:
            return .success(EngineReply.encode(HelloResult(protocolVersion: 1, llamaBuild: "mlx-swift-lm 3.33")))
        case EngineMethod.load:
            guard let p: LoadParams = EngineReply.decode(params) else { return .failure(EngineReply.badParams) }
            return await load(p)
        case EngineMethod.unload:
            await shutdown()
            MLXMemory.release()
            return .success(.null)
        case EngineMethod.status:
            return .success(EngineReply.encode(StatusResult(residentBytes: EngineReply.residentBytes(), loadedModelPath: loaded?.path)))
        case EngineMethod.generate:
            guard let p: GenerateParams = EngineReply.decode(params) else {
                if let id = params?["requestID"]?.stringValue { cancels.finish(id) }
                return .failure(EngineReply.badParams)
            }
            return await generate(p, connection: connection)
        default:
            return .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "Method not found: \(method)"))
        }
    }

    func shutdown() async {
        loaded = nil
    }

    private func generate(_ p: GenerateParams, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        guard let loaded else {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32001, message: "no model loaded"))
        }
        // The MLX engine has no checkpoints: a read of the next prompt returns at once and touches nothing.
        if p.prefillOnly == true {
            cancels.finish(p.requestID)
            return .success(EngineReply.encode(GenerateResult(stopReason: .maxTokens, promptTokens: 0, generatedTokens: 0,
                                                              timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)))
        }
        guard running == nil else {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32002, message: "a generation is already running"))
        }
        if let message = EngineReply.imageError(for: p.messages, canSeeImages: loaded.canSeeImages) {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32003, message: message))
        }
        running = p.requestID
        defer {
            running = nil
            cancels.finish(p.requestID)
        }
        let request = MLXPrompt(p, controlTokens: loaded.controlTokens, renderer: loaded.renderer, media: loaded.mediaPlan)
        let (sink, forwarder) = TokenForwarder.start(requestID: p.requestID, connection: connection)
        let cancels = cancels
        let id = p.requestID
        let sampling = p.sampling
        let inkling = loaded.toolFormat == .inklingJSON
        let work = Task.detached {
            try await MLXGeneration.generate(
                loaded, prompt: request.prompt, mark: request.mark, inputs: request.inputs, sampling: sampling, inkling: inkling,
                isCancelled: { cancels.isCancelled(id) }, emit: { sink.yield($0) })
        }
        tasks.set(id, work)
        if cancels.isCancelled(id) { work.cancel() }
        let outcome: Result<GenerateResult, Error> = await work.result
        tasks.remove(id)
        sink.finish()
        await forwarder.value
        switch outcome {
        case .success(let result): return .success(EngineReply.encode(result))
        case .failure(let error):
            // A picture's file name is the user's; keep it out of stderr.
            EngineReply.diagnostic(error is MLXPictureError ? "a picture or video frame couldn't be read" : "generate failed: \(error)", prefix: Self.prefix)
            return .failure(JSONRPCError(code: -32003, message: "\(error)"))
        }
    }

    private func load(_ p: LoadParams) async -> Result<JSONValue, JSONRPCError> {
        await shutdown()
        MLXMemory.configure()
        let started = ContinuousClock.now
        do {
            let model = try await MLXModelLoader.load(path: p.path, requestedContext: p.contextLength)
            let probe = model.renderer.probe()
            loaded = model
            let ms = started.duration(to: .now).seconds * 1000
            EngineReply.diagnostic("loaded in \(Int(ms)) ms, context \(model.contextLength), template fallback \(probe.usedFallback)", prefix: Self.prefix)
            return .success(EngineReply.encode(LoadResult(loadMilliseconds: ms, contextLength: model.contextLength,
                                                          chatTemplateFallback: probe.usedFallback,
                                                          toolFormat: probe.toolFormat.appFormat, canSeeImages: model.canSeeImages,
                                                          opensThinking: probe.opensThinking,
                                                          imageMinTokens: model.imageMinTokens,
                                                          imageTokenPixels: model.imageTokenPixels,
                                                          imageMaxTokens: model.imageMaxTokens,
                                                          mergesVideoFrames: model.canSeeImages ? model.vision?.mergesVideoFrames : nil)))
        } catch {
            EngineReply.diagnostic("load failed: \(error)", prefix: Self.prefix)
            return .failure(JSONRPCError(code: -32000, message: "\(error)"))
        }
    }
}

/// A request as the model gets it. The text of its control tokens is marked first and the picture markers go in after,
/// so the markers Bismuth writes stay whole. Markers go in only when there are pictures or clips.
struct MLXPrompt {
    let prompt: String
    /// Where the prompt is cut before it is tokenised; nil when no text holds a control token's.
    let mark: Unicode.Scalar?
    let inputs: [EngineReply.MediaInput]

    init(_ p: GenerateParams, controlTokens: ControlTokenGuard, renderer: PromptRenderer,
         media: ([WireMessage]) -> MLXPictures.Plan) {
        let guarded = controlTokens.protect(messages: p.messages, tools: p.tools, card: p.taskCard)
        let plan = media(guarded.messages)
        prompt = renderer.render(plan.messages, tools: guarded.tools, thinking: p.thinking,
                                 preserveThinking: p.preserveThinking == true, card: guarded.card).prompt
        mark = guarded.mark
        inputs = plan.inputs
    }
}

/// The running generate tasks by request id, so a cancel can stop a prefill between chunks.
final class GenerateTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: Task<GenerateResult, Error>] = [:]
    func set(_ id: String, _ task: Task<GenerateResult, Error>) { lock.lock(); tasks[id] = task; lock.unlock() }
    func remove(_ id: String) { lock.lock(); tasks[id] = nil; lock.unlock() }
    func cancel(_ id: String) { lock.lock(); let t = tasks[id]; lock.unlock(); t?.cancel() }
}

/// MLXLMCommon has a GenerateResult of its own; files that import it use this name.
typealias EngineGenerateResult = GenerateResult
