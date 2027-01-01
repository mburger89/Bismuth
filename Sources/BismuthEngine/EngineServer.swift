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
        /// Why DFlash 2 was asked for and does not run.
        var dflashFailure: String?
        /// What it was loaded with, to open a store when saving is switched on later.
        var params: LoadParams?
        /// Where this load's chats are kept; nil for one that keeps none.
        var savedChats: SavedChats?
    }

    /// What one load saves with.
    struct SavedChats: Sendable {
        var store: SavedChatStore
        var key: SaveKey
        var limitBytes: Int
    }

    private nonisolated let cancels = CancelFlags()
    private let queue: DispatchQueue
    private let saver: ChatSaver
    private var loaded: Loaded?
    private var running: String?
    /// The user-facing message of the decode failure that dropped the load; requests answer with it until the next load.
    private var needsReload: String?
    private var idle: [CheckedContinuation<Void, Never>] = []

    init() {
        let queue = DispatchQueue(label: "bismuth.engine.generate", qos: .userInitiated)
        let writer = DispatchQueue(label: "bismuth.engine.save", qos: .utility)
        self.queue = queue
        saver = ChatSaver(ChatSaver.Environment(
            onGeneration: { work in queue.async(execute: work) },
            background: { work in writer.async(execute: work) },
            after: { delay, action in
                // Cancelling is safe from any thread.
                nonisolated(unsafe) let item = DispatchWorkItem(block: action)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay.seconds, execute: item)
                return { item.cancel() }
            },
            hasMemory: { ChatSaver.hasMemory($0) }))
    }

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
        case EngineMethod.turnEnded, EngineMethod.forget:
            guard let note: ChatNote = EngineReply.decode(params) else { return .failure(EngineReply.badParams) }
            if method == EngineMethod.forget { saver.forget(note.chatID) } else { saver.turnEnded(note.chatID) }
            return .success(.null)
        case EngineMethod.flush:
            await flushSaves(within: nil)
            return .success(.null)
        case EngineMethod.saving:
            guard let p: SavingParams = EngineReply.decode(params) else { return .failure(EngineReply.badParams) }
            if let loaded, loaded.savedChats == nil, let folder = Self.storeToOpen(p) { openSavedChats(folder) }
            let gate = OneShotGate()
            saver.setOn(p.on) { gate.open() }
            await gate.wait()
            return .success(.null)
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
        // The chat in memory is saved before its model goes; what takes longer is dropped.
        await flushSaves(within: 5)
        saver.load(nil)
    }

    /// Saves what is due and waits for it to be written.
    private func flushSaves(within seconds: Double?) async {
        let gate = OneShotGate()
        saver.flush { gate.open() }
        if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { gate.open() } }
        await gate.wait()
    }

    private func load(_ p: LoadParams) async -> Result<JSONValue, JSONRPCError> {
        await shutdown()
        let started = ContinuousClock.now
        // Loading blocks for seconds (disk, Metal): keep it off the cooperative pool.
        let result: Result<Loaded, Error> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    LlamaRuntime.beginLoad()
                    let environment = ProcessInfo.processInfo.environment
                    let dflash = Self.dflashRequest(p.dflash, environment: environment)
                    let (model, generation, failure) = try Self.loadDrafting(
                        path: p.path, mtp: Self.mtpRequest(p.mtp, environment: environment), dflash: dflash.params?.path,
                        load: { try LlamaModel(path: $0, gpuLayers: p.gpuLayers, loadMTP: $1) },
                        make: { model, setup in
                            var (wantsMTP, mtpFile, draft) = (false, LlamaModel?.none, LlamaModel?.none)
                            switch setup {
                            case .none: break
                            case .mtp(let file): (wantsMTP, mtpFile) = (true, file)
                            case .dflash(let model): draft = model
                            }
                            let generation = try LlamaGeneration(model: model, contextLength: p.contextLength, kvCache: p.kvCache,
                                                                 wantsMTP: wantsMTP, mtpFile: mtpFile, dflashModel: draft)
                            return (generation, generation.dflashFailure)
                        })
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
                                                                   imageTokenPixels: imageTokenPixels, mergesVideoFrames: mergesVideo,
                                                                   dflashFailure: failure ?? dflash.reason)))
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
            new.params = p
            loaded = new
            openSavedChats(p.savedChats)
            let ms = started.duration(to: .now).seconds * 1000
            let mtpActive = p.mtp.map { _ in new.generation.mtp != nil }
            Self.diagnostic("loaded in \(Int(ms)) ms, context \(new.generation.contextLength), template fallback \(fallback)"
                + (mtpActive == true ? ", MTP on" : "") + (new.generation.dflash != nil ? ", DFlash 2 on" : ""))
            return .success(EngineReply.encode(LoadResult(loadMilliseconds: ms, contextLength: new.generation.contextLength,
                                                   chatTemplateFallback: fallback,
                                                   toolFormat: format.appFormat, canSeeImages: new.projector != nil,
                                                   opensThinking: opensThinking, imageMinTokens: new.imageMinTokens,
                                                   imageTokenPixels: new.imageTokenPixels,
                                                   mergesVideoFrames: new.projector == nil ? nil : new.mergesVideoFrames,
                                                   mtpActive: mtpActive,
                                                   dflashActive: p.dflash.map { _ in new.generation.dflash != nil },
                                                   dflashFailure: p.dflash == nil ? nil : new.dflashFailure)))
        }
    }

    /// The store a `chats.saving` asks for, for a model that has none yet.
    static func storeToOpen(_ p: SavingParams) -> SavedChatsParams? { p.on ? p.savedChats : nil }

    /// Opens the loaded model's store where `params` says and gives the saver its model.
    private func openSavedChats(_ params: SavedChatsParams?) {
        let saved = loaded.flatMap { loaded in
            params.flatMap { Self.savedChats($0, loaded: loaded) }
        }
        loaded?.savedChats = saved
        saver.load(saved.flatMap { saved in loaded.map { Self.source(saved, generation: $0.generation) } })
    }

    /// Where this load keeps chats; nil when its state can't be cut.
    private static func savedChats(_ params: SavedChatsParams, loaded: Loaded) -> SavedChats? {
        let (model, generation) = (loaded.model, loaded.generation)
        guard let p = loaded.params, !model.hasSlidingWindow else { return nil }
        // The running drafter's file; the model's own for a layer in it.
        let drafter = generation.dflash != nil ? p.dflash?.path : generation.mtp != nil ? p.mtp?.path ?? p.path : nil
        // The library names only its version, not its build, so the pinned build is in the key too.
        let build = "b\(SeqState.supportedBuild) \(LlamaRuntime.buildInfo)"
        guard let key = try? SaveKey.make(model: URL(fileURLWithPath: p.path), kvCache: p.kvCache, build: build,
                                          drafter: drafter.map { URL(fileURLWithPath: $0) },
                                          projector: loaded.projector == nil ? nil : p.projectorPath.map { URL(fileURLWithPath: $0) },
                                          contextLength: model.scalesWithContext ? generation.contextLength : nil) else { return nil }
        let folder = URL(fileURLWithPath: params.folder, isDirectory: true)
        let store = SavedChatStore(folder: folder, limitBytes: params.limitBytes) { freeSpace(of: folder) }
        return SavedChats(store: store, key: key, limitBytes: Int(clamping: params.limitBytes))
    }

    /// The free space on `folder`'s volume, read anew each time: a URL keeps the values it was once asked for.
    static func freeSpace(of folder: URL) -> Int64 {
        // The folder may not be there yet; its volume is its parent's.
        var url = URL(fileURLWithPath: folder.path)
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) {
            let length = url.path.utf8.count
            url.deleteLastPathComponent()
            // An empty or relative path has no root to reach: it stops here.
            if url.path.utf8.count >= length { break }
        }
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    private static func source(_ saved: SavedChats, generation: LlamaGeneration) -> ChatSaver.Source {
        let (store, key) = (saved.store, saved.key)
        return ChatSaver.Source(checkpoints: generation.needsCheckpoints, limitBytes: saved.limitBytes,
                                offer: { kept, chat in generation.saveOffer(kept, chat: chat, key: key) },
                                drop: { generation.dropHeldPoints() },
                                store: { try store.save($0, chat: $1, key: key) },
                                onDisk: { store.hasSave(chat: $0, key: key) })
    }

    /// The MTP layer to start: what the app asked for, or none when `BISMUTH_ENGINE_MTP=0` (1 to 7 fix how far it
    /// guesses: `DraftPlanner.fixedCount`).
    static func mtpRequest(_ asked: MTPParams?, environment: [String: String]) -> MTPParams? {
        environment["BISMUTH_ENGINE_MTP"] == "0" ? nil : asked
    }

    /// DFlash 2 as asked, or none and why when `BISMUTH_ENGINE_MTP=0` turns both drafters off.
    static func dflashRequest(_ asked: DFlashParams?, environment: [String: String]) -> (params: DFlashParams?, reason: String?) {
        guard asked != nil, environment["BISMUTH_ENGINE_MTP"] == "0" else { return (asked, nil) }
        return (nil, "turned off by BISMUTH_ENGINE_MTP=0")
    }

    /// What a context is made with.
    enum DraftSetup<Model> {
        case none
        case mtp(file: Model?)
        case dflash(Model)
    }

    /// Loads the model and makes its context with at most one drafter: DFlash 2 (`dflash` is its file) if it starts, beside a
    /// model loaded without its MTP layer; else what `mtp` asks for, which loads the model again; else none. Nothing tried with
    /// DFlash 2 fails the load, since a Mac may hold the model alone but not beside the drafter: only the attempt without it
    /// does. `make` returns why a DFlash 2 drafter did not start, its context then having none.
    static func loadDrafting<Model, Generation>(path: String, mtp: MTPParams?, dflash: String?, load: (String, Bool) throws -> Model,
                                                make: (Model, DraftSetup<Model>) throws -> (Generation, String?)) throws
        -> (model: Model, generation: Generation, dflashFailure: String?) {
        var failure: String?
        if let dflash {
            // Everything this attempt loads is local to it, so it is all freed before the model is loaded again.
            do {
                let draft = try load(dflash, false)
                let model = try load(path, false)
                let (generation, refused) = try make(model, .dflash(draft))
                if refused == nil || mtp == nil { return (model, generation, refused) }
                failure = refused
            } catch {
                diagnostic("\(BenchDFlash.offPrefix): \(error)")
                failure = "\(error)"
            }
            // What the failed attempt logged must not be read as the cause of a later failure.
            LlamaRuntime.beginLoad()
        }
        let (model, mtpFile, wantsMTP) = try loadModels(path: path, mtp: mtp, load: load)
        let generation = try make(model, wantsMTP ? .mtp(file: mtpFile) : .none).0
        return (model, generation, failure)
    }

    /// The model, and the MTP file's model when `mtp` names one. A failure to load MTP never fails the load: the model
    /// comes back without it. A built-in layer loads with the model, so then a failed load is tried once more without it.
    /// `load` takes a path and `loadMTP`.
    static func loadModels<Model>(path: String, mtp: MTPParams?, load: (String, Bool) throws -> Model) throws
        -> (model: Model, mtpFile: Model?, wantsMTP: Bool) {
        guard let mtp else { return (try load(path, false), nil, false) }
        if let filePath = mtp.path {
            let file: Model
            do {
                file = try load(filePath, true)
            } catch {
                diagnostic("\(BenchMTP.offPrefix): \(error)")
                LlamaRuntime.beginLoad()
                return (try load(path, false), nil, false)
            }
            return (try load(path, false), file, true)
        }
        do {
            return (try load(path, true), nil, true)
        } catch {
            LlamaRuntime.beginLoad()
            let model = try load(path, false)
            diagnostic("\(BenchMTP.offPrefix): \(error)")  // only now: a model that loads neither way is not an MTP problem
            return (model, nil, false)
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
        let guarded = Self.guarded(loaded.model.controlTokens, messages: p.messages, tools: p.tools, card: p.taskCard,
                                   marker: projector == nil ? nil : VisionSupport.defaultMarker,
                                   clipFrames: loaded.mergesVideoFrames ? 2 : 1)
        let sent = guarded.messages
        let (prompt, usedFallback, _) = loaded.prompts.render(sent, tools: guarded.tools, thinking: p.thinking,
                                                          preserveThinking: p.preserveThinking == true, card: guarded.card)
        // Only a hybrid model's engine uses it (to checkpoint before the card). An image prompt's engine counts the text after the last marker.
        let stablePrefix = guarded.card.flatMap { card in
            loaded.generation.needsCheckpoints
                ? loaded.prompts.stablePrefix(sent, tools: guarded.tools, thinking: p.thinking,
                                                preserveThinking: p.preserveThinking == true, card: card) : nil
        }
        if usedFallback, !loaded.loggedFallback {
            self.loaded?.loggedFallback = true
            Self.diagnostic("prompt rendered with the ChatML fallback; template of \((loaded.path as NSString).lastPathComponent) failed")
        }
        let chat = p.chatID
        let kind: ChatSaver.Prompt = p.prefillOnly == true ? .readAhead : p.messages.last?.role == "user" ? .first : .later
        var saving: SaveTarget?
        if let saved = loaded.savedChats, saver.isOn {
            // A second render, to find where the instructions and tools end: only when the generation asks for it.
            var probe: (@Sendable () -> String)?
            if chat != nil, kind != .later, let other = LlamaGeneration.startProbe(sent) {
                // Never used by two at once: until this request is answered, another generate is refused before it renders,
                // and a load builds a builder of its own.
                nonisolated(unsafe) let prompts = loaded.prompts
                probe = {
                    prompts.render(other, tools: guarded.tools, thinking: p.thinking, preserveThinking: p.preserveThinking == true,
                                   card: guarded.card).prompt
                }
            }
            saving = SaveTarget(store: saved.store, key: saved.key, chat: chat, limitBytes: saved.limitBytes, startProbe: probe,
                                 mark: guarded.mark)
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
        let saver = saver
        let target = saving
        let outcome: Result<GenerateResult, Error> = await withCheckedContinuation { continuation in
            queue.async {
                var reading = false
                do {
                    // The first image of this load creates the projector here, on the generation queue.
                    var vision: VisionSupport?
                    if !inputs.isEmpty {
                        vision = projector?.get()
                        if vision == nil { throw ProjectorUnavailable() }
                    }
                    // Saves another chat first; what a turn's second prompt would replace is noted before it does.
                    let keepTurnStart = saver.starts(chat, kind)
                    reading = true
                    generation.saving = target
                    if kind == .first { generation.turnStart = nil }
                    if keepTurnStart { generation.keepTurnStart() }
                    let result = try generation.run(prompt: prompt, sampling: p.sampling, grammar: grammar, grammarTrigger: trigger, translateInkling: inkling, vision: vision, inputs: inputs, stablePrefix: stablePrefix,
                                                    prefillOnly: p.prefillOnly == true, chat: chat,
                                                    mark: guarded.mark, isCancelled: { cancels.isCancelled(id) },
                                                    emit: { sink.yield($0) })
                    saver.ends(kind, finished: result.stopReason != .cancelled, failed: false)
                    continuation.resume(returning: .success(result))
                } catch {
                    if reading { saver.ends(kind, finished: false, failed: true) }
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
            saver.load(nil)
            needsReload = error.message
            return .failure(JSONRPCError(code: EngineErrorCode.engineNeedsReload, message: error.message))
        case .failure(let error):
            Self.diagnostic("generate failed: \(error)")
            return .failure(JSONRPCError(code: -32003, message: "\(error)"))
        }
    }

    /// What a request's prompts are rendered from: the text of control tokens marked first, then, when a `marker` is given,
    /// the real picture markers. The other way round would cut those too.
    static func guarded(_ guardian: ControlTokenGuard, messages: [WireMessage], tools: [ToolSpec]?, card: String?,
                        marker: String?, clipFrames: Int) -> ControlTokenGuard.Request {
        var request = guardian.protect(messages: messages, tools: tools, card: card)
        if let marker {
            request.messages = PromptBuilder.insertingMarkers(request.messages, marker: marker, clipFrames: clipFrames)
        }
        return request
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
