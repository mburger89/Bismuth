import Foundation

public enum ServeAPI: Sendable { case chatCompletions, responses }

/// A tool a client sent inside a namespace: `name` is its own name, `namespace` the group it came in (nil for a plain tool).
public struct ServeToolName: Sendable, Equatable {
    public var name: String
    public var namespace: String?

    public init(name: String, namespace: String?) {
        self.name = name
        self.namespace = namespace
    }
}

/// One model request from an API client, in the shape both APIs are reduced to.
public struct ServeRequest: Sendable {
    public var api: ServeAPI
    public var model: String
    public var messages: [WireMessage]
    public var tools: [ToolSpec]
    /// Exposed tool name to the original, for tools that arrived inside a `namespace`.
    public var toolNames: [String: ServeToolName]
    public var stream: Bool
    public var includeUsage: Bool
    public var temperature: Double?
    public var topP: Double?
    /// Chat Completions `presence_penalty`; the Responses API has no such field.
    public var presencePenalty: Double?
    public var maxTokens: Int?
    public var seed: UInt32?
    /// Nil means the model's saved setting.
    public var thinking: Bool?
    public var toolChoiceNone: Bool
    /// The per-request folder the images were written to. The caller deletes it when the request ends.
    public var imageDirectory: URL?
    /// What the decoder ignored, for the activity log, such as `input item additional_tools`.
    public var skipped: [String]

    public init(api: ServeAPI, model: String, messages: [WireMessage] = [], tools: [ToolSpec] = [],
                toolNames: [String: ServeToolName] = [:], stream: Bool = false, includeUsage: Bool = false,
                temperature: Double? = nil, topP: Double? = nil, maxTokens: Int? = nil, seed: UInt32? = nil,
                presencePenalty: Double? = nil, thinking: Bool? = nil, toolChoiceNone: Bool = false, imageDirectory: URL? = nil,
                skipped: [String] = []) {
        self.api = api
        self.model = model
        self.messages = messages
        self.tools = tools
        self.toolNames = toolNames
        self.stream = stream
        self.includeUsage = includeUsage
        self.temperature = temperature
        self.topP = topP
        self.presencePenalty = presencePenalty
        self.maxTokens = maxTokens
        self.seed = seed
        self.thinking = thinking
        self.toolChoiceNone = toolChoiceNone
        self.imageDirectory = imageDirectory
        self.skipped = skipped
    }
}

public enum ServeRequestDecoder {
    /// Reduces a request body to a `ServeRequest`. Images are written under `imageRoot`. Throws `ServeError` only.
    public static func decode(_ body: Data, api: ServeAPI, imageRoot: URL) throws -> ServeRequest {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: body), case .object = root else {
            throw ServeError.invalidRequest("The request body must be a JSON object.")
        }
        var images = ServeImages(root: imageRoot)
        do {
            switch api {
            case .chatCompletions: return try ServeChatCompletionsDecoder.decode(root, images: &images)
            case .responses: return try ServeResponsesDecoder.decode(root, images: &images)
            }
        } catch {
            images.discard()
            if let serveError = error as? ServeError { throw serveError }
            throw ServeError.invalidRequest("Bismuth could not read the request: \(error.localizedDescription)")
        }
    }
}

/// Pieces both decoders share.
enum ServeDecodeCommon {
    /// Leading system and developer messages (and any `instructions`) become one `system` message. A later one becomes a
    /// `user` message, because chat templates reject a system message that is not first.
    static func normalizeSystem(_ messages: [WireMessage], instructions: String? = nil) -> [WireMessage] {
        var lead: [String] = []
        if let instructions, !instructions.isEmpty { lead.append(instructions) }
        var rest: [WireMessage] = []
        var started = false
        for var m in messages {
            if m.role == "system" || m.role == "developer" {
                if !started {
                    if !m.content.isEmpty { lead.append(m.content) }
                    continue
                }
                m.role = "user"
            } else {
                started = true
            }
            rest.append(m)
        }
        if lead.isEmpty { return rest }
        return [WireMessage(role: "system", content: lead.joined(separator: "\n\n"))] + rest
    }

    static func parseArguments(_ value: JSONValue?) -> [String: JSONValue] {
        switch value {
        case .object(let o): return o
        case .string(let s):
            if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
            if let data = s.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: data),
               case .object(let o) = v { return o }
            return ["_raw": .string(s)]
        case .none, .null: return [:]
        default: return [:]
        }
    }

    static func thinking(fromEffort effort: JSONValue?) -> Bool? {
        guard let e = effort?.stringValue?.lowercased(), !e.isEmpty else { return nil }
        return !(e == "none" || e == "minimal")
    }

    static func functionSpec(name: String, description: String?, parameters: JSONValue?, exposedName: String) -> ToolSpec {
        ToolSpec(name: exposedName, description: description ?? "",
                 parameters: parameters ?? .object(["type": .string("object"), "properties": .object([:])]),
                 isReadOnly: false, group: .chat)
    }

    static func seed(_ v: JSONValue?) -> UInt32? {
        guard let n = v?.intValue, n >= 0, n <= Int(UInt32.max) else { return nil }
        return UInt32(n)
    }
}
