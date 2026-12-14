import Foundation

/// Writes a reply as OpenAI Responses server-sent events (`stream: true`) or one `response` body.
public struct ServeResponsesEncoder {
    private enum Open { case none, reasoning, message }

    private let model: String
    private let stream: Bool
    private let toolNames: [String: ServeToolName]
    private let created: Int
    /// True when the client sent the token cap; a cap from Bismuth's own model setting ends the response as completed.
    private let capSetByClient: Bool
    private let id: String
    private var seq = 0
    private var open = Open.none
    private var openID = ""
    private var openText = ""
    /// Finished output items as JSON, in the order they were produced.
    private var output: [String] = []

    public init(model: String, stream: Bool, toolNames: [String: ServeToolName], created: Int,
                capSetByClient: Bool = true) {
        self.capSetByClient = capSetByClient
        self.model = model
        self.stream = stream
        self.toolNames = toolNames
        self.created = created
        id = ServeIDs.make("resp_")
    }

    // MARK: framing

    private mutating func event(_ type: String, _ body: String, into out: inout String) {
        guard stream else { return }
        out += "event: \(type)\ndata: {\"type\":\"\(type)\",\"sequence_number\":\(seq),\(body)}\n\n"
        seq += 1
    }

    private func responseObject(status: String, output: [String], extra: String = "") -> String {
        "{\"id\":\(ServeJSON.quote(id)),\"object\":\"response\",\"created_at\":\(created),\"status\":\"\(status)\",\"model\":\(ServeJSON.quote(model)),\"output\":[\(output.joined(separator: ","))]\(extra)}"
    }

    private static func usage(_ r: GenerateResult) -> String {
        ",\"usage\":{\"input_tokens\":\(r.promptTokens),\"input_tokens_details\":{\"cached_tokens\":\(r.cachedPromptTokens ?? 0)},\"output_tokens\":\(r.generatedTokens),\"total_tokens\":\(r.promptTokens + r.generatedTokens)}"
    }

    public mutating func opening() -> Data {
        guard stream else { return Data() }
        var out = ""
        let r = responseObject(status: "in_progress", output: [])
        event("response.created", "\"response\":\(r)", into: &out)
        event("response.in_progress", "\"response\":\(r)", into: &out)
        return Data(out.utf8)
    }

    // MARK: items

    private func messageItem(status: String, text: String?) -> String {
        let content = text.map { "[{\"type\":\"output_text\",\"text\":\(ServeJSON.quote($0)),\"annotations\":[]}]" } ?? "[]"
        return "{\"id\":\(ServeJSON.quote(openID)),\"type\":\"message\",\"status\":\"\(status)\",\"role\":\"assistant\",\"content\":\(content)}"
    }

    private func reasoningItem(text: String?) -> String {
        let content = text.map { "[{\"type\":\"reasoning_text\",\"text\":\(ServeJSON.quote($0))}]" } ?? "[]"
        return "{\"id\":\(ServeJSON.quote(openID)),\"type\":\"reasoning\",\"summary\":[],\"content\":\(content),\"encrypted_content\":null}"
    }

    private mutating func closeOpen(into out: inout String) {
        let index = output.count
        switch open {
        case .none: return
        case .reasoning:
            let item = reasoningItem(text: openText)
            event("response.output_item.done", "\"output_index\":\(index),\"item\":\(item)", into: &out)
            output.append(item)
        case .message:
            let part = "{\"type\":\"output_text\",\"text\":\(ServeJSON.quote(openText)),\"annotations\":[]}"
            event("response.output_text.done",
                  "\"item_id\":\(ServeJSON.quote(openID)),\"output_index\":\(index),\"content_index\":0,\"text\":\(ServeJSON.quote(openText))", into: &out)
            event("response.content_part.done",
                  "\"item_id\":\(ServeJSON.quote(openID)),\"output_index\":\(index),\"content_index\":0,\"part\":\(part)", into: &out)
            let item = messageItem(status: "completed", text: openText)
            event("response.output_item.done", "\"output_index\":\(index),\"item\":\(item)", into: &out)
            output.append(item)
        }
        open = .none
        openText = ""
    }

