import Foundation
import Testing
@testable import BismuthCore

@Suite struct ServeOutputParserTests {
    static let addTool = ToolSpec(
        name: "add", description: "Adds",
        parameters: .object(["type": .string("object"), "properties": .object([
            "a": .object(["type": .string("integer")]), "b": .object(["type": .string("integer")])])]),
        isReadOnly: true, group: .chat)

    static func run(_ pieces: [String], format: ToolFormat = .qwenXML, startsInThinking: Bool = false) -> [ServeDelta] {
        var p = ServeOutputParser(format: format, tools: [addTool], startsInThinking: startsInThinking)
        var out: [ServeDelta] = []
        for piece in pieces { out += p.feed(piece) }
        out += p.finish()
        return out
    }

    /// Joins neighbouring deltas of the same kind so tests do not depend on how a stream was cut.
    static func merged(_ deltas: [ServeDelta]) -> [ServeDelta] {
        var out: [ServeDelta] = []
        for d in deltas {
            switch (out.last, d) {
            case (.text(let a)?, .text(let b)): out[out.count - 1] = .text(a + b)
            case (.thinking(let a)?, .thinking(let b)): out[out.count - 1] = .thinking(a + b)
            default: out.append(d)
            }
        }
        return out
    }

    @Test func plainTextStreams() {
        let out = Self.run(["Hel", "lo ", "there"])
        #expect(out.count >= 2)
        #expect(Self.merged(out) == [.text("Hello there")])
    }

    @Test func thinkThenAnswer() {
        let out = Self.merged(Self.run(["<think>plan it</think>", "\n\nAnswer"]))
        #expect(out == [.thinking("plan it"), .text("Answer")])
    }

    @Test func startsInThinkingSplitsAtCloseTag() {
        let out = Self.merged(Self.run(["plan ", "it</think>Answer"], startsInThinking: true))
        #expect(out == [.thinking("plan it"), .text("Answer")])
    }

    @Test func orphanCloseTagWithoutStartIsDropped() {
        let out = Self.merged(Self.run(["Already said", "</think>", " and more"]))
        #expect(out.allSatisfy { if case .thinking = $0 { false } else { true } })
        let text = out.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
        #expect(!text.contains("</think>"))
        #expect(text.hasPrefix("Already said"))
        #expect(text.hasSuffix("and more"))
    }

    @Test func qwenXMLCallBecomesToolCall() throws {
        let block = "<tool_call>\n<function=add>\n<parameter=a>\n2\n</parameter>\n<parameter=b>\n3\n</parameter>\n</function>\n</tool_call>"
        let out = Self.merged(Self.run(["Adding. ", block]))
        #expect(out.count == 2)
        #expect(out[0] == .text("Adding. "))
        guard case .toolCall(let call) = out[1] else { Issue.record("no call"); return }
        #expect(call.name == "add")
        #expect(call.arguments == ["a": .number(2), "b": .number(3)])
    }

    @Test func hermesJSONCallBecomesToolCall() throws {
        let out = Self.run(["<tool_call>{\"name\":\"add\",\"arguments\":{\"a\":1,\"b\":2}}</tool_call>"], format: .hermesJSON)
        guard case .toolCall(let call)? = out.first, out.count == 1 else { Issue.record("got \(out)"); return }
        #expect(call.name == "add")
        #expect(call.arguments == ["a": .number(1), "b": .number(2)])
    }

    @Test func malformedBlockBecomesText() {
        let raw = "<tool_call>{not json</tool_call>"
        let out = Self.merged(Self.run(["Try: ", raw], format: .hermesJSON))
        #expect(out == [.text("Try: " + raw)])
    }

    @Test func bareJSONReplyBecomesCall() {
        let out = Self.run(["{\"name\":\"add\",", "\"arguments\":{\"a\":1,\"b\":2}}"], format: .hermesJSON)
        guard case .toolCall(let call)? = out.first, out.count == 1 else { Issue.record("got \(out)"); return }
        #expect(call.name == "add")
    }

