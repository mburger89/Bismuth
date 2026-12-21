import BismuthCore
import Foundation
import Jinja

package typealias LegacyTemplateRender = @Sendable (_ template: String, _ messages: [WireMessage]) -> String?

/// Renders chat messages into a prompt with the model's own chat template, run through Jinja. When Jinja cannot render it
/// the renderer tries the engine's legacy hook (GGUF passes `llama_chat_apply_template`), then ChatML.
package struct PromptRenderer {
    private let template: String?
    private let bosToken: String
    private let eosToken: String
    /// The parsed template, built once so a generate never parses again. nil when there is none or it does not parse.
    private let parsed: Template?
    private let strftimeNow: (@Sendable (String) -> String)?
    private let legacyRender: LegacyTemplateRender?
    /// What Thinking off sends as `reasoning_effort`, nil when the template takes no effort level. Decided once at init.
    private let effortWhenOff: String?
    /// The format `probe()` settled on; copies of the builder share it.
    private let probed = ProbedFormat()

    private final class ProbedFormat: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ToolFormat?
        private var effort: String?
        /// The word for Thinking off that `probe()` confirmed renders; nil until then.
        var effortWord: String? {
            get { lock.lock(); defer { lock.unlock() }; return effort }
            set { lock.lock(); effort = newValue; lock.unlock() }
        }
        var format: ToolFormat? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    private static let probeToolText = "probe-tool-result-7f3a"

    /// `template` is `llama_model_chat_template(model, nil)`. `bosToken` and `eosToken` are the vocab's token texts.
    /// `strftimeNow` replaces the template's `strftime_now`; nil uses the real clock.
    /// `legacyRender` is tried when Jinja cannot render; nil goes straight to ChatML.
    package init(template: String?, bosToken: String = "", eosToken: String = "",
                 strftimeNow: (@Sendable (String) -> String)? = nil, legacyRender: LegacyTemplateRender? = nil) {
        self.template = template
        self.bosToken = bosToken
        self.eosToken = eosToken
        self.strftimeNow = strftimeNow
        self.legacyRender = legacyRender
        effortWhenOff = Self.effortWordForOff(template)
        // The settings transformers renders chat templates with.
        parsed = template.flatMap { try? Template($0, with: .init(lstripBlocks: true, trimBlocks: true)) }
    }

    /// The template's own word for "no reasoning effort". A template that names `'off'` or `"off"` on a line that also
    /// names `reasoning_effort` (Qwen4 lists it among its allowed efforts and rejects any other word alongside
    /// `enable_thinking=false`) gets "off"; any other template that mentions `reasoning_effort` (Inkling 2) gets "none".
    /// A line scan is enough: both templates validate the variable on one line.
    package static func effortWordForOff(_ template: String?) -> String? {
        guard let template, template.contains("reasoning_effort") else { return nil }
        let namesOff = template.split(separator: "\n").contains { line in
            line.contains("reasoning_effort") && (line.contains("'off'") || line.contains("\"off\""))
        }
        return namesOff ? "off" : "none"
    }

    /// The line scan is a first guess for the word Thinking off sends. This renders once with it and, when the template
    /// throws, once with the other word ("off" or "none"); the first that renders is kept (the guess when neither does).
    private func confirmEffortWord(_ plain: [WireMessage]) {
        guard let guess = effortWhenOff else { return }
        for word in [guess, guess == "off" ? "none" : "off"] {
            if renderJinja(plain, tools: nil, thinking: false, addGenerationPrompt: true, effortWord: word) != nil {
                probed.effortWord = word
                return
            }
        }
    }

    /// How the model writes tool calls: from its template when Jinja can parse it, else `.generic`.
    /// After `probe()` it is the probed format, so the parser and the prompt always agree.
    package var toolFormat: ToolFormat { probed.format ?? detectedFormat }

    private var detectedFormat: ToolFormat { parsed == nil ? .generic : ToolFormatDetector.detect(template: template) }

    /// Renders a one-message probe once and, when Jinja handled it, a tool-turn probe (user, assistant with one call, tool,
    /// one sample tool). A template that renders plain chat but throws on tool messages gets `.generic`, not its own format.
    /// `opensThinking` is true when the Jinja render of the plain probe (thinking on, generation prompt) ends with `<think>`
    /// once trailing whitespace is trimmed; the ChatML and legacy fallbacks never do.
    package func probe() -> (usedFallback: Bool, toolFormat: ToolFormat, opensThinking: Bool) {
        let plain = [WireMessage(role: "user", content: "x")]
        confirmEffortWord(plain)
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
        return (false, format, opens)
    }

    /// The prompt with the task card at the end of the newest `tool` or `user` message, so the template's last-query index
    /// stays on the real turn and the prefix before the card stays stable. It becomes its own final `user` message only
    /// when no such message exists, and never goes inside an assistant message (after Continue on a loop-guard pause the
    /// last message is the model's own partial reply). `card == nil` renders exactly as `render(_:tools:thinking:)`.
    /// `cardSuffix` runs from the last occurrence of the card's first line to the end of the prompt (the card, its
    /// end-of-turn and the generation prompt), nil without a card. The card never carries images.
    package func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false,
                        card: String?) -> (prompt: String, usedFallback: Bool, cardSuffix: String?) {
        guard let card else {
            let (prompt, usedFallback) = render(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking)
            return (prompt, usedFallback, nil)
        }
        var sent = messages
        if let at = sent.lastIndex(where: { $0.role == "tool" || $0.role == "user" }) {
            sent[at].content += "\n\n" + card
        } else {
            sent.append(WireMessage(role: "user", content: card))
        }
        let (prompt, usedFallback) = render(sent, tools: tools, thinking: thinking, preserveThinking: preserveThinking)
        let firstLine = card.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? card
        let suffix = prompt.range(of: firstLine, options: .backwards).map { String(prompt[$0.lowerBound...]) }
        return (prompt, usedFallback, suffix)
    }

    package func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool, preserveThinking: Bool = false)
        -> (prompt: String, usedFallback: Bool) {
        if let rendered = renderJinja(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking,
                                      addGenerationPrompt: true) {
            return (rendered, false)
        }
        // The legacy path: tools go into the system message as text, and the model's `<think>` block is closed by hand.
        let plain = Self.withToolText(messages, tools: tools)
        var prompt: String
        var usedFallback = false
        if let template, let rendered = legacyRender?(template, plain) {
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
    package func renderJinja(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false,
                             addGenerationPrompt: Bool, effortWord: String? = nil) -> String? {
        if let rendered = renderJinjaOnce(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking,
                                          addGenerationPrompt: addGenerationPrompt, effortWord: effortWord) {
            return rendered
        }
        // A template that rejects `reasoning_content` or `preserve_thinking` renders once more without both, so it never
        // falls to the legacy or ChatML path because of them.
        guard preserveThinking || messages.contains(where: { !($0.reasoningContent ?? "").isEmpty }) else { return nil }
        var bare = messages
        for i in bare.indices { bare[i].reasoningContent = nil }
        return renderJinjaOnce(bare, tools: tools, thinking: thinking, preserveThinking: false,
                               addGenerationPrompt: addGenerationPrompt, effortWord: effortWord)
    }

    private func renderJinjaOnce(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool,
                                 addGenerationPrompt: Bool, effortWord: String?) -> String? {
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
        // The user's thinking switch for a template that takes an effort level (Inkling 2): off is the template's own word
        // ("none", or "off" when the template lists it). On leaves the variable undefined, so the template uses its default.
        if preserveThinking { context["preserve_thinking"] = .boolean(true) }
        if !thinking, let word = effortWord ?? probed.effortWord ?? effortWhenOff { context["reasoning_effort"] = .string(word) }
        if let strftimeNow {
            context["strftime_now"] = .function { args, _, _ in
                guard case .string(let format)? = args.first else { throw JinjaError.runtime("strftime_now takes a format") }
                return .string(strftimeNow(format))
            }
        }
        return try? parsed.render(context)
    }

    /// The prompt text that a card render shares with the same render without the card: everything before the card, inside
    /// the newest tool or user message (the next step's prompt keeps it as a prefix). It is a prefix of the next
    /// step's prompt, so a checkpoint may sit at its end. nil when the two renders share nothing usable, meaning
    /// "no checkpoint position". Costs one extra render per call.
    package func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, preserveThinking: Bool = false,
                              card: String) -> String? {
        let with = render(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking, card: card)
        let without = render(messages, tools: tools, thinking: thinking, preserveThinking: preserveThinking)
        guard !with.usedFallback, !without.usedFallback else { return nil }
        let common = String(zip(with.prompt, without.prompt).prefix { $0 == $1 }.map(\.0))
        return common.isEmpty || common.count >= with.prompt.count ? nil : common
    }

    // MARK: - Image markers

    /// The moments of a message's videos that have a frame to send, in order.
    package static func moments(of message: WireMessage) -> [WireMoment] {
        (message.clips ?? []).flatMap { $0 }.filter { !$0.paths.isEmpty }
    }

    /// The time written before a moment, one decimal as Qwen3-VL writes it.
    package static func timeText(_ seconds: Double) -> String {
        String(format: "<%.1f seconds>", seconds.isFinite ? max(0, seconds) : 0)
    }

    /// The messages with one `marker + "\n"` per image path at the start of each message's content, so the template
    /// renders them as part of the text; the markers are where the image chunks go.
    /// When any message has images, a literal marker already in a message's content or tool-call arguments (a web page, a
    /// file, pasted text) gets a zero-width space after its first character, so the tokenizer sees only the real markers.
    /// `clipFrames` says how many markers a video moment gets: 2 where the engine merges a moment's two frames into one
    /// chunk, 1 where it sends the first frame as a picture, nil where the engine does not take videos (clips are then
    /// left out, as they have always been). Each moment is its time, `<3.5 seconds>`, directly followed by its markers; a
    /// message's markers are its pictures first, then its clips in order, then its text. The time text between two moments
    /// is what keeps the engine from merging the second frame of one with the first of the next.
    /// `momentMarker`, when given, is the one marker a moment gets whatever `clipFrames` says (a model whose processor takes
    /// the two frames as a video, like Qwen on MLX); it is made harmless in typed text like the picture marker.
    package static func insertingMarkers(_ messages: [WireMessage], marker: String,
                                         alsoNeutralising extra: [String] = [], clipFrames: Int? = nil,
                                         momentMarker: String? = nil) -> [WireMessage] {
        guard messages.contains(where: { !($0.imagePaths ?? []).isEmpty || (clipFrames != nil && !Self.moments(of: $0).isEmpty) }) else { return messages }
        // Text a user typed that looks like a picture marker (or, with `extra`, a piece of one) gets a zero-width space
        // after its first character, so it is plain text to the tokenizer and cannot shift which picture goes where.
        let guarded = ([marker] + extra + (momentMarker.map { [$0] } ?? [])).filter { !$0.isEmpty }
        func neutralised(_ text: String) -> String {
            guarded.reduce(text) { result, piece in
                result.replacingOccurrences(of: piece, with: String(piece.prefix(1)) + "\u{200B}" + String(piece.dropFirst()))
            }
        }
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
            message.reasoningContent = message.reasoningContent.map { neutralised($0) }
            message.toolCalls = message.toolCalls?.map { call in
                var call = call
                call.arguments = call.arguments.mapValues(neutralised)
                return call
            }
            let paths = message.imagePaths ?? []
            let clips = clipFrames == nil ? [] : (message.clips ?? [])
            if paths.isEmpty && (clipFrames == nil || Self.moments(of: message).isEmpty) { return message }
            var marked = message
            var block = String(repeating: marker + "\n", count: paths.count)
            if let frames = clipFrames {
                for clip in clips {
                    let usable = clip.filter { !$0.paths.isEmpty }
                    if usable.isEmpty { continue }
                    for moment in usable {
                        block += timeText(moment.seconds)
                        + (momentMarker ?? String(repeating: marker, count: max(1, min(frames, 2))))
                    }
                    block += "\n"
                }
            }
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
        if let reasoning = message.reasoningContent, !reasoning.isEmpty { object[.string("reasoning_content")] = .string(reasoning) }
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
    package static func toolPrompt(_ tools: [ToolSpec]) -> String {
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
    package static func withToolText(_ messages: [WireMessage], tools: [ToolSpec]?) -> [WireMessage] {
        var out = messages.map { message -> WireMessage in
            switch message.role {
            case "tool":
                return WireMessage(role: "user", content: "<tool_response>\n\(message.content)\n</tool_response>")
            case "assistant":
                guard let calls = message.toolCalls, !calls.isEmpty else {
                    return WireMessage(role: "assistant", content: message.content, reasoningContent: message.reasoningContent)
                }
                let text = calls.map { call in
                    "<tool_call>\n{\"name\": \(json(.string(call.name))), \"arguments\": \(json(.object(call.arguments)))}\n</tool_call>"
                }.joined(separator: "\n")
                return WireMessage(role: "assistant", content: message.content.isEmpty ? text : message.content + "\n" + text,
                                   reasoningContent: message.reasoningContent)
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

    package static func chatML(_ messages: [WireMessage]) -> String {
        var out = ""
        for message in messages { out += "<|im_start|>\(message.role)\n\(message.content)<|im_end|>\n" }
        return out + "<|im_start|>assistant\n"
    }
}