    public mutating func encode(_ delta: ServeDelta) -> Data {
        var out = ""
        switch delta {
        case .thinking(let t):
            if open != .reasoning {
                closeOpen(into: &out)
                open = .reasoning
                openID = ServeIDs.make("rs_")
                event("response.output_item.added",
                      "\"output_index\":\(output.count),\"item\":{\"id\":\(ServeJSON.quote(openID)),\"type\":\"reasoning\",\"summary\":[],\"content\":[],\"encrypted_content\":null}", into: &out)
            }
            openText += t
            event("response.reasoning_text.delta",
                  "\"item_id\":\(ServeJSON.quote(openID)),\"output_index\":\(output.count),\"content_index\":0,\"delta\":\(ServeJSON.quote(t))", into: &out)
        case .text(let t):
            if open != .message {
                closeOpen(into: &out)
                open = .message
                openID = ServeIDs.make("msg_")
                event("response.output_item.added", "\"output_index\":\(output.count),\"item\":\(messageItem(status: "in_progress", text: nil))", into: &out)
                event("response.content_part.added",
                      "\"item_id\":\(ServeJSON.quote(openID)),\"output_index\":\(output.count),\"content_index\":0,\"part\":{\"type\":\"output_text\",\"text\":\"\",\"annotations\":[]}", into: &out)
            }
            openText += t
            event("response.output_text.delta",
                  "\"item_id\":\(ServeJSON.quote(openID)),\"output_index\":\(output.count),\"content_index\":0,\"delta\":\(ServeJSON.quote(t))", into: &out)
        case .toolCall(let call):
            closeOpen(into: &out)
            let index = output.count
            let itemID = ServeIDs.make("fc_")
            let mapped = toolNames[call.name]
            let name = mapped?.name ?? call.name
            let ns = mapped?.namespace.map { ",\"namespace\":\(ServeJSON.quote($0))" } ?? ""
            let args = ServeJSON.arguments(call.arguments)
            func item(status: String, arguments: String) -> String {
                "{\"id\":\(ServeJSON.quote(itemID)),\"type\":\"function_call\",\"status\":\"\(status)\",\"call_id\":\(ServeJSON.quote(call.id)),\"name\":\(ServeJSON.quote(name)),\"arguments\":\(ServeJSON.quote(arguments))\(ns)}"
            }
            event("response.output_item.added", "\"output_index\":\(index),\"item\":\(item(status: "in_progress", arguments: ""))", into: &out)
            event("response.function_call_arguments.done",
                  "\"item_id\":\(ServeJSON.quote(itemID)),\"output_index\":\(index),\"name\":\(ServeJSON.quote(name)),\"arguments\":\(ServeJSON.quote(args))", into: &out)
            let done = item(status: "completed", arguments: args)
            event("response.output_item.done", "\"output_index\":\(index),\"item\":\(done)", into: &out)
            output.append(done)
        }
        return Data(out.utf8)
    }

    public mutating func finish(_ end: ServeFinish) -> Data {
        var out = ""
        closeOpen(into: &out)
        switch end {
        case .completed(let r):
            if r.stopReason == .maxTokens, capSetByClient {
                return terminal("response.incomplete", status: "incomplete", result: r,
                                extra: ",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}", prefix: out)
            }
            return terminal("response.completed", status: "completed", result: r, extra: "", prefix: out)
        case .stoppedInBismuth(let r):
            return terminal("response.incomplete", status: "incomplete", result: r,
                            extra: ",\"incomplete_details\":{\"reason\":\"interrupted\"}", prefix: out)
        case .failed(let error):
            if !stream { return error.body() }
            let err = ",\"error\":{\"code\":\(ServeJSON.quote(error.code)),\"message\":\(ServeJSON.quote(error.message))}"
            return terminal("response.failed", status: "failed", result: nil, extra: err, prefix: out)
        }
    }

    private mutating func terminal(_ type: String, status: String, result: GenerateResult?, extra: String, prefix: String) -> Data {
        var out = prefix
        let r = responseObject(status: status, output: output, extra: extra + (result.map(Self.usage) ?? ""))
        if !stream { return Data(r.utf8) }
        event(type, "\"response\":\(r)", into: &out)
        return Data(out.utf8)
    }
}