    @Test func bareJSONAfterTextStaysText() {
        let json = "{\"name\":\"add\",\"arguments\":{\"a\":1,\"b\":2}}"
        let out = Self.merged(Self.run(["Sure. ", json], format: .hermesJSON))
        #expect(out == [.text("Sure. " + json)])
    }

    @Test func unfinishedJSONReplyIsReleasedAsText() {
        let out = Self.merged(Self.run(["{\"hello\":", "1}"], format: .hermesJSON))
        #expect(out == [.text("{\"hello\":1}")])
    }

    @Test func callIDsAreFreshAndPrefixed() {
        let one = "<tool_call>\n<function=add>\n<parameter=a>\n1\n</parameter>\n</function>\n</tool_call>"
        let out = Self.run([one, one])
        let ids = out.compactMap { if case .toolCall(let c) = $0 { c.id } else { nil } }
        #expect(ids.count == 2)
        #expect(ids[0] != ids[1])
        for id in ids {
            #expect(id.hasPrefix("call_"))
            #expect(id.count == 29)
            #expect(id.dropFirst(5).allSatisfy { $0.isLetter || $0.isNumber })
        }
    }

    @Test func tagSplitAcrossPiecesIsHeldBack() {
        var p = ServeOutputParser(format: .qwenXML, tools: [Self.addTool], startsInThinking: false)
        var out = p.feed("Hi <tool_")
        #expect(Self.merged(out) == [.text("Hi ")])
        out = p.feed("call>\n<function=add>\n</function>\n</tool_call>")
        #expect(out.count == 1)
        guard case .toolCall = out[0] else { Issue.record("no call: \(out)"); return }
    }

    @Test func generatorMakesRepeatableIDs() {
        let id = ServeIDs.$generator.withValue({ "\($0)fixed" }) { ServeIDs.make("call_") }
        #expect(id == "call_fixed")
    }

    @Test func fencedNonCallReplyStreamsEarly() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        let first = p.feed("```swift\n")
        #expect(Self.merged(first) == [.text("```swift\n")])
        #expect(Self.merged(p.feed("let x = 1")) == [.text("let x = 1")])
    }

    @Test func inlineCodeReplyStreamsImmediately() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        #expect(Self.merged(p.feed("`ls` lists")) == [.text("`ls` lists")])
        var q = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        #expect(Self.merged(q.feed("``x`` lists")) == [.text("``x`` lists")])
        var r = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        #expect(r.feed("``").isEmpty)
    }

    @Test func heldTextIsReleasedBeforeLaterThinking() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        let out = p.feed("{\"name\":\"add\"<think>plan</think>")
        #expect(out == [.text("{\"name\":\"add\""), .thinking("plan")])
    }

    @Test func noToolsMeansNoHoldback() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [], startsInThinking: false)
        #expect(p.feed("{\"a\":1}") == [.text("{\"a\":1}")])
    }

    @Test func jsonAnswerWithOtherFirstKeyStreams() {
        var p = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        #expect(p.feed("{\"result\":") == [.text("{\"result\":")])
        var q = ServeOutputParser(format: .hermesJSON, tools: [Self.addTool], startsInThinking: false)
        #expect(q.feed("{\"name\":\"x\"} and more") == [.text("{\"name\":\"x\"} and more")])
    }

    @Test func fencedJSONCallStillBecomesCall() {
        let out = Self.run(["```json\n{\"name\":\"add\",", "\"arguments\":{\"a\":1}}\n```"], format: .hermesJSON)
        guard case .toolCall(let c)? = out.first, out.count == 1 else { Issue.record("got \(out)"); return }
        #expect(c.name == "add")
    }

    @Test func blankHeldTextIsDroppedBeforeCall() {
        let block = "<tool_call>{\"name\":\"add\",\"arguments\":{}}</tool_call>"
        let out = Self.run(["\n", block], format: .hermesJSON)
        #expect(out.count == 1)
        guard case .toolCall = out[0] else { Issue.record("got \(out)"); return }
    }
}
