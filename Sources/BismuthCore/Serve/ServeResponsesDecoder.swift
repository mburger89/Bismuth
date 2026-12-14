import Foundation

enum ServeResponsesDecoder {
    static func decode(_ root: JSONValue, images: inout ServeImages) throws -> ServeRequest {
        guard let model = root["model"]?.stringValue, !model.isEmpty else {
            throw ServeError.invalidRequest("The request needs a \"model\".")
        }
        if let prev = root["previous_response_id"], prev != .null { throw ServeError.storedResponses() }
        if let conv = root["conversation"], conv != .null { throw ServeError.storedResponses() }

        var skipped: [String] = []
        var messages: [WireMessage] = []
        var callNames: [String: String] = [:]
        // True while the last message is an assistant one that a following function_call may join.
        var openAssistant = false

        func appendCall(_ call: WireToolCall) {
            if openAssistant, var last = messages.popLast() {
                last.toolCalls = (last.toolCalls ?? []) + [call]
                messages.append(last)
            } else {
                messages.append(WireMessage(role: "assistant", content: "", toolCalls: [call]))
            }
            openAssistant = true
        }

        switch root["input"] {
        case .string(let s)?:
            messages.append(WireMessage(role: "user", content: s))
        case .array(let items)?:
            for item in items {
                let type = item["type"]?.stringValue ?? (item["role"] != nil ? "message" : "untyped")
                switch type {
                case "message":
                    let role = item["role"]?.stringValue ?? "user"
                    var texts: [String] = []
                    var paths: [String] = []
                    if case .string(let s)? = item["content"] {
                        texts.append(s)
                    } else if case .array(let parts)? = item["content"] {
                        for part in parts {
                            switch part["type"]?.stringValue {
                            case "input_text", "output_text", "text":
                                if let t = part["text"]?.stringValue { texts.append(t) }
                            case "input_image":
                                let url = part["image_url"]?.stringValue ?? part["image_url"]?["url"]?.stringValue ?? ""
                                paths.append(try images.write(urlString: url))
                            default: skipped.append("content part \(part["type"]?.stringValue ?? "untyped")")
                            }
                        }
                    }
                    messages.append(WireMessage(role: role, content: texts.joined(separator: "\n"),
                                                imagePaths: paths.isEmpty ? nil : paths))
                    openAssistant = role == "assistant"
                case "function_call":
                    let rawName = item["name"]?.stringValue ?? ""
                    let name = item["namespace"]?.stringValue.map { "\($0)__\(rawName)" } ?? rawName
                    let id = item["call_id"]?.stringValue ?? item["id"]?.stringValue ?? ""
                    callNames[id] = name
                    appendCall(WireToolCall(id: id, name: name, arguments: ServeDecodeCommon.parseArguments(item["arguments"])))
                case "function_call_output":
                    let id = item["call_id"]?.stringValue ?? ""
                    var texts: [String] = []
                    var paths: [String] = []
                    if case .array(let parts)? = item["output"] {
                        for part in parts {
                            switch part["type"]?.stringValue {
                            case "input_text", "output_text", "text":
                                if let t = part["text"]?.stringValue { texts.append(t) }
                            case "input_image":
                                let url = part["image_url"]?.stringValue ?? part["image_url"]?["url"]?.stringValue ?? ""
                                paths.append(try images.write(urlString: url))
                            default: skipped.append("output part \(part["type"]?.stringValue ?? "untyped")")
                            }
                        }
                    } else if let s = item["output"]?.stringValue {
                        texts.append(s)
                    }
                    messages.append(WireMessage(role: "tool", content: texts.joined(separator: "\n"), toolCallID: id,
                                                name: callNames[id], imagePaths: paths.isEmpty ? nil : paths))
                    openAssistant = false
                case "reasoning":
                    break
                default:
                    skipped.append("input item \(type)")
                }
            }
        default:
            throw ServeError.invalidRequest("The request needs an \"input\".")
        }

        var tools: [ToolSpec] = []
        var toolNames: [String: ServeToolName] = [:]
        if case .array(let rawTools)? = root["tools"] {
            for t in rawTools {
                let type = t["type"]?.stringValue ?? "untyped"
                switch type {
                case "function":
                    guard let name = t["name"]?.stringValue else { skipped.append("tool function"); continue }
                    tools.append(ServeDecodeCommon.functionSpec(name: name, description: t["description"]?.stringValue,
                                                                parameters: t["parameters"], exposedName: name))
                case "namespace":
                    let ns = t["name"]?.stringValue ?? ""
                    guard case .array(let inner)? = t["tools"] else { skipped.append("tool namespace"); continue }
                    for f in inner {
                        guard f["type"]?.stringValue == "function", let name = f["name"]?.stringValue else {
                            skipped.append("tool \(ns)/\(f["type"]?.stringValue ?? "untyped")")
                            continue
                        }
                        let exposed = "\(ns)__\(name)"
                        tools.append(ServeDecodeCommon.functionSpec(name: name, description: f["description"]?.stringValue,
                                                                    parameters: f["parameters"], exposedName: exposed))
                        toolNames[exposed] = ServeToolName(name: name, namespace: ns)
                    }
                default:
                    skipped.append("tool \(type)")
                }
            }
        }
        let none = root["tool_choice"]?.stringValue == "none"
        if none { tools = []; toolNames = [:] }

        let instructions = root["instructions"]?.stringValue
        return ServeRequest(
            api: .responses, model: model, messages: ServeDecodeCommon.normalizeSystem(messages, instructions: instructions),
            tools: tools, toolNames: toolNames, stream: root["stream"]?.boolValue ?? false,
            temperature: root["temperature"]?.doubleValue, topP: root["top_p"]?.doubleValue,
            maxTokens: root["max_output_tokens"]?.intValue, seed: ServeDecodeCommon.seed(root["seed"]),
            thinking: ServeDecodeCommon.thinking(fromEffort: root["reasoning"]?["effort"]), toolChoiceNone: none,
            imageDirectory: images.directory, skipped: skipped)
    }
}
