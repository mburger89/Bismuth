import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

struct ClaudeWireTests {
    private static let session = UUID(uuidString: "00000000-0000-4000-8000-00000000000A")!

    private func expected(web: [String], session flag: String) -> [String] {
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
         "--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--thinking-display", "summarized",
         "--permission-prompt-tool", "stdio"] + web
            + ["--model", "opus", "--system-prompt",
               "You are chatting with someone in a Mac app. Your answers are shown as Markdown.",
               flag, "00000000-0000-4000-8000-00000000000a"]
    }

    @Test func theCheckScriptStartsClaudeTheSameWay() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/check-agent-limits.py"), encoding: .utf8)
        let list = try #require(script.components(separatedBy: "CLAUDE_ARGUMENTS = \"\"\"").last?
            .components(separatedBy: "\"\"\"").first)
        let fixed = list.split(whereSeparator: \.isWhitespace).map(String.init)
        let arguments = ClaudeSetup(model: "opus", session: Self.session, resume: false, webSearch: true).arguments()
        #expect(arguments == fixed + ["--tools", "WebSearch,WebFetch", "--allowedTools", "WebSearch,WebFetch",
                                      "--model", "opus", "--system-prompt", AgentText.systemPrompt,
                                      "--session-id", Self.session.uuidString.lowercased()])
        #expect(script.contains(#"CLAUDE_WEB = "WebSearch,WebFetch""#))
        #expect(ClaudeSetup.environment == ["CLAUDE_CODE_DISABLE_ATTACHMENTS": "1"])
        #expect(script.contains(#"CLAUDE_ENVIRONMENT = {"CLAUDE_CODE_DISABLE_ATTACHMENTS": "1"}"#))
    }

    @Test func argumentsAreExact() {
        let web = ["--tools", "WebSearch,WebFetch", "--allowedTools", "WebSearch,WebFetch"]
        for (search, tools) in [(true, web), (false, ["--tools", ""])] {
            for (resume, flag) in [(false, "--session-id"), (true, "--resume")] {
                let setup = ClaudeSetup(model: "opus", session: Self.session, resume: resume, webSearch: search)
                #expect(setup.arguments() == expected(web: tools, session: flag))
            }
        }
    }

    @Test func toolServersAreNamedOnlyWhenThereAreSome() throws {
        var setup = ClaudeSetup(model: "opus", session: Self.session, resume: false, webSearch: true)
        #expect(!setup.arguments().contains("--mcp-config"))
        setup.mcpServers = ["pictures": .object(["command": .string("/bin/pictures")])]
        let arguments = setup.arguments()
        let index = try #require(arguments.firstIndex(of: "--mcp-config"))
        #expect(arguments[index + 1] == #"{"mcpServers":{"pictures":{"command":"/bin/pictures"}}}"#)
    }

    @Test func decodesDeltas() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Scripts/claude-reply.jsonl")
        var reader = ClaudeLineReader()
        let lines = try reader.append(Data(contentsOf: url)).filter { $0 != .ignored }
        #expect(lines == [
            .start(session: "00000000-0000-4000-8000-000000000001", tools: ["WebFetch", "WebSearch"]),
            .messageStart(id: "msg_1"),
            .thinking("A greeting."),
            .text("Hello "),
            .text("there."),
            .assistant(message: "msg_1", synthetic: false, parts: [.text("Hello there.")], error: nil),
            .rateLimit(rejected: false, type: "five_hour", limit: AgentLimit(name: "5-hour limit", percent: nil,
                                                          resetsAt: Date(timeIntervalSince1970: 1794057600))),
            .result(failed: false, text: "Hello there."),
        ])
    }

    @Test func decodesToolsAndRequests() {
        func decode(_ line: String) -> ClaudeLine { ClaudeWire.decode(Data(line.utf8)) }
        #expect(decode(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Bash"}}}"#)
            == .toolBlock(name: "Bash"))
        #expect(decode(#"{"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"t1","name":"WebSearch","input":{"query":"q"}}]}}"#)
            == .assistant(message: "m", synthetic: false,
                          parts: [.toolUse(id: "t1", name: "WebSearch", input: ["query": .string("q")])], error: nil))
        #expect(decode(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"found"}],"is_error":true}]}}"#)
            == .toolResults([ClaudeToolResult(id: "t1", text: "found", failed: true)]))
        #expect(decode(#"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}"#)
            == .permission(request: "r1", tool: "Bash"))
        #expect(decode(#"{"type":"control_request","request_id":"r2","request":{"subtype":"hook_callback"}}"#)
            == .otherRequest(request: "r2"))
        #expect(decode(#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["[ede_diagnostic] x","No conversation found"]}"#)
            == .result(failed: true, text: "No conversation found"))
    }

    @Test func halfALineIsKept() throws {
        var reader = ClaudeLineReader()
        #expect(try reader.append(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","#.utf8)) == [])
        #expect(try reader.append(Data(#""delta":{"type":"text_delta","text":"hi"}}}"#.utf8)) == [])
        #expect(try reader.append(Data("\n".utf8)) == [.text("hi")])
    }

    @Test func unknownLinesAreIgnored() {
        for line in [#"{"type":"brand_new_thing"}"#, #"{"type":"assist"#, "[1]", "plain words",
                     #"{"type":"system","subtype":"thinking_tokens"}"#, #"{"type":"control_response","response":{}}"#,
                     #"{"type":"user","message":{"content":"echo"}}"#] {
            #expect(ClaudeWire.decode(Data(line.utf8)) == .ignored, "\(line)")
        }
    }

    private func object(_ data: Data) throws -> JSONValue {
        #expect(data.last == UInt8(ascii: "\n"))
        #expect(data.filter { $0 == UInt8(ascii: "\n") }.count == 1)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    @Test func writesPicturesAsBase64() throws {
        let message = AgentMessage(text: "look", pictures: [AgentPicture(mediaType: "image/png", data: Data([1, 2, 3]))])
        let line = try object(ClaudeWire.userLine(message))
        #expect(line["type"] == .string("user"))
        #expect(line["message"]?["role"] == .string("user"))
        #expect(line["message"]?["content"] == .array([
            .object(["type": .string("text"), "text": .string("look")]),
            .object(["type": .string("image"),
                     "source": .object(["type": .string("base64"), "media_type": .string("image/png"), "data": .string("AQID")])]),
        ]))
        #expect(line["priority"] == nil)
    }

    @Test func writesTextAsPlainText() throws {
        #expect(try object(ClaudeWire.userLine(AgentMessage(text: " /logout")))["message"]?["content"] == .string("\u{200B} /logout"))
        #expect(try object(ClaudeWire.userLine(AgentMessage(text: "hi"), priority: "next"))["priority"] == .string("next"))
        // A picture alone has no empty text block, which the service refuses.
        let alone = AgentMessage(text: "", pictures: [AgentPicture(mediaType: "image/png", data: Data([1]))])
        #expect(try object(ClaudeWire.userLine(alone))["message"]?["content"]?.arrayValue?.count == 1)
    }

    @Test func refusalsAndInterrupts() throws {
        let deny = try object(ClaudeWire.denyLine(request: "r1"))
        #expect(deny["type"] == .string("control_response"))
        #expect(deny["response"]?["request_id"] == .string("r1"))
        #expect(deny["response"]?["response"]?["behavior"] == .string("deny"))
        #expect(deny["response"]?["response"]?["message"] == .string("Not available in this chat."))
        #expect(try object(ClaudeWire.errorLine(request: "r2"))["response"]?["subtype"] == .string("error"))
        #expect(try object(ClaudeWire.interruptLine(request: "i1"))["request"]?["subtype"] == .string("interrupt"))
    }

    @Test func failuresAreToldApart() {
        let plain = AgentFailure.limit("You've reached your Claude usage limit.")
        let cases: [(String, String?, Bool, AgentFailure)] = [
            ("Not logged in · Please run /login", nil, false, .notSignedIn),
            ("Login expired · Please run /login", nil, false, .notSignedIn),
            ("OAuth token revoked · Please run /login", nil, false, .notSignedIn),
            ("Failed to authenticate: OAuth token revoked.", nil, false, .notSignedIn),
            ("Session expired. Please run /login to sign in again.", nil, false, .notSignedIn),
            ("Invalid API key · Fix external API key", nil, false, .notSignedIn),
            ("API Error: 401", "authentication_failed", false, .notSignedIn),
            ("No conversation found with session ID: abc", nil, false, .sessionGone),
            ("API Error: Connection error.", nil, false, .offline),
            ("Unable to connect to API. Check your internet connection", nil, false, .offline),
            ("Unable to connect to API (ENOTFOUND)", nil, false, .offline),
            ("Request timed out. Check your internet connection and proxy settings", nil, false, .offline),
            ("You've hit your limit · resets 3pm", nil, false, .limit("You've hit your limit · resets 3pm")),
            ("You’ve hit your usage limit", nil, false, .limit("You’ve hit your usage limit")),
            ("Claude AI usage limit reached|1794057600", nil, false, .limit("Claude AI usage limit reached|1794057600")),
            // Only the line that says it.
            ("warning: /a/path\n  You've hit your limit · resets 3pm \nat main", nil, true,
             .limit("You've hit your limit · resets 3pm")),
            // Known to be the limit, but no line says so: nothing of the text is shown.
            ("API Error: 429 too many", "rate_limit", false, plain),
            ("Something about your plan", nil, true, plain),
            ("", nil, true, plain),
            ("", "rate_limit", false, plain),
            ("API Error: 400 bad request", nil, false, .other("API Error: 400 bad request")),
            ("", nil, false, .other("Claude Code reported an error.")),
        ]
        for (text, kind, rejected, expected) in cases {
            #expect(ClaudeWire.failure(text: text, kind: kind, rateLimited: rejected) == expected, "\(text)")
        }
    }

    @Test func aLineOverTheLimitThrows() throws {
        var reader = ClaudeLineReader(lineLimit: 100)
        #expect(try reader.append(Data((String(repeating: "x", count: 90) + "\n").utf8)) == [.ignored])
        #expect(try reader.append(Data(String(repeating: "x", count: 60).utf8)) == [])
        #expect(throws: (any Error).self) { try reader.append(Data(String(repeating: "x", count: 60).utf8)) }
        var whole = ClaudeLineReader(lineLimit: 100)
        #expect(throws: (any Error).self) { try whole.append(Data((String(repeating: "x", count: 200) + "\n").utf8)) }
    }
}
