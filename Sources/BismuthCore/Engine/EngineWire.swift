import Foundation

public enum EngineMethod {
    public static let hello = "engine.hello"
    public static let load = "model.load"
    public static let unload = "model.unload"
    public static let generate = "chat.generate"
    public static let cancel = "chat.cancel"
    public static let status = "engine.status"
    /// Notification, not a request.
    public static let token = "chat.token"
    /// Saved chats. `ChatNote`: the turn is over, so the chat is saved in 20 s if nothing else starts.
    public static let turnEnded = "chat.turnEnded"
    /// `ChatNote`: drop the chat's saves, and refuse later ones.
    public static let forget = "chat.forget"
    /// Saves what is due now; answers when it is on disk.
    public static let flush = "chats.flush"
    /// `SavingParams`: stop or go on saving with the loaded model. Off drops what waits.
    public static let saving = "chats.saving"
}

public struct ChatNote: Codable, Sendable, Equatable {
    public var chatID: UUID

    public init(chatID: UUID) {
        self.chatID = chatID
    }
}

public struct SavingParams: Codable, Sendable, Equatable {
    public var on: Bool
    /// With `on`: where to keep them, for a model that was loaded without a folder.
    public var savedChats: SavedChatsParams?

    public init(on: Bool, savedChats: SavedChatsParams? = nil) {
        self.on = on
        self.savedChats = savedChats
    }
}

/// Where the engine keeps read chats, and how much room they may take.
public struct SavedChatsParams: Codable, Sendable, Equatable {
    public var folder: String
    public var limitBytes: Int64

    public init(folder: String, limitBytes: Int64) {
        self.folder = folder
        self.limitBytes = limitBytes
    }
}

/// JSON-RPC error codes the engine uses beyond the standard ones.
public enum EngineErrorCode {
    /// A generate request carried images, but the model's projector could not be loaded (now or on an earlier image
    /// request of this load). The engine is text-only until the next model load.
    public static let projectorLoadFailed = -32004
    /// A decode failed in a way that leaves the load unusable (out of graphics memory, a stuck backend). The engine has
    /// dropped the model; the message is for the user. The next model load starts clean.
    public static let engineNeedsReload = -32005
}

public struct HelloResult: Codable, Sendable {
    /// Currently 1.
    public var protocolVersion: Int
    public var llamaBuild: String

    public init(protocolVersion: Int, llamaBuild: String) {
        self.protocolVersion = protocolVersion
        self.llamaBuild = llamaBuild
    }
}

/// Asks the engine to start the model's MTP layer.
public struct MTPParams: Codable, Sendable, Equatable {
    /// The `mtp-*.gguf` beside the model; nil when the layer is in the model file.
    public var path: String?

    public init(path: String? = nil) {
        self.path = path
    }
}

/// Asks the engine to start a DFlash 2 drafter beside the model.
public struct DFlashParams: Codable, Sendable, Equatable {
    /// The drafter's GGUF file.
    public var path: String

    public init(path: String) {
        self.path = path
    }
}

public struct LoadParams: Codable, Sendable, Equatable {
    public var path: String
    public var contextLength: Int
    public var kvCache: KVCacheType
    /// -1 = all layers.
    public var gpuLayers: Int
    /// The multimodal projector that lets the model see images; nil loads the model text-only.
    public var projectorPath: String?
    /// Nil loads without MTP. Absent on the wire means nil.
    public var mtp: MTPParams?
    /// Nil loads without DFlash 2. Absent on the wire means nil. One drafter runs: DFlash 2 if it can, else what `mtp` asks for.
    public var dflash: DFlashParams?
    /// Nil keeps no chats on disk. Absent on the wire means nil.
    public var savedChats: SavedChatsParams?

    public init(path: String, contextLength: Int, kvCache: KVCacheType, gpuLayers: Int, projectorPath: String? = nil,
                mtp: MTPParams? = nil, dflash: DFlashParams? = nil, savedChats: SavedChatsParams? = nil) {
        self.savedChats = savedChats
        self.dflash = dflash
        self.mtp = mtp
        self.projectorPath = projectorPath
        self.path = path
        self.contextLength = contextLength
        self.kvCache = kvCache
        self.gpuLayers = gpuLayers
    }
}

