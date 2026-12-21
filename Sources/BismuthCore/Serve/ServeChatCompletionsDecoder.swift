import Foundation

enum ServeChatCompletionsDecoder {
    static func decode(_ root: JSONValue, images: inout ServeImages) throws -> ServeRequest {
        guard let model = root["model"]?.stringValue, !model.isEmpty else {
            throw ServeError.invalidRequest("The request needs a \"model\".")
        }
        guard case .array(let rawMessages)? = root["messages"] else {
            throw ServeError.invalidRequest("The request needs a \"messages\" array.")
        }
        if let prev = root["previous_response_id"], prev != .null { throw ServeError.storedResponses() }
        var skipped: [String] = []
        var messages: [WireMessage] = []
        var callNames: [String: String] = [:]
        for raw in rawMessages {
            let role = raw["role"]?.stringValue ?? ""
            switch role {
            case "system", "developer":
                messages.append(WireMessage(role: role, content: text(raw["content"])))
            case "user":
                var paths: [String] = []
                var texts: [String] = []
                if case .array(let parts)? = raw["content"] {
                    for part in parts {
                        switch part["type"]?.stringValue {
                        case "text": if let t = part["text"]?.stringValue { texts.append(t) }
                        case "image_url":
                            let url = part["image_url"]?["url"]?.stringValue ?? part["image_url"]?.stringValue ?? ""
                            paths.append(try images.write(urlString: url))
                        default: skipped.append("content part \(part["type"]?.stringValue ?? "untyped")")
                        }
                    }
                } else {
                    texts.append(text(raw["content"]))
                }
                messages.append(WireMessage(role: "user", content: texts.joined(separator: "\n"),
                                            imagePaths: paths.isEmpty ? nil : paths))
            case "assistant":
                var calls: [WireToolCall] = []
                if case .array(let rawCalls)? = raw["tool_calls"] {
                    for c in rawCalls {
                        let id = c["id"]?.stringValue ?? ""
                        let name = c["function"]?["name"]?.stringValue ?? ""
                        calls.append(WireToolCall(id: id, name: name,
                                                  arguments: ServeDecodeCommon.parseArguments(c["function"]?["arguments"])))
                        callNames[id] = name
                    }
                }
                messages.append(WireMessage(role: "assistant", content: text(raw["content"]),
                                            toolCalls: calls.isEmpty ? nil : calls))
            case "tool":
                let id = raw["tool_call_id"]?.stringValue
                messages.append(WireMessage(role: "tool", content: text(raw["content"]), toolCallID: id,
                                            name: id.flatMap { callNames[$0] }))
            default:
                skipped.append("message role \(role.isEmpty ? "untyped" : role)")
            }
        }

        var tools: [ToolSpec] = []
        if case .array(let rawTools)? = root["tools"] {
            for t in rawTools {
                let type = t["type"]?.stringValue ?? "untyped"
                guard type == "function", let fn = t["function"], let name = fn["name"]?.stringValue else {
                    skipped.append("tool \(type)")
                    continue
                }
                tools.append(ServeDecodeCommon.functionSpec(name: name, description: fn["description"]?.stringValue,
                                                            parameters: fn["parameters"], exposedName: name))
            }
        }
        let none = root["tool_choice"]?.stringValue == "none"
        if none { tools = [] }

        var thinking = ServeDecodeCommon.thinking(fromEffort: root["reasoning_effort"])
        if thinking == nil, let b = root["chat_template_kwargs"]?["enable_thinking"]?.boolValue { thinking = b }

        return ServeRequest(
            api: .chatCompletions, model: model, messages: ServeDecodeCommon.normalizeSystem(messages), tools: tools,
            stream: root["stream"]?.boolValue ?? false,
            includeUsage: root["stream_options"]?["include_usage"]?.boolValue ?? false,
            temperature: root["temperature"]?.doubleValue, topP: root["top_p"]?.doubleValue,
            maxTokens: (root["max_completion_tokens"] ?? root["max_tokens"])?.intValue,
            seed: ServeDecodeCommon.seed(root["seed"]),
            presencePenalty: root["presence_penalty"]?.doubleValue.map { min(max($0, 0), 2) }, thinking: thinking, toolChoiceNone: none,
            imageDirectory: images.directory, skipped: skipped)
    }

    private static func text(_ v: JSONValue?) -> String {
        switch v {
        case .string(let s): return s
        case .array(let parts):
            return parts.compactMap { $0["type"]?.stringValue == "text" || $0["type"] == nil ? $0["text"]?.stringValue : nil }
                .joined(separator: "\n")
        default: return ""
        }
    }
}
