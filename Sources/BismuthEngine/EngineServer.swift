import BismuthCore
import BismuthEngineCommon
import Darwin
import Foundation

/// The helper process's JSON-RPC server: loads GGUF models with llama.cpp and streams tokens. stdout carries only RPC
/// frames; diagnostics go to stderr and never include prompts or replies.
public enum EngineServer {
    /// Serves stdin/stdout until stdin closes, then exits.
    public static func run() async -> Never {
        await EngineHost.run(EngineState())
    }
}

actor EngineState: EngineBackend {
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
        /// The image-token minimum the projector is created with (Qwen-VL projectors); nil when it has none.
        var imageMinTokens: Int?
        /// Pixels one image token covers on a side (Qwen-VL projectors); nil when unknown.
        var imageTokenPixels: Int?
        /// Whether the projector merges a video moment's two frames into one chunk (from its header, so known at load).
        var mergesVideoFrames = false
    }

    private nonisolated let cancels = CancelFlags()
    private let queue = DispatchQueue(label: "bismuth.engine.generate", qos: .userInitiated)
    private var loaded: Loaded?
    private var running: String?
    /// The user-facing message of the decode failure that dropped the load; requests answer with it until the next load.
    private var needsReload: String?
    private var idle: [CheckedContinuation<Void, Never>] = []

    nonisolated func requestCancel(_ id: String) { cancels.cancel(id) }
    /// Called before the generate request is handed to the actor, so a cancel that follows right behind it is not lost.
    nonisolated func registerPending(_ id: String) { cancels.register(id) }

    func handle(_ method: String, _ params: JSONValue?, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        switch method {
        case EngineMethod.hello:
            return .success(EngineReply.encode(HelloResult(protocolVersion: 1, llamaBuild: LlamaRuntime.buildInfo)))
        case EngineMethod.load:
            guard let p: LoadParams = EngineReply.decode(params) else { return .failure(EngineReply.badParams) }
            return await load(p)
        case EngineMethod.unload:
            await shutdown()
            return .success(.null)
        case EngineMethod.status:
            return .success(EngineReply.encode(StatusResult(residentBytes: EngineReply.residentBytes(), loadedModelPath: loaded?.path)))
        case EngineMethod.generate:
            guard let p: GenerateParams = EngineReply.decode(params) else {
                // The id was registered at dispatch; without a decodable request nothing else will clear it.
                if let id = params?["requestID"]?.stringValue { cancels.finish(id) }
                return .failure(EngineReply.badParams)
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
        needsReload = nil
    }

    private func load(_ p: LoadParams) async -> Result<JSONValue, JSONRPCError> {
        await shutdown()
        let started = ContinuousClock.now
        // Loading blocks for seconds (disk, Metal): keep it off the cooperative pool.
        let result: Result<Loaded, Error> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    LlamaRuntime.beginLoad()
                    let model = try LlamaModel(path: p.path, gpuLayers: p.gpuLayers)
                    let generation = try LlamaGeneration(model: model, contextLength: p.contextLength, kvCache: p.kvCache)
                    // The projector itself loads on the first image request; here only its header is checked.
                    var projector: LazyLoad<VisionSupport>?
                    var imageMinTokens: Int?
                    var imageTokenPixels: Int?
                    var mergesVideo = false
                    if let path = p.projectorPath, !path.isEmpty {
                        if ProjectorCheck.isProjector(path: path) {
                            let type = ProjectorCheck.projectorType(path: path)
                            imageMinTokens = ProjectorTokens.minimumImageTokens(projectorType: type)
                            imageTokenPixels = ProjectorTokens.tokenPixels(projectorType: type, patchSize: ProjectorCheck.patchSize(path: path))
                            mergesVideo = ProjectorTokens.mergesVideoFrames(projectorType: type)
                            projector = LazyLoad { VisionSupport(projectorPath: path, model: model) }
                        } else {
                            Self.diagnostic("projector is not a valid projector file; model stays text-only")
                        }
                    }
                    continuation.resume(returning: .success(Loaded(model: model, generation: generation,
                                                                   prompts: PromptBuilder(template: model.chatTemplate, bosToken: model.bosToken,
                                                                                          eosToken: model.eosToken), path: p.path,
                                                                   projector: projector, imageMinTokens: imageMinTokens,
                                                                   imageTokenPixels: imageTokenPixels, mergesVideoFrames: mergesVideo)))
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
            return .success(EngineReply.encode(LoadResult(loadMilliseconds: ms, contextLength: new.generation.contextLength,
                                                   chatTemplateFallback: fallback,
                                                   toolFormat: format.appFormat, canSeeImages: new.projector != nil,
                                                   opensThinking: opensThinking, imageMinTokens: new.imageMinTokens,
                                                   imageTokenPixels: new.imageTokenPixels,
                                                   mergesVideoFrames: new.projector == nil ? nil : new.mergesVideoFrames)))
        }
    }

    // MARK: - Generate

    private func generate(_ p: GenerateParams, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError> {
        guard let loaded else {
            cancels.finish(p.requestID)
            if let needsReload { return .failure(JSONRPCError(code: EngineErrorCode.engineNeedsReload, message: needsReload)) }
            return .failure(JSONRPCError(code: -32001, message: "no model loaded"))
        }
        // A read of the next prompt means nothing to a model without checkpoints: it returns at once and leaves its cache alone.
        if p.prefillOnly == true, !loaded.generation.needsCheckpoints {
            cancels.finish(p.requestID)
            return .success(EngineReply.encode(GenerateResult(stopReason: .maxTokens, promptTokens: 0, generatedTokens: 0,
                                                              timeToFirstTokenMs: 0, tokensPerSecond: 0, promptTokensPerSecond: 0)))
        }
        guard running == nil else {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32002, message: "a generation is already running"))
        }
        if let message = EngineReply.imageError(for: p.messages, canSeeImages: loaded.projector != nil) {
            cancels.finish(p.requestID)
            return .failure(JSONRPCError(code: -32003, message: message))
        }
        let inputs = EngineReply.mediaInputs(in: p.messages, merging: loaded.mergesVideoFrames)
        if !inputs.isEmpty, loaded.projector?.hasFailed == true {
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
        let sent = projector == nil ? p.messages : PromptBuilder.insertingMarkers(p.messages, marker: VisionSupport.defaultMarker,
                                                                                clipFrames: loaded.mergesVideoFrames ? 2 : 1)
        let (prompt, usedFallback, _) = loaded.prompts.render(sent, tools: p.tools, thinking: p.thinking,
                                                          preserveThinking: p.preserveThinking == true, card: p.taskCard)
        // Only a hybrid model's engine uses it (to checkpoint before the card). An image prompt's engine counts the text after the last marker.
        let stablePrefix = p.taskCard.flatMap { card in
            loaded.generation.needsCheckpoints
                ? loaded.prompts.stablePrefix(sent, tools: p.tools, thinking: p.thinking,
                                                preserveThinking: p.preserveThinking == true, card: card) : nil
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
        let (sink, forwarder) = TokenForwarder.start(requestID: p.requestID, connection: connection)
        let cancels = cancels
        let id = p.requestID
        let generation = loaded.generation
        let outcome: Result<GenerateResult, Error> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    // The first image of this load creates the projector here, on the generation queue.
                    var vision: VisionSupport?
                    if !inputs.isEmpty {
                        vision = projector?.get()
                        if vision == nil { throw ProjectorUnavailable() }
                    }
                    let result = try generation.run(prompt: prompt, sampling: p.sampling, grammar: grammar, grammarTrigger: trigger, translateInkling: inkling, vision: vision, inputs: inputs, stablePrefix: stablePrefix,
                                                    prefillOnly: p.prefillOnly == true,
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
        case .success(let result): return .success(EngineReply.encode(result))
        case .failure(let error) where error is ProjectorUnavailable:
            return .failure(Self.projectorFailure)
        case .failure(let error as EngineNeedsReload):
            Self.diagnostic("generate failed, model dropped: \(error)")
            self.loaded = nil
            needsReload = error.message
            return .failure(JSONRPCError(code: EngineErrorCode.engineNeedsReload, message: error.message))
        case .failure(let error):
            Self.diagnostic("generate failed: \(error)")
            return .failure(JSONRPCError(code: -32003, message: "\(error)"))
        }
    }

    static func imageError(for messages: [WireMessage], canSeeImages: Bool) -> String? {
        EngineReply.imageError(for: messages, canSeeImages: canSeeImages)
    }

    static func imagePaths(in messages: [WireMessage]) -> [String] { EngineReply.imagePaths(in: messages) }

    private func waitUntilIdle() async {
        if running == nil { return }
        await withCheckedContinuation { idle.append($0) }
    }

    // MARK: - Helpers

    private struct ProjectorUnavailable: Error {}
    private static let projectorFailure = JSONRPCError(code: EngineErrorCode.projectorLoadFailed,
                                                       message: "The model's image support couldn't be loaded.")

    static func diagnostic(_ line: String) {
        EngineReply.diagnostic(line, prefix: "bismuth-engine")
    }
}
