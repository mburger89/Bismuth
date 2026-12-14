public enum EngineMethod {
    public static let hello = "engine.hello"
    public static let load = "model.load"
    public static let unload = "model.unload"
    public static let generate = "chat.generate"
    public static let cancel = "chat.cancel"
    public static let status = "engine.status"
    /// Notification, not a request.
    public static let token = "chat.token"
}

/// JSON-RPC error codes the engine uses beyond the standard ones.
public enum EngineErrorCode {
    /// A generate request carried images, but the model's projector could not be loaded (now or on an earlier image
    /// request of this load). The engine is text-only until the next model load.
    public static let projectorLoadFailed = -32004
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

public struct LoadParams: Codable, Sendable, Equatable {
    public var path: String
    public var contextLength: Int
    public var kvCache: KVCacheType
    /// -1 = all layers.
    public var gpuLayers: Int
    /// The multimodal projector that lets the model see images; nil loads the model text-only.
    public var projectorPath: String?

    public init(path: String, contextLength: Int, kvCache: KVCacheType, gpuLayers: Int, projectorPath: String? = nil) {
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

    public init(loadMilliseconds: Double, contextLength: Int, chatTemplateFallback: Bool,
                toolFormat: ToolFormat = .generic, canSeeImages: Bool = false, opensThinking: Bool = false) {
        self.canSeeImages = canSeeImages
        self.opensThinking = opensThinking
        self.loadMilliseconds = loadMilliseconds
        self.contextLength = contextLength
        self.chatTemplateFallback = chatTemplateFallback
        self.toolFormat = toolFormat
    }

    private enum CodingKeys: String, CodingKey {
        case loadMilliseconds, contextLength, chatTemplateFallback, toolFormat, canSeeImages, opensThinking
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        loadMilliseconds = try c.decode(Double.self, forKey: .loadMilliseconds)
        contextLength = try c.decode(Int.self, forKey: .contextLength)
        chatTemplateFallback = try c.decode(Bool.self, forKey: .chatTemplateFallback)
        toolFormat = try c.decodeIfPresent(ToolFormat.self, forKey: .toolFormat) ?? .generic
        canSeeImages = try c.decodeIfPresent(Bool.self, forKey: .canSeeImages) ?? false
        opensThinking = try c.decodeIfPresent(Bool.self, forKey: .opensThinking) ?? false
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

    public init(role: String, content: String, toolCalls: [WireToolCall]? = nil, toolCallID: String? = nil,
                name: String? = nil, imagePaths: [String]? = nil) {
        self.imagePaths = imagePaths
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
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

    public init(temperature: Double, topP: Double, topK: Int, minP: Double, seed: UInt32? = nil, maxTokens: Int? = nil,
                ignoreEOS: Bool? = nil) {
        self.ignoreEOS = ignoreEOS
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.seed = seed
        self.maxTokens = maxTokens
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
    /// The task card text the engine places after the messages; nil sends none.
    public var taskCard: String?

    public init(requestID: String, messages: [WireMessage], sampling: Sampling, thinking: Bool,
                tools: [ToolSpec]? = nil, toolGrammar: Bool? = nil, taskCard: String? = nil,
                grammarToolNames: [String]? = nil) {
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

    public init(stopReason: StopReason, promptTokens: Int, generatedTokens: Int, timeToFirstTokenMs: Double,
                tokensPerSecond: Double, promptTokensPerSecond: Double, cachedPromptTokens: Int? = nil) {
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