public struct LoadResult: Codable, Sendable {
    public var loadMilliseconds: Double
    public var contextLength: Int
    public var chatTemplateFallback: Bool
    /// How the loaded model writes tool calls. Absent on the wire means `.generic`.
    public var toolFormat: ToolFormat
    /// Whether the loaded model takes images. Absent on the wire means false.
    public var canSeeImages: Bool
    /// Whether the model's own generation prompt already opens a `<think>` block. Absent on the wire means false.
    public var opensThinking: Bool
    /// The fewest tokens the projector gives an image, when the engine set one (Qwen-VL projectors). Absent on the wire means nil.
    public var imageMinTokens: Int?
    /// Pixels one image token covers on a side, when the projector says (Qwen-VL). Absent on the wire means nil.
    public var imageTokenPixels: Int?
    /// The most tokens the engine gives one image, when it has a cap it knows (the MLX Qwen processors). Absent on the wire means nil.
    public var imageMaxTokens: Int?
    /// True when the engine merges the two frames of a video moment into one chunk (Qwen vision models). Absent on the wire means nil.
    public var mergesVideoFrames: Bool?
    /// Whether the engine started MTP. Absent on the wire means nil.
    public var mtpActive: Bool?
    /// Whether the engine started DFlash 2; nil when it was not asked for, or by an engine that knows nothing of it.
    public var dflashActive: Bool?
    /// Why DFlash 2 was asked for and did not start.
    public var dflashFailure: String?

    public init(loadMilliseconds: Double, contextLength: Int, chatTemplateFallback: Bool,
                toolFormat: ToolFormat = .generic, canSeeImages: Bool = false, opensThinking: Bool = false,
                imageMinTokens: Int? = nil, imageTokenPixels: Int? = nil, imageMaxTokens: Int? = nil,
                mergesVideoFrames: Bool? = nil, mtpActive: Bool? = nil, dflashActive: Bool? = nil, dflashFailure: String? = nil) {
        self.dflashActive = dflashActive
        self.dflashFailure = dflashFailure
        self.mtpActive = mtpActive
        self.imageMaxTokens = imageMaxTokens
        self.mergesVideoFrames = mergesVideoFrames
        self.imageMinTokens = imageMinTokens
        self.imageTokenPixels = imageTokenPixels
        self.canSeeImages = canSeeImages
        self.opensThinking = opensThinking
        self.loadMilliseconds = loadMilliseconds
        self.contextLength = contextLength
        self.chatTemplateFallback = chatTemplateFallback
        self.toolFormat = toolFormat
    }

    private enum CodingKeys: String, CodingKey {
        case loadMilliseconds, contextLength, chatTemplateFallback, toolFormat, canSeeImages, opensThinking, imageMinTokens, imageTokenPixels, imageMaxTokens, mergesVideoFrames, mtpActive, dflashActive, dflashFailure
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        loadMilliseconds = try c.decode(Double.self, forKey: .loadMilliseconds)
        contextLength = try c.decode(Int.self, forKey: .contextLength)
        chatTemplateFallback = try c.decode(Bool.self, forKey: .chatTemplateFallback)
        toolFormat = try c.decodeIfPresent(ToolFormat.self, forKey: .toolFormat) ?? .generic
        canSeeImages = try c.decodeIfPresent(Bool.self, forKey: .canSeeImages) ?? false
        opensThinking = try c.decodeIfPresent(Bool.self, forKey: .opensThinking) ?? false
        imageMinTokens = try c.decodeIfPresent(Int.self, forKey: .imageMinTokens)
        imageTokenPixels = try c.decodeIfPresent(Int.self, forKey: .imageTokenPixels)
        imageMaxTokens = try c.decodeIfPresent(Int.self, forKey: .imageMaxTokens)
        mergesVideoFrames = try c.decodeIfPresent(Bool.self, forKey: .mergesVideoFrames)
        mtpActive = try c.decodeIfPresent(Bool.self, forKey: .mtpActive)
        dflashActive = try c.decodeIfPresent(Bool.self, forKey: .dflashActive)
        dflashFailure = try c.decodeIfPresent(String.self, forKey: .dflashFailure)
    }
}

