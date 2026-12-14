@testable import BismuthCore
import Foundation
import Testing

@Suite struct InklingStreamTranslatorTests {
    // MARK: Helpers

    static func translate(_ pieces: [String]) -> String {
        var t = InklingStreamTranslator()
        var out = ""
        for p in pieces { out += t.feed(p) }
        return out + t.finish()
    }

    static func translate(_ raw: String) -> String { translate([raw]) }

    /// The raw stream cut into `parts` pieces at the given character offsets.
    static func cut(_ raw: String, at offsets: [Int]) -> [String] {
        let chars = Array(raw)
        var pieces: [String] = []
        var last = 0
        for o in offsets.sorted() where o > last && o < chars.count {
            pieces.append(String(chars[last..<o]))
            last = o
        }
        pieces.append(String(chars[last...]))
        return pieces
    }

    static let search = ToolSpec(name: "web_search", description: "Search", parameters: .object(["type": .string("object")]),
                                 isReadOnly: true, group: .web)

    /// The stream from the user's chat: thinking, then a call with `query` at top level, an extra `description`, no `args`
    /// and one brace too many.
    static let userChat = "<|message_model|><|content_thinking|>The user wants an image of a cat. Let's search web for cat image.<|end_message|>"
        + "<|message_model|>web_search<|content_invoke_tool_json|>"
        + "{\"name\":\"web_search\",\"description\":\"Search the web\",\"query\":\"cute cat image free download\"}}"

    static let full = "<|message_model|><|content_thinking|>Think.<|end_message|>"
        + "<|message_model|><|content_text|>Looking it up.<|end_message|>"
        + "<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"args\":{\"query\":\"cats\"}}<|end_message|>"
        + "<|content_model_end_sampling|>"

    /// What the app's parsers make of a translated stream: thinking, answer text and calls, in order.
    enum Item: Equatable { case thinking(String), text(String), call(String, [String: JSONValue]) }

    static func parse(_ translated: String, pieces: [String]? = nil) -> [Item] {
        var splitter = ThinkingSplitter()
        var calls = ToolCallParser(format: .hermesJSON, specs: [search])
        var items: [Item] = []
        func add(_ item: Item) {
            switch (items.last, item) {
            case (.thinking(let a)?, .thinking(let b)): items[items.count - 1] = .thinking(a + b)
            case (.text(let a)?, .text(let b)): items[items.count - 1] = .text(a + b)
            default: items.append(item)
            }
        }
        func answer(_ parsed: [ParsedPiece]) {
            for p in parsed {
                switch p {
                case .text(let t): add(.text(t))
                case .call(let c): add(.call(c.name, c.arguments))
                case .malformed(let raw, _): add(.text(raw))
                case .bareCall(let c): add(.call(c.name, c.arguments))
                }
            }
        }
        func feed(_ piece: String) {
            for o in splitter.feed(piece) {
                switch o {
                case .thinking(let t): add(.thinking(t))
                case .answer(let a): answer(calls.feed(a))
                case .reclassifyAsThinking: break
                }
            }
        }
        for piece in pieces ?? [translated] { feed(piece) }
        for o in splitter.flush() {
            switch o {
            case .thinking(let t): add(.thinking(t))
            case .answer(let a): answer(calls.feed(a))
            case .reclassifyAsThinking: break
            }
        }
        answer(calls.flush())
        return items
    }

    // MARK: Translation

    @Test func thinkingTextAndOneCall() {
        let out = Self.translate(Self.full)
        #expect(out == "<think>Think.</think>Looking it up.<tool_call>\n{\"name\": \"web_search\", \"arguments\": {\"query\":\"cats\"}}\n</tool_call>")
    }

    @Test func translatedStreamParsesThroughTheApp() {
        let items = Self.parse(Self.translate(Self.full))
        #expect(items == [.thinking("Think."), .text("Looking it up."), .call("web_search", ["query": .string("cats")])])
    }

