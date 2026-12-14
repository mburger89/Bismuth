@testable import BismuthCore
import Foundation
import Testing

@Suite struct ToolCallParserTests {
    static func spec(_ name: String, _ props: [String: String]) -> ToolSpec {
        let properties = props.mapValues { JSONValue.object(["type": .string($0)]) }
        return ToolSpec(name: name, description: "", parameters: .object(["type": .string("object"),
                        "properties": .object(properties)]), isReadOnly: true, group: .files)
    }

    static let specs = [
        spec("read_file", ["path": "string", "part": "integer", "ratio": "number", "deep": "boolean",
                           "tags": "array", "opts": "object"]),
        spec("web_search", ["query": "string"]),
    ]

    static let qwenSingle = "Sure.\n<tool_call>\n<function=read_file>\n<parameter=path>\n/tmp/a.txt\n</parameter>\n</function>\n</tool_call>"
    static let qwenTwoParams = "<tool_call>\n<function=read_file>\n<parameter=path>\n/tmp/a.txt\n</parameter>\n<parameter=part>\n2\n</parameter>\n</function>\n</tool_call>"
    static let qwenUnicode = "Look: <tool_call>\n<function=web_search>\n<parameter=query>\nZürich 東京 🚀\n</parameter>\n</function>\n</tool_call> done."
    static let hermes = "<tool_call>\n{\"name\": \"web_search\", \"arguments\": {\"query\": \"swift jinja\"}}\n</tool_call>"
    static let hermesString = "<tool_call>\n{\"name\": \"web_search\", \"arguments\": \"{\\\"query\\\": \\\"x\\\"}\"}\n</tool_call>"
    static let hermesUnicode = "ok <tool_call>\n{\"name\": \"web_search\", \"arguments\": {\"query\": \"Zürich 東京 🚀\"}}\n</tool_call>"
    static let twoCalls = hermes + "\n" + hermes + "\nbye"

    static func run(_ format: ToolFormat, _ pieces: [String]) -> [ParsedPiece] {
        var parser = ToolCallParser(format: format, specs: specs)
        var out: [ParsedPiece] = []
        for p in pieces { out += parser.feed(p) }
        out += parser.flush()
        return normalized(out)
    }

    /// Merges adjacent text pieces, so different split points compare equal.
    static func normalized(_ pieces: [ParsedPiece]) -> [ParsedPiece] {
        var out: [ParsedPiece] = []
        for p in pieces {
            if case .text(let t) = p {
                if t.isEmpty { continue }
                if case .text(let prev)? = out.last { out[out.count - 1] = .text(prev + t); continue }
            }
            out.append(p)
        }
        return out
    }