public struct WireMessage: Codable, Sendable, Equatable {
    /// `system`, `user`, `assistant` or `tool`.
    public var role: String
    public var content: String
    /// Tool calls an assistant message made.
    public var toolCalls: [WireToolCall]?
    /// On a `tool` message: the id of the call it answers.
    public var toolCallID: String?
    /// On a `tool` message: the name of the tool that ran.
    public var name: String?
    /// Absolute paths of images that go to the model as images, in order.
    public var imagePaths: [String]?
    /// Videos that go to the model, in order; an engine places all `imagePaths` pictures before all clips. Each clip is its
    /// moments, a time and one or two frame paths each. Absent on the wire means none.
    public var clips: [[WireMoment]]?
    /// On an assistant message of the current turn: the thinking that step did, passed to the template as
    /// `reasoning_content`. Absent on the wire means nil.
    public var reasoningContent: String?
    /// On a system message: the UTF-8 offset from which the text is not the user's (the MCP catalogue) and control tokens in
    /// it are only text. Absent on the wire means none.
    public var plainTextFrom: Int?

    public init(role: String, content: String, toolCalls: [WireToolCall]? = nil, toolCallID: String? = nil,
                name: String? = nil, imagePaths: [String]? = nil, reasoningContent: String? = nil,
                clips: [[WireMoment]]? = nil, plainTextFrom: Int? = nil) {
        self.plainTextFrom = plainTextFrom
        self.clips = clips
        self.reasoningContent = reasoningContent
        self.imagePaths = imagePaths
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
    }
}

/// One moment of a video on the wire: its time in the video and the paths of its one or two frames.
public struct WireMoment: Codable, Sendable, Equatable {
    public var seconds: Double
    public var paths: [String]

    public init(seconds: Double, paths: [String]) {
        self.seconds = seconds
        self.paths = paths
    }
}