    @Test func userChatBecomesThinkingAndACall() {
        let items = Self.parse(Self.translate(Self.userChat))
        #expect(items == [
            .thinking("The user wants an image of a cat. Let's search web for cat image."),
            .call("web_search", ["query": .string("cute cat image free download")]),
        ])
    }

    @Test func argumentsKeyIsAccepted() {
        let raw = "<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"arguments\":{\"query\":\"x\"}}<|end_message|>"
        #expect(Self.parse(Self.translate(raw)) == [.call("web_search", ["query": .string("x")])])
    }

    @Test func nameFallsBackToTheHeader() {
        let raw = "<|message_model|>web_search<|content_invoke_tool_json|>{\"args\":{\"query\":\"x\"}}<|end_message|>"
        #expect(Self.parse(Self.translate(raw)) == [.call("web_search", ["query": .string("x")])])
    }

    @Test func twoCallsInOneTurn() {
        let raw = "<|message_model|><|content_thinking|>t<|end_message|>"
            + "<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"args\":{\"query\":\"a\"}}<|end_message|>"
            + "<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"args\":{\"query\":\"b\"}}<|end_message|>"
            + "<|content_model_end_sampling|>"
        #expect(Self.parse(Self.translate(raw)) == [
            .thinking("t"),
            .call("web_search", ["query": .string("a")]),
            .call("web_search", ["query": .string("b")]),
        ])
    }

    @Test func malformedJSONPassesThroughForTheParserToReport() {
        let raw = "<|message_model|>web_search<|content_invoke_tool_json|>{\"name\": \"web_search\", \"args\": {oops<|end_message|>"
        let out = Self.translate(raw)
        #expect(out == "<tool_call>\n{\"name\": \"web_search\", \"args\": {oops\n</tool_call>")
        var calls = ToolCallParser(format: .hermesJSON, specs: [Self.search])
        let parsed = calls.feed(out) + calls.flush()
        #expect(parsed.contains { if case .malformed = $0 { true } else { false } })
    }

    @Test func textWithoutMarkersIsUntouched() {
        #expect(Self.translate("Hello <b>there</b> a < b <|>") == "Hello <b>there</b> a < b <|>")
    }

    @Test func textBlockOnly() {
        #expect(Self.translate("<|message_model|><|content_text|>Hi.<|end_message|><|content_model_end_sampling|>") == "Hi.")
    }

    @Test func unknownControlTokensAreDropped() {
        #expect(Self.translate("a<|unused_200007|>b<|content_tool_error|>c<|endoftext|>d") == "abcd")
    }

    @Test func twoTextBlocksAreSeparated() {
        let raw = "<|message_model|><|content_text|>One.<|end_message|><|message_model|><|content_text|>Two.<|end_message|>"
        #expect(Self.translate(raw) == "One.\n\nTwo.")
    }

    @Test func aCutOffThinkingBlockStaysOpen() {
        #expect(Self.translate("<|message_model|><|content_thinking|>still thinking") == "<think>still thinking")
    }

    @Test func headerThatIsPlainTextIsShownAsText() {
        #expect(Self.translate("<|message_model|>Hello there, friend") == "Hello there, friend")
    }

    // MARK: Splits

    @Test(arguments: [full, userChat]) func everySingleSplitGivesTheSameResult(_ raw: String) {
        let whole = Self.translate(raw)
        let count = raw.count
        for at in 1..<count {
            #expect(Self.translate(Self.cut(raw, at: [at])) == whole, "split at \(at)")
        }
    }

    @Test(arguments: [full, userChat]) func byteByByteGivesTheSameResult(_ raw: String) {
        let pieces = raw.map { String($0) }
        #expect(Self.translate(pieces) == Self.translate(raw))
    }

    @Test func multiByteTextSurvivesSplits() {
        let raw = "<|message_model|><|content_text|>héllo wörld ☃ 🐱<|end_message|>"
        #expect(Self.translate(raw.map { String($0) }) == "héllo wörld ☃ 🐱")
    }

    // MARK: Latency

    @Test func plainTextIsNotHeldBack() {
        var t = InklingStreamTranslator()
        #expect(t.feed("<|message_model|><|content_text|>") == "")
        #expect(t.feed("Hello wor") == "Hello wor")
        #expect(t.feed("ld.") == "ld.")
    }

    @Test func onlyAPossibleMarkerPrefixIsHeld() {
        var t = InklingStreamTranslator()
        _ = t.feed("<|message_model|><|content_text|>")
        #expect(t.feed("a <") == "a ")
        #expect(t.feed("|end_mess") == "")
        #expect(t.feed("age|>") == "")
        #expect(t.feed("b") == "b")
    }

    @Test func thinkingStreamsAsItArrives() {
        var t = InklingStreamTranslator()
        #expect(t.feed("<|message_model|><|content_thinking|>The user") == "<think>The user")
        #expect(t.feed(" wants") == " wants")
    }

    @Test func aCallIsEmittedAsSoonAsItsJSONIsComplete() {
        var t = InklingStreamTranslator()
        let out = t.feed("<|message_model|>web_search<|content_invoke_tool_json|>{\"name\":\"web_search\",\"args\":{\"query\":\"x\"}}")
        #expect(out.hasSuffix("</tool_call>"))
    }

    // MARK: Serve parser

    @Test func serveParserReadsTheTranslatedStream() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [Self.search], startsInThinking: false)
        var out: [ServeDelta] = []
        var t = InklingStreamTranslator()
        for ch in Self.full.map({ String($0) }) { out += p.feed(t.feed(ch)) }
        out += p.feed(t.finish())
        out += p.finish()
        let merged = ServeOutputParserTests.merged(out)
        #expect(merged.count == 3)
        #expect(merged.first == .thinking("Think."))
        #expect(merged[1] == .text("Looking it up."))
        if case .toolCall(let call) = merged[2] {
            #expect(call.name == "web_search")
            #expect(call.arguments == ["query": .string("cats")])
        } else {
            Issue.record("no tool call: \(merged)")
        }
    }
}
