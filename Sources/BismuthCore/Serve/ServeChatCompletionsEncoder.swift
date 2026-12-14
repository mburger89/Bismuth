import Foundation

/// Writes a reply as OpenAI Chat Completions chunks (`stream: true`) or one `chat.completion` body.
public struct ServeChatCompletionsEncoder {
    private let model: String
    private let stream: Bool
    private let includeUsage: Bool
    private let created: Int
    private let id: String
    /// `data: {"id":…,"created":…,"model":…,` — the part of every chunk that never changes.
    private let head: String
    private var callCount = 0
    // Non-streaming accumulation.
    private var reasoning = ""
    private var content = ""
    private var callObjects: [String] = []

    /// Chat Completions has no namespaces, so `toolNames` is accepted for symmetry and calls keep their exposed name.
    public init(model: String, stream: Bool, includeUsage: Bool, toolNames: [String: ServeToolName], created: Int) {
        self.model = model
        self.stream = stream
        self.includeUsage = includeUsage
        self.created = created
        id = ServeIDs.make("chatcmpl-")
        head = "data: {\"id\":\(ServeJSON.quote(id)),\"object\":\"chat.completion.chunk\",\"created\":\(created),\"model\":\(ServeJSON.quote(model)),"
    }

    private func chunk(delta: String, finish: String = "null") -> Data {
        Data("\(head)\"choices\":[{\"index\":0,\"delta\":\(delta),\"finish_reason\":\(finish)}]}\n\n".utf8)
    }

    private static func usage(_ r: GenerateResult) -> String {
        "{\"prompt_tokens\":\(r.promptTokens),\"completion_tokens\":\(r.generatedTokens),\"total_tokens\":\(r.promptTokens + r.generatedTokens),\"prompt_tokens_details\":{\"cached_tokens\":\(r.cachedPromptTokens ?? 0)}}"
    }

    public func opening() -> Data {
        stream ? chunk(delta: "{\"role\":\"assistant\",\"content\":\"\"}") : Data()
    }

    public mutating func encode(_ delta: ServeDelta) -> Data {
        switch delta {
        case .thinking(let t):
            if !stream { reasoning += t; return Data() }
            return chunk(delta: "{\"reasoning_content\":\(ServeJSON.quote(t))}")
        case .text(let t):
            if !stream { content += t; return Data() }
            return chunk(delta: "{\"content\":\(ServeJSON.quote(t))}")
        case .toolCall(let call):
            let index = callCount
            callCount += 1
            let fn = "\"id\":\(ServeJSON.quote(call.id)),\"type\":\"function\",\"function\":{\"name\":\(ServeJSON.quote(call.name)),\"arguments\":\(ServeJSON.quote(ServeJSON.arguments(call.arguments)))}"
            if !stream { callObjects.append("{\(fn)}"); return Data() }
            return chunk(delta: "{\"tool_calls\":[{\"index\":\(index),\(fn)}]}")
        }
    }

    public mutating func finish(_ end: ServeFinish) -> Data {
        var result: GenerateResult?
        var reason = "stop"
        switch end {
        case .failed(let error):
            if !stream { return error.body() }
            return Data("data: ".utf8) + error.body() + Data("\n\ndata: [DONE]\n\n".utf8)
        case .completed(let r):
            result = r
            if r.stopReason == .maxTokens { reason = "length" }
        case .stoppedInBismuth(let r):
            result = r
        }
        if callCount > 0 { reason = "tool_calls" }
        if stream {
            var out = chunk(delta: "{}", finish: ServeJSON.quote(reason))
            if includeUsage, let result {
                out += Data("\(head)\"choices\":[],\"usage\":\(Self.usage(result))}\n\n".utf8)
            }
            out += Data("data: [DONE]\n\n".utf8)
            return out
        }
        var message = "{\"role\":\"assistant\",\"content\":\(content.isEmpty && callCount > 0 ? "null" : ServeJSON.quote(content))"
        if !reasoning.isEmpty { message += ",\"reasoning_content\":\(ServeJSON.quote(reasoning))" }
        if !callObjects.isEmpty { message += ",\"tool_calls\":[\(callObjects.joined(separator: ","))]" }
        message += "}"
        var body = "{\"id\":\(ServeJSON.quote(id)),\"object\":\"chat.completion\",\"created\":\(created),\"model\":\(ServeJSON.quote(model)),\"choices\":[{\"index\":0,\"message\":\(message),\"finish_reason\":\(ServeJSON.quote(reason))}]"
        if let result { body += ",\"usage\":\(Self.usage(result))" }
        body += "}"
        return Data(body.utf8)
    }
}