/// A tool call on the wire.
public struct WireToolCall: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var arguments: [String: JSONValue]

    public init(id: String, name: String, arguments: [String: JSONValue]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct Sampling: Codable, Sendable, Equatable {
    public var temperature: Double
    public var topP: Double
    public var topK: Int
    public var minP: Double
    public var seed: UInt32?
    public var maxTokens: Int?
    /// When true the engine never samples an end-of-generation token, so a reply stops only at `maxTokens`, cancel or a
    /// full context. Used by the benchmark for equal work. Absent on the wire means nil (stop at end of text).
    public var ignoreEOS: Bool?
    /// Presence penalty over the last 64 tokens. Absent on the wire means nil; nil, 0 or non-finite means off.
    public var presencePenalty: Double?

    public init(temperature: Double, topP: Double, topK: Int, minP: Double, presencePenalty: Double? = nil,
                seed: UInt32? = nil, maxTokens: Int? = nil, ignoreEOS: Bool? = nil) {
        self.presencePenalty = presencePenalty
        self.ignoreEOS = ignoreEOS
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.seed = seed
        self.maxTokens = maxTokens
    }
}

extension Sampling {
    /// The number of recent tokens the presence penalty covers (llama-server's `repeat_last_n` default). Both engines use it.
    public static let presenceWindow = 64

    /// The presence penalty to apply: on only when finite and above 0, else nil. Both engines use this one rule.
    public var activePresence: Float? {
        guard let p = presencePenalty, p.isFinite, p > 0 else { return nil }
        return Float(p)
    }
}

public struct GenerateParams: Codable, Sendable {
    public var requestID: String
    public var messages: [WireMessage]
    public var sampling: Sampling
    public var thinking: Bool
    /// The tools the model may call; nil sends none.
    public var tools: [ToolSpec]?
    /// When true the engine constrains tool-call output with a grammar.
    public var toolGrammar: Bool?
    /// Names the grammar accepts besides those of `tools`: MCP tools the model may call without looking them up.
    public var grammarToolNames: [String]?
    /// The task card text the engine appends to the newest tool or user message; nil sends none.
    public var taskCard: String?
    /// True asks the template to keep the current turn's reasoning (`preserve_thinking`). Absent on the wire means nil, off.
    public var preserveThinking: Bool?
    /// True asks only for the prompt to be read into the cache and checkpointed: nothing is sampled, the result has 0 generated
    /// tokens, and a model with no checkpoints (or the MLX engine) returns at once without touching its cache. Absent on the
    /// wire means nil, off.
    public var prefillOnly: Bool?
    /// The chat this reply or read-ahead is for. Nil saves nothing, and only a start may be used. Absent on the wire means nil.
    public var chatID: UUID?

    public init(requestID: String, messages: [WireMessage], sampling: Sampling, thinking: Bool,
                tools: [ToolSpec]? = nil, toolGrammar: Bool? = nil, taskCard: String? = nil,
                grammarToolNames: [String]? = nil, preserveThinking: Bool? = nil, prefillOnly: Bool? = nil, chatID: UUID? = nil) {
        self.chatID = chatID
        self.prefillOnly = prefillOnly
        self.preserveThinking = preserveThinking
        self.grammarToolNames = grammarToolNames
        self.taskCard = taskCard
        self.requestID = requestID
        self.messages = messages
        self.sampling = sampling
        self.thinking = thinking
        self.tools = tools
        self.toolGrammar = toolGrammar
    }
}

public struct TokenNote: Codable, Sendable {
    public var requestID: String
    public var text: String

    public init(requestID: String, text: String) {
        self.requestID = requestID
        self.text = text
    }
}

public enum StopReason: String, Codable, Sendable { case endOfText, maxTokens, cancelled, contextFull, error }

public struct GenerateResult: Codable, Sendable, Equatable {
    public var stopReason: StopReason
    public var promptTokens: Int
    public var generatedTokens: Int
    public var timeToFirstTokenMs: Double
    public var tokensPerSecond: Double
    public var promptTokensPerSecond: Double
    /// Prompt tokens served from the engine's KV cache instead of decoded; nil from engines that do not report it.
    public var cachedPromptTokens: Int?
    /// KV cells each image chunk took, in prompt order: one per path of `messages.flatMap { $0.imagePaths ?? [] }` when each
    /// image is one chunk (the app ignores the counts when they do not match the paths); nil for a text-only request or an
    /// engine that does not report it.
    public var imageTokens: [Int]?
    /// KV cells each video moment took, in prompt order over `messages.flatMap { $0.clips ?? [] }.flatMap { $0 }`; nil for a
    /// request without videos or an engine that does not report it.
    public var momentTokens: [Int]?
    /// Tokens MTP guessed, and how many of them were kept; nil from an engine or a reply without MTP.
    public var draftedTokens: Int?
    public var acceptedTokens: Int?
    /// Prompt tokens read from disk instead of by the model. Absent on the wire means nil.
    public var restoredTokens: Int?

    public init(stopReason: StopReason, promptTokens: Int, generatedTokens: Int, timeToFirstTokenMs: Double,
                tokensPerSecond: Double, promptTokensPerSecond: Double, cachedPromptTokens: Int? = nil,
                imageTokens: [Int]? = nil, momentTokens: [Int]? = nil, draftedTokens: Int? = nil,
                acceptedTokens: Int? = nil, restoredTokens: Int? = nil) {
        self.restoredTokens = restoredTokens
        self.draftedTokens = draftedTokens
        self.acceptedTokens = acceptedTokens
        self.momentTokens = momentTokens
        self.imageTokens = imageTokens
        self.stopReason = stopReason
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.timeToFirstTokenMs = timeToFirstTokenMs
        self.tokensPerSecond = tokensPerSecond
        self.promptTokensPerSecond = promptTokensPerSecond
        self.cachedPromptTokens = cachedPromptTokens
    }
}

public struct StatusResult: Codable, Sendable {
    public var residentBytes: UInt64
    public var loadedModelPath: String?

    public init(residentBytes: UInt64, loadedModelPath: String? = nil) {
        self.residentBytes = residentBytes
        self.loadedModelPath = loadedModelPath
    }
}

public enum EngineState: Sendable, Equatable { case stopped, starting, ready, crashed(reason: String) }

public enum GenerateEvent: Sendable { case text(String), finished(GenerateResult) }