    @Test func qwenXMLSingleCall() {
        #expect(Self.run(.qwenXML, [Self.qwenSingle]) == [
            .text("Sure.\n"),
            .call(ToolCall(id: "call-1", name: "read_file", arguments: ["path": .string("/tmp/a.txt")])),
        ])
    }

    @Test func qwenXMLCoercesTypes() {
        let r = Self.run(.qwenXML, [Self.qwenTwoParams])
        #expect(r == [.call(ToolCall(id: "call-1", name: "read_file",
                                     arguments: ["path": .string("/tmp/a.txt"), "part": .number(2)]))])
        let body = "<tool_call>\n<function=read_file>\n<parameter=ratio>\n0.5\n</parameter>\n<parameter=deep>\ntrue\n</parameter>\n<parameter=tags>\n[\"a\", 1]\n</parameter>\n<parameter=opts>\n{\"k\": null}\n</parameter>\n</function>\n</tool_call>"
        #expect(Self.run(.qwenXML, [body]) == [.call(ToolCall(id: "call-1", name: "read_file", arguments: [
            "ratio": .number(0.5), "deep": .bool(true), "tags": .array([.string("a"), .number(1)]),
            "opts": .object(["k": .null])]))])
    }

    @Test func qwenXMLBadJSONIsMalformed() {
        let body = "<tool_call>\n<function=read_file>\n<parameter=tags>\n[oops\n</parameter>\n</function>\n</tool_call>"
        let r = Self.run(.qwenXML, [body])
        #expect(r.count == 1)
        if case .malformed = r[0] {} else { Issue.record("expected malformed, got \(r)") }
    }

    @Test func qwenXMLStringKeepsInnerNewlines() {
        let body = "<tool_call>\n<function=web_search>\n<parameter=query>\nline1\nline2\n\n</parameter>\n</function>\n</tool_call>"
        #expect(Self.run(.qwenXML, [body]) == [.call(ToolCall(id: "call-1", name: "web_search",
                                                              arguments: ["query": .string("line1\nline2\n")]))])
    }

    @Test func hermesJSONCall() {
        #expect(Self.run(.hermesJSON, [Self.hermes]) == [
            .call(ToolCall(id: "call-1", name: "web_search", arguments: ["query": .string("swift jinja")]))])
        #expect(Self.run(.generic, [Self.hermes]) == Self.run(.hermesJSON, [Self.hermes]))
    }

    @Test func hermesStringArguments() {
        #expect(Self.run(.hermesJSON, [Self.hermesString]) == [
            .call(ToolCall(id: "call-1", name: "web_search", arguments: ["query": .string("x")]))])
    }

    @Test func twoCallsInOneReply() {
        #expect(Self.run(.hermesJSON, [Self.twoCalls]) == [
            .call(ToolCall(id: "call-1", name: "web_search", arguments: ["query": .string("swift jinja")])),
            .text("\n"),
            .call(ToolCall(id: "call-2", name: "web_search", arguments: ["query": .string("swift jinja")])),
            .text("\nbye"),
        ])
    }

    @Test func textAfterCallContinues() {
        #expect(Self.run(.qwenXML, [Self.qwenUnicode]).last == .text(" done."))
    }

    @Test func unknownToolIsMalformed() {
        let r = Self.run(.hermesJSON, ["<tool_call>\n{\"name\": \"nope\", \"arguments\": {}}\n</tool_call>"])
        guard r.count == 1, case .malformed(_, let reason) = r[0] else { Issue.record("got \(r)"); return }
        #expect(reason == "no tool named nope")
        let q = Self.run(.qwenXML, ["<tool_call>\n<function=nope>\n</function>\n</tool_call>"])
        guard q.count == 1, case .malformed(_, let reason) = q[0] else { Issue.record("got \(q)"); return }
        #expect(reason == "no tool named nope")
    }

    @Test func unknownNameBecomesACallWhenAccepted() {
        for (format, text) in [(ToolFormat.hermesJSON, "<tool_call>\n{\"name\": \"nope\", \"arguments\": {\"a\": 1}}\n</tool_call>"),
                               (.qwenXML, "<tool_call>\n<function=nope>\n<parameter=a>\n1\n</parameter>\n</function>\n</tool_call>")] {
            var parser = ToolCallParser(format: format, specs: Self.specs, acceptsUnknownNames: true)
            let pieces = parser.feed(text) + parser.flush()
            guard pieces.count == 1, case .call(let call) = pieces[0] else { Issue.record("got \(pieces)"); continue }
            #expect(call.name == "nope")
        }
        // A bare JSON reply naming no tool stays text.
        var bare = ToolCallParser(format: .hermesJSON, specs: Self.specs, acceptsUnknownNames: true)
        let pieces = bare.feed("{\"name\": \"nope\", \"arguments\": {}}") + bare.flush()
        #expect(!pieces.contains { if case .bareCall = $0 { true } else { false } })
    }

    @Test func unclosedIsMalformedAtFlush() {
        var parser = ToolCallParser(format: .qwenXML, specs: Self.specs)
        #expect(parser.feed("hi <tool_call>\n<function=read_file>") == [.text("hi ")])
        let r = parser.flush()
        #expect(r == [.malformed(raw: "<tool_call>\n<function=read_file>", reason: "unfinished tool call")])
    }

    @Test func textThatMerelyMentionsToolCallTagIsText() {
        var parser = ToolCallParser(format: .qwenXML, specs: Self.specs)
        var out = parser.feed("use the <tool_ tag")
        out += parser.flush()
        #expect(Self.normalized(out) == [.text("use the <tool_ tag")])
        #expect(Self.run(.qwenXML, ["a < b <tool_call", "x"]) == [.text("a < b <tool_callx")])
    }

    @Test func heldBackPrefixIsNotEmittedEarly() {
        var parser = ToolCallParser(format: .qwenXML, specs: Self.specs)
        #expect(parser.feed("hello <tool_c") == [.text("hello ")])
        #expect(parser.feed("plain") == [.text("<tool_cplain")])
        #expect(parser.feed("no angle") == [.text("no angle")])
    }

    static let fixtures: [(ToolFormat, String)] = [
        (.qwenXML, qwenSingle), (.qwenXML, qwenTwoParams), (.qwenXML, qwenUnicode),
        (.hermesJSON, hermes), (.hermesJSON, hermesString), (.hermesJSON, hermesUnicode), (.hermesJSON, twoCalls),
        (.qwenXML, "a <b> <tool_ <tool_call <tool_call>\n<function=nope>\n</function>\n</tool_call>tail"),
    ]

    @Test func splitAtEveryBoundary() {
        for (format, input) in Self.fixtures {
            let whole = Self.run(format, [input])
            let chars = Array(input)
            for i in 0...chars.count {
                #expect(Self.run(format, [String(chars[..<i]), String(chars[i...])]) == whole, "char split \(i)")
            }
            let scalars = Array(input.unicodeScalars)
            for i in 0...scalars.count {
                var a = String.UnicodeScalarView(); a.append(contentsOf: scalars[..<i])
                var b = String.UnicodeScalarView(); b.append(contentsOf: scalars[i...])
                #expect(Self.run(format, [String(a), String(b)]) == whole, "scalar split \(i)")
            }
            // One scalar at a time.
            let singles = scalars.map { String($0) }
            #expect(Self.run(format, singles) == whole)
        }
    }

    @Test func randomMultiSplits() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 33)
        }
        for _ in 0..<500 {
            let (format, input) = Self.fixtures[next() % Self.fixtures.count]
            let whole = Self.run(format, [input])
            let scalars = Array(input.unicodeScalars)
            var pieces: [String] = []
            var view = String.UnicodeScalarView()
            for s in scalars {
                view.append(s)
                if next() % 4 == 0 { pieces.append(String(view)); view = String.UnicodeScalarView() }
            }
            pieces.append(String(view))
            #expect(Self.run(format, pieces) == whole, "pieces \(pieces)")
        }
    }

    // MARK: Bare JSON calls (hermesJSON and generic only)

    static let bareJSON = "{\"name\": \"read_file\", \"arguments\": {\"path\": \"/tmp/a.txt\"}}"

    private func bareCalls(_ format: ToolFormat, _ reply: String) -> [ParsedPiece] {
        // One character per piece: the decision must not depend on how the reply was cut.
        Self.run(format, reply.map { String($0) })
    }

    @Test func fencedJSONCallIsRecognised() {
        for format in [ToolFormat.hermesJSON, .generic] {
            let r = bareCalls(format, "```json\n\(Self.bareJSON)\n```")
            guard r.count >= 1, case .bareCall(let call) = r.last! else { Issue.record("got \(r)"); continue }
            #expect(call.name == "read_file")
            #expect(call.arguments["path"]?.stringValue == "/tmp/a.txt")
        }
    }

    @Test func bareJSONCallIsRecognised() {
        let r = bareCalls(.hermesJSON, "  \n" + Self.bareJSON + "\n")
        guard case .bareCall(let call)? = r.last else { Issue.record("got \(r)"); return }
        #expect(call.name == "read_file")
    }

    @Test func fencedJSONWithUnknownNameStaysText() {
        let reply = "```json\n{\"name\": \"rm_rf\", \"arguments\": {}}\n```"
        #expect(bareCalls(.hermesJSON, reply) == [.text(reply)])
    }

    @Test func proseBeforeFencedJSONStaysText() {
        let reply = "Here you go:\n```json\n\(Self.bareJSON)\n```"
        #expect(bareCalls(.hermesJSON, reply) == [.text(reply)])
    }

    @Test func twoJSONBlocksStayText() {
        let reply = "```json\n\(Self.bareJSON)\n```\n```json\n\(Self.bareJSON)\n```"
        #expect(bareCalls(.hermesJSON, reply) == [.text(reply)])
    }

    @Test func qwenXMLReplyWithFencedJSONStaysText() {
        let reply = "```json\n\(Self.bareJSON)\n```"
        #expect(bareCalls(.qwenXML, reply) == [.text(reply)])
    }

    @Test func singleLineFenceIsRecognised() {
        for reply in ["```json \(Self.bareJSON)```", "```json\(Self.bareJSON)```", "```JSON \(Self.bareJSON) ```"] {
            guard case .bareCall(let call)? = bareCalls(.hermesJSON, reply).last else { Issue.record("not a call: \(reply)"); continue }
            #expect(call.name == "read_file")
        }
        let wrongLanguage = "```python \(Self.bareJSON)```"
        #expect(bareCalls(.hermesJSON, wrongLanguage) == [.text(wrongLanguage)])
    }

    @Test func nullArgumentsAreAnEmptyCall() {
        let reply = "{\"name\": \"read_file\", \"arguments\": null}"
        guard case .bareCall(let call)? = bareCalls(.hermesJSON, reply).last else { Issue.record("not a call"); return }
        #expect(call.arguments.isEmpty)
    }

    @Test func stringArgumentsAreDecoded() {
        let reply = "{\"name\": \"read_file\", \"arguments\": \"{\\\"path\\\": \\\"/tmp/a.txt\\\"}\"}"
        guard case .bareCall(let call)? = bareCalls(.hermesJSON, reply).last else { Issue.record("not a call"); return }
        #expect(call.arguments["path"]?.stringValue == "/tmp/a.txt")
    }
}
