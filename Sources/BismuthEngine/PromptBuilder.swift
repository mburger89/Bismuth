import BismuthCore
import Foundation
import Jinja
import llama

/// Renders chat messages into a prompt with the model's own chat template, run through Jinja. When Jinja cannot render it
/// the builder falls back to `llama_chat_apply_template`, then to ChatML.
public struct PromptBuilder {
    private let template: String?
    private let bosToken: String
    private let eosToken: String
    /// The parsed template, built once so a generate never parses again. nil when there is none or it does not parse.
    private let parsed: Template?
    private let strftimeNow: (@Sendable (String) -> String)?
    /// The format `probe()` settled on; copies of the builder share it.
    private let probed = ProbedFormat()

    private final class ProbedFormat: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ToolFormat?
        private var placement: CardPlacement = .ownMessage
        var format: ToolFormat? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        var cardPlacement: CardPlacement {
            get { lock.lock(); defer { lock.unlock() }; return placement }
            set { lock.lock(); placement = newValue; lock.unlock() }
        }
    }

    /// Where the task card goes: its own final `user` message, or appended to the last message when the model's
    /// template cannot render a `user` message after a tool result.
    public enum CardPlacement: Equatable { case ownMessage, appendedToLast }

    /// What `probe()` settled on. `.ownMessage` before it runs, and on the legacy and ChatML paths.
    public var cardPlacement: CardPlacement { probed.cardPlacement }

    private static let probeCardText = "[Task card probe]"
    private static let probeToolText = "probe-tool-result-7f3a"

    /// `template` is `llama_model_chat_template(model, nil)`. `bosToken` and `eosToken` are the vocab's token texts.
    /// `strftimeNow` replaces the template's `strftime_now`; nil uses the real clock.
    public init(template: String?, bosToken: String = "", eosToken: String = "",
                strftimeNow: (@Sendable (String) -> String)? = nil) {
        self.template = template
        self.bosToken = bosToken
        self.eosToken = eosToken
        self.strftimeNow = strftimeNow
        // The settings transformers renders chat templates with.
        parsed = template.flatMap { try? Template($0, with: .init(lstripBlocks: true, trimBlocks: true)) }
    }

    /// How the model writes tool calls: from its template when Jinja can parse it, else `.generic`.
    /// After `probe()` it is the probed format, so the parser and the prompt always agree.
    public var toolFormat: ToolFormat { probed.format ?? detectedFormat }

    private var detectedFormat: ToolFormat { parsed == nil ? .generic : ToolFormatDetector.detect(template: template) }

    /// Renders a one-message probe once and, when Jinja handled it, a tool-turn probe (user, assistant with one call, tool,
    /// one sample tool). A template that renders plain chat but throws on tool messages gets `.generic`, not its own format.
    /// `opensThinking` is true when the Jinja render of the plain probe (thinking on, generation prompt) ends with `<think>`
    /// once trailing whitespace is trimmed; the ChatML and legacy fallbacks never do.
    func probe() -> (usedFallback: Bool, toolFormat: ToolFormat, opensThinking: Bool) {
        let plain = [WireMessage(role: "user", content: "x")]
        guard let plainRender = renderJinja(plain, tools: nil, thinking: true, addGenerationPrompt: true) else {
            probed.format = .generic
            return (render(plain, thinking: true).usedFallback, .generic, false)
        }
        let opens = plainRender.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("<think>")
        let sample = ToolSpec(name: "probe", description: "Probe.", parameters: .object(["type": .string("object")]),
                              isReadOnly: true, group: .files)
        let turn = [
            WireMessage(role: "user", content: "x"),
            WireMessage(role: "assistant", content: "",
                        toolCalls: [WireToolCall(id: "call_1", name: "probe", arguments: ["a": .string("b")])]),
            WireMessage(role: "tool", content: Self.probeToolText, toolCallID: "call_1", name: "probe"),
        ]
        let works = renderJinja(turn, tools: [sample], thinking: true, addGenerationPrompt: true) != nil
        let format = works ? detectedFormat : .generic
        probed.format = format
        if works {
            let withCard = turn + [WireMessage(role: "user", content: Self.probeCardText)]
            let rendered = renderJinja(withCard, tools: [sample], thinking: true, addGenerationPrompt: true)
            let tail = rendered.flatMap { text in text.range(of: Self.probeToolText).map { text[$0.upperBound...] } }
            probed.cardPlacement = tail?.contains(Self.probeCardText) == true ? .ownMessage : .appendedToLast
        }
        return (false, format, opens)
    }

    /// The prompt with the task card last. `card == nil` renders exactly as `render(_:tools:thinking:)`.
    /// `cardSuffix` runs from the last occurrence of the card's first line to the end of the prompt (the card, its
    /// end-of-turn and the generation prompt), nil without a card. The card never carries images.
    public func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String?)
        -> (prompt: String, usedFallback: Bool, cardSuffix: String?) {
        guard let card else {
            let (prompt, usedFallback) = render(messages, tools: tools, thinking: thinking)
            return (prompt, usedFallback, nil)
        }
        var sent = messages
        if cardPlacement == .appendedToLast, !sent.isEmpty {
            sent[sent.count - 1].content += "\n\n" + card
        } else {
            sent.append(WireMessage(role: "user", content: card))
        }
        let (prompt, usedFallback) = render(sent, tools: tools, thinking: thinking)
        let firstLine = card.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? card
        let suffix = prompt.range(of: firstLine, options: .backwards).map { String(prompt[$0.lowerBound...]) }
        return (prompt, usedFallback, suffix)
    }

    public func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool)
        -> (prompt: String, usedFallback: Bool) {
        if let rendered = renderJinja(messages, tools: tools, thinking: thinking, addGenerationPrompt: true) {
            return (rendered, false)
        }
        // The legacy path: tools go into the system message as text, and the model's `<think>` block is closed by hand.
        let plain = Self.withToolText(messages, tools: tools)
        var prompt: String
        var usedFallback = false
        if let template, let rendered = Self.apply(template, plain) {
            prompt = rendered
        } else {
            prompt = Self.chatML(plain)
            usedFallback = true
        }
        if !thinking, let template, template.contains("<think>") {
            prompt += "<think>\n\n</think>\n\n"
        }
        return (prompt, usedFallback)
    }

    /// The prompt from the Jinja template, nil when there is none, it does not parse or rendering throws.
    func renderJinja(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, addGenerationPrompt: Bool) -> String? {
        guard let parsed else { return nil }
        // A template with no tool syntax of its own gets the tools as text instead.
        let own = toolFormat != .generic
        let sent = own ? messages : Self.withToolText(messages, tools: tools)
        var context: [String: Value] = [
            "messages": .array(sent.map(Self.value)),
            "tools": own ? Self.toolsValue(tools) : .null,
            "add_generation_prompt": .boolean(addGenerationPrompt),
            "enable_thinking": .boolean(thinking),
            "bos_token": .string(bosToken),
            "eos_token": .string(eosToken),
        ]
        // The user's thinking switch for a template that takes an effort level (Inkling 2): off is "none". On leaves the
        // variable undefined, so the template uses its own default.
        if !thinking, let template, template.contains("reasoning_effort") { context["reasoning_effort"] = .string("none") }
        if let strftimeNow {
            context["strftime_now"] = .function { args, _, _ in
                guard case .string(let format)? = args.first else { throw JinjaError.runtime("strftime_now takes a format") }
                return .string(strftimeNow(format))
            }
        }
        return try? parsed.render(context)
    }

    /// The prompt text that a card render shares with the same render without the card: everything before the card turn
    /// begins (the turn opener included, as the next step puts an assistant turn there). It is a prefix of the next
    /// step's prompt, so a checkpoint may sit at its end. nil when the two renders share nothing usable, meaning
    /// "no checkpoint position". Costs one extra render per call.
    public func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String) -> String? {
        let with = render(messages, tools: tools, thinking: thinking, card: card)
        let without = render(messages, tools: tools, thinking: thinking)
        guard !with.usedFallback, !without.usedFallback else { return nil }
        let common = String(zip(with.prompt, without.prompt).prefix { $0 == $1 }.map(\.0))
        return common.isEmpty || common.count >= with.prompt.count ? nil : common
    }

    // MARK: - Image markers

    /// The messages with one `marker + "\n"` per image path at the start of each message's content, so the template
    /// renders them as part of the text; the markers are where the image chunks go.
    /// When any message has images, a literal marker already in a message's content or tool-call arguments (a web page, a
    /// file, pasted text) gets a zero-width space after its first character, so the tokenizer sees only the real markers.
    static func insertingMarkers(_ messages: [WireMessage], marker: String) -> [WireMessage] {
        guard messages.contains(where: { !($0.imagePaths ?? []).isEmpty }) else { return messages }
        let neutral = String(marker.prefix(1)) + "\u{200B}" + String(marker.dropFirst())
        func neutralised(_ text: String) -> String { text.replacingOccurrences(of: marker, with: neutral) }
        func neutralised(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let text): .string(neutralised(text))
            case .array(let items): .array(items.map(neutralised))
            case .object(let fields): .object(fields.mapValues(neutralised))
            default: value
            }
        }
        return messages.map { original in
            var message = original
            message.content = neutralised(message.content)
            message.toolCalls = message.toolCalls?.map { call in
                var call = call
                call.arguments = call.arguments.mapValues(neutralised)
                return call
            }
            guard let paths = message.imagePaths, !paths.isEmpty else { return message }
            var marked = message
            let block = String(repeating: marker + "\n", count: paths.count)
            if message.role == "tool" {
                // A tool result opens with its untrusted-content wrapper line; the image comes after it.
                if let end = message.content.firstIndex(of: "\n") {
                    let split = message.content.index(after: end)
                    marked.content = String(message.content[..<split]) + block + String(message.content[split...])
                } else {
                    marked.content = message.content + "\n" + block
                }
            } else {
                marked.content = block + message.content
            }
            return marked
        }
    }

    // MARK: - Jinja values

    private static func value(_ message: WireMessage) -> Value {
        var object = OrderedDictionary<ObjectKey, Value>()
        object[.string("role")] = .string(message.role)
        object[.string("content")] = .string(message.content)
        if let calls = message.toolCalls, !calls.isEmpty {
            object[.string("tool_calls")] = .array(calls.map { call in
                .object([
                    "type": .string("function"),
                    "id": .string(call.id),
                    "function": .object([
                        "name": .string(call.name),
                        "arguments": value(.object(call.arguments)),
                    ] as OrderedDictionary<String, Value>),
                ] as OrderedDictionary<String, Value>)
            })
        }
        if let id = message.toolCallID { object[.string("tool_call_id")] = .string(id) }
        if let name = message.name { object[.string("name")] = .string(name) }
        return .object(object)
    }

    private static func toolsValue(_ tools: [ToolSpec]?) -> Value {
        guard let tools, !tools.isEmpty else { return .null }
        return .array(tools.map { tool in
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": value(tool.parameters),
                ] as OrderedDictionary<String, Value>),
            ] as OrderedDictionary<String, Value>)
        })
    }

    /// Object keys are sorted, so the same arguments always render to the same prompt and the KV cache prefix holds.
    private static func value(_ json: JSONValue) -> Value {
        switch json {
        case .null: return .null
        case .bool(let b): return .boolean(b)
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 9e15 { return .int(Int(n)) }
            return .double(n)
        case .string(let s): return .string(s)
        case .array(let a): return .array(a.map(value))
        case .object(let o): return .object(o.mapValues(value) as [String: Value])
        }
    }

    // MARK: - Tool text

    /// The tool-calling instructions for a model whose template has no tool syntax of its own.
    static func toolPrompt(_ tools: [ToolSpec]) -> String {
        let lines = tools.map { tool in
            "{\"name\":\(json(.string(tool.name))),\"description\":\(json(.string(tool.description))),\"parameters\":\(json(tool.parameters))}"
        }
        return """
        You can call tools. To call one, reply with exactly:
        <tool_call>
        {"name": "<tool name>", "arguments": {<arguments as JSON>}}
        </tool_call>
        Available tools:
        <tools>
        \(lines.joined(separator: "\n"))
        </tools>
        """
    }

    /// The messages for a model that gets tools as text: the instructions join the system message (one is added when
    /// missing), tool results become user messages and an assistant's calls become `<tool_call>` text.
    static func withToolText(_ messages: [WireMessage], tools: [ToolSpec]?) -> [WireMessage] {
        var out = messages.map { message -> WireMessage in
            switch message.role {
            case "tool":
                return WireMessage(role: "user", content: "<tool_response>\n\(message.content)\n</tool_response>")
            case "assistant":
                guard let calls = message.toolCalls, !calls.isEmpty else { return WireMessage(role: "assistant", content: message.content) }
                let text = calls.map { call in
                    "<tool_call>\n{\"name\": \(json(.string(call.name))), \"arguments\": \(json(.object(call.arguments)))}\n</tool_call>"
                }.joined(separator: "\n")
                return WireMessage(role: "assistant", content: message.content.isEmpty ? text : message.content + "\n" + text)
            default:
                return message
            }
        }
        guard let tools, !tools.isEmpty else { return out }
        let prompt = toolPrompt(tools)
        if let first = out.first, first.role == "system" {
            out[0] = WireMessage(role: "system", content: first.content.isEmpty ? prompt : first.content + "\n\n" + prompt)
        } else {
            out.insert(WireMessage(role: "system", content: prompt), at: 0)
        }
        return out
    }

    private static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Legacy path

    static func chatML(_ messages: [WireMessage]) -> String {
        var out = ""
        for message in messages { out += "<|im_start|>\(message.role)\n\(message.content)<|im_end|>\n" }
        return out + "<|im_start|>assistant\n"
    }

    /// Two passes over `llama_chat_apply_template`: the first learns the length, the second fills a buffer of that size.
    /// nil when llama.cpp does not recognise the template.
    private static func apply(_ template: String, _ messages: [WireMessage]) -> String? {
        let roles = messages.map { strdup($0.role) }
        let contents = messages.map { strdup($0.content) }
        defer {
            roles.forEach { free($0) }
            contents.forEach { free($0) }
        }
        var chat = (0..<messages.count).map { llama_chat_message(role: UnsafePointer(roles[$0]), content: UnsafePointer(contents[$0])) }
        let total = messages.reduce(0) { $0 + $1.role.utf8.count + $1.content.utf8.count }
        var capacity = max(256, 2 * total)
        var buffer = [CChar](repeating: 0, count: capacity)
        var length = Int(llama_chat_apply_template(template, &chat, chat.count, true, &buffer, Int32(capacity)))
        if length < 0 { return nil }
        if length > capacity {
            capacity = length
            buffer = [CChar](repeating: 0, count: capacity)
            length = Int(llama_chat_apply_template(template, &chat, chat.count, true, &buffer, Int32(capacity)))
            if length < 0 || length > capacity { return nil }
        }
        return buffer.withUnsafeBufferPointer { raw in
            String(decoding: UnsafeRawBufferPointer(start: raw.baseAddress, count: length), as: UTF8.self)
        }
    }
}
