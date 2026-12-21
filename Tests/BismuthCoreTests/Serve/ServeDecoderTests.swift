import Foundation
import Testing
@testable import BismuthCore

@Suite struct ServeDecoderTests {
    // MARK: helpers

    static func fixture(_ name: String, filePath: String = #filePath) throws -> [String: Any] {
        let url = URL(fileURLWithPath: filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name).json")
        let file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(file["body"] as? [String: Any])
    }

    static func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    static func tempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("serve-decode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func decode(_ object: Any, _ api: ServeAPI, root: URL) throws -> ServeRequest {
        try ServeRequestDecoder.decode(data(object), api: api, imageRoot: root)
    }

    static let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    // MARK: captured clients

    @Test func codexTurnOneDecodes() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let r = try Self.decode(Self.fixture("codex-turn1"), .responses, root: root)
        #expect(r.model == "capture-model")
        #expect(r.stream)
        #expect(r.messages.map(\.role) == ["system", "user", "user"])
        #expect(r.messages[0].content.contains("\n\n<skills_instructions>"))
        #expect(r.messages[0].content.hasPrefix("You are a coding agent"))
        #expect(r.messages[1].content.hasPrefix("<environment_context>"))
        #expect(r.messages.last?.content == "run echo hi")
        #expect(r.tools.contains { $0.name == "exec_command" })
        #expect(r.tools.allSatisfy { !$0.isReadOnly && $0.group == .chat })
        #expect(r.thinking == nil)
        #expect(r.skipped.contains("tool web_search"))
    }

    @Test func codexTurnTwoCarriesTheCallAndItsOutput() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let r = try Self.decode(Self.fixture("codex-turn2"), .responses, root: root)
        let call = try #require(r.messages.dropLast().last)
        #expect(call.role == "assistant")
        #expect(call.toolCalls?.count == 1)
        #expect(call.toolCalls?.first?.id == "call_cap1")
        #expect(call.toolCalls?.first?.name == "exec_command")
        #expect(call.toolCalls?.first?.arguments == ["cmd": .string("echo hi")])
        let out = try #require(r.messages.last)
        #expect(out.role == "tool")
        #expect(out.toolCallID == "call_cap1")
        #expect(out.name == "exec_command")
        #expect(out.content.contains("hi"))
    }

    @Test func codexMCPToolsAreExposed() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let r = try Self.decode(Self.fixture("codex-mcp-turn1"), .responses, root: root)
        for name in ["add", "echo", "picture"] {
            #expect(r.tools.contains { $0.name == "mcp__fake__\(name)" })
            #expect(r.toolNames["mcp__fake__\(name)"] == ServeToolName(name: name, namespace: "mcp__fake"))
        }
    }

    @Test func namespacedFunctionCallReplayIsExposed() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        var body = try Self.fixture("codex-mcp-turn1")
        var input = try #require(body["input"] as? [[String: Any]])
        input.append(["type": "function_call", "namespace": "mcp__fake", "name": "add", "call_id": "call_x",
                      "arguments": "{\"a\":1,\"b\":2}"])
        input.append(["type": "function_call_output", "call_id": "call_x", "output": "3"])
        body["input"] = input
        let r = try Self.decode(body, .responses, root: root)
        let call = try #require(r.messages.dropLast().last)
        #expect(call.toolCalls?.first?.name == "mcp__fake__add")
        #expect(call.toolCalls?.first?.arguments["a"] == .number(1))
        let out = try #require(r.messages.last)
        #expect(out.toolCallID == "call_x")
        #expect(out.name == "mcp__fake__add")
        #expect(r.tools.contains { $0.name == "mcp__fake__add" })
    }

    @Test func emptyArgumentsDecodeToEmptyObject() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        for args in ["", "  \n "] {
            let r = try Self.decode(["model": "m", "messages": [
                ["role": "user", "content": "x"],
                ["role": "assistant", "content": "", "tool_calls": [
                    ["id": "c", "type": "function", "function": ["name": "t", "arguments": args]]]],
            ]], .chatCompletions, root: root)
            #expect(r.messages[1].toolCalls?.first?.arguments == [:])
            let r2 = try Self.decode(["model": "m", "input": [
                ["type": "function_call", "call_id": "c", "name": "t", "arguments": args]]], .responses, root: root)
            #expect(r2.messages[0].toolCalls?.first?.arguments == [:])
        }
    }

    @Test func openCodeTurnsDecode() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let one = try Self.decode(Self.fixture("opencode-turn1"), .chatCompletions, root: root)
        #expect(one.stream && one.includeUsage)
        #expect(one.maxTokens == 8192)
        #expect(one.messages.map(\.role) == ["system", "user"])
        #expect(one.tools.contains { $0.name == "shell" })
        let two = try Self.decode(Self.fixture("opencode-turn2"), .chatCompletions, root: root)
        #expect(two.messages.map(\.role) == ["system", "user", "assistant", "tool"])
        let call = try #require(two.messages[2].toolCalls?.first)
        #expect(call.id == "call_cap1")
        #expect(call.arguments["command"] == .string("echo hi"))
        #expect(two.messages[3].toolCallID == "call_cap1")
        #expect(two.messages[3].name == call.name)
    }

    // MARK: leniency

    @Test func unknownItemsAndToolsAreSkipped() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        var body = try Self.fixture("codex-turn1")
        var input = try #require(body["input"] as? [[String: Any]])
        input.insert(["type": "additional_tools", "role": "developer", "tools": []], at: 1)
        input.append(["type": "custom_tool_call", "call_id": "c", "name": "apply_patch", "input": "x"])
        input.append(["type": "brand_new_thing"])
        body["input"] = input
        var tools = try #require(body["tools"] as? [[String: Any]])
        tools.append(["type": "web_search"])
        tools.append(["type": "custom", "name": "apply_patch"])
        body["tools"] = tools
        let r = try Self.decode(body, .responses, root: root)
        for s in ["input item additional_tools", "input item custom_tool_call", "input item brand_new_thing",
                  "tool web_search", "tool custom"] {
            #expect(r.skipped.contains(s), "missing \(s)")
        }
        #expect(r.messages.last?.content == "run echo hi")
    }

    @Test func reasoningItemsWithSummaryOnlyOrContentOnlyAreDropped() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = [
            "model": "m",
            "input": [
                ["type": "message", "role": "user", "content": [["type": "input_text", "text": "hi"]]],
                ["type": "reasoning", "id": "rs_1", "summary": [["type": "summary_text", "text": "s"]], "encrypted_content": NSNull()],
                ["type": "reasoning", "id": "rs_2", "content": [["type": "reasoning_text", "text": "c"]]],
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "ok"]]],
            ],
        ]
        let r = try Self.decode(body, .responses, root: root)
        #expect(r.messages.map(\.role) == ["user", "assistant"])
        #expect(r.skipped.isEmpty)
    }

    @Test func assistantTextBeforeCallsMergesIntoOneMessage() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = [
            "model": "m", "instructions": "be brief",
            "input": [
                ["type": "message", "role": "developer", "content": "dev"],
                ["type": "message", "role": "user", "content": "go"],
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "running"]]],
                ["type": "function_call", "call_id": "a", "name": "t", "arguments": "{\"x\":1}"],
                ["type": "function_call", "call_id": "b", "name": "u", "arguments": "{}"],
                ["type": "function_call_output", "call_id": "a", "output": "A"],
            ],
        ]
        let r = try Self.decode(body, .responses, root: root)
        #expect(r.messages.map(\.role) == ["system", "user", "assistant", "tool"])
        #expect(r.messages[0].content == "be brief\n\ndev")
        #expect(r.messages[2].content == "running")
        #expect(r.messages[2].toolCalls?.map(\.id) == ["a", "b"])
        #expect(r.messages[3].name == "t")
    }

    @Test func functionCallOutputAsContentArray() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = [
            "model": "m",
            "input": [
                ["type": "message", "role": "user", "content": "look"],
                ["type": "function_call", "call_id": "p", "name": "picture", "arguments": "{}"],
                ["type": "function_call_output", "call_id": "p", "output": [
                    ["type": "input_text", "text": "one"], ["type": "input_text", "text": "two"],
                    ["type": "input_image", "image_url": Self.pixel],
                ]],
            ],
        ]
        let r = try Self.decode(body, .responses, root: root)
        defer { if let d = r.imageDirectory { try? FileManager.default.removeItem(at: d) } }
        let tool = try #require(r.messages.last)
        #expect(tool.content == "one\ntwo")
        let path = try #require(tool.imagePaths?.first)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(path.hasPrefix(try #require(r.imageDirectory).path))
        #expect(path.hasPrefix(root.path))
        #expect(path.hasSuffix(".png"))
    }

    @Test func lateDeveloperMessageBecomesUser() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = [
            "model": "m",
            "input": [
                ["type": "message", "role": "developer", "content": "first"],
                ["type": "message", "role": "system", "content": "second"],
                ["type": "message", "role": "user", "content": "q"],
                ["type": "message", "role": "developer", "content": "late"],
            ],
        ]
        let r = try Self.decode(body, .responses, root: root)
        #expect(r.messages.map(\.role) == ["system", "user", "user"])
        #expect(r.messages[0].content == "first\n\nsecond")
        #expect(r.messages[2].content == "late")
        let chat = try Self.decode(["model": "m", "messages": [
            ["role": "system", "content": "s"], ["role": "user", "content": "q"], ["role": "system", "content": "later"],
        ]], .chatCompletions, root: root)
        #expect(chat.messages.map(\.role) == ["system", "user", "user"])
    }

    @Test func previousResponseIDIsRejected() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        for extra in [["previous_response_id": "resp_1"], ["conversation": "conv_1"]] {
            var body: [String: Any] = ["model": "m", "input": "hi"]
            body.merge(extra) { a, _ in a }
            let error = #expect(throws: ServeError.self) { try Self.decode(body, .responses, root: root) }
            #expect(error?.status == 400)
            #expect(error?.message == "Bismuth doesn't store responses; send the full input.")
            #expect(error?.code == "invalid_request_error")
        }
        let ok = try Self.decode(["model": "m", "input": "hi", "previous_response_id": NSNull()], .responses, root: root)
        #expect(ok.messages.count == 1)
    }

    @Test func httpImageURLIsRejected() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = ["model": "m", "messages": [
            ["role": "user", "content": [
                ["type": "image_url", "image_url": ["url": Self.pixel]],
                ["type": "image_url", "image_url": ["url": "https://example.com/a.png"]],
            ]],
        ]]
        let error = #expect(throws: ServeError.self) { try Self.decode(body, .chatCompletions, root: root) }
        #expect(error?.status == 400)
        #expect(error?.message == "Bismuth only takes images sent inline as data: URLs.")
        // The first image was written before the second failed; the failed request must not leave it behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func chatUserImagesAreWritten() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = ["model": "m", "messages": [
            ["role": "user", "content": [["type": "text", "text": "what"], ["type": "image_url", "image_url": ["url": Self.pixel]]]],
        ]]
        let r = try Self.decode(body, .chatCompletions, root: root)
        defer { if let d = r.imageDirectory { try? FileManager.default.removeItem(at: d) } }
        #expect(r.messages[0].content == "what")
        #expect(r.messages[0].imagePaths?.count == 1)
    }

    @Test func badArgumentsJSONIsKeptRaw() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let body: [String: Any] = ["model": "m", "messages": [
            ["role": "user", "content": "x"],
            ["role": "assistant", "content": NSNull(), "tool_calls": [
                ["id": "c1", "type": "function", "function": ["name": "t", "arguments": "{oops"]],
            ]],
            ["role": "tool", "tool_call_id": "c1", "content": "r"],
            ["role": "tool", "tool_call_id": "unknown", "content": "r2"],
        ]]
        let r = try Self.decode(body, .chatCompletions, root: root)
        #expect(r.messages[1].toolCalls?.first?.arguments == ["_raw": .string("{oops")])
        #expect(r.messages[1].content == "")
        #expect(r.messages[2].name == "t")
        #expect(r.messages[3].name == nil)
    }

    @Test func thinkingMapping() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        func chat(_ extra: [String: Any]) throws -> Bool? {
            var b: [String: Any] = ["model": "m", "messages": [["role": "user", "content": "x"]]]
            b.merge(extra) { a, _ in a }
            return try Self.decode(b, .chatCompletions, root: root).thinking
        }
        func responses(_ extra: [String: Any]) throws -> Bool? {
            var b: [String: Any] = ["model": "m", "input": "x"]
            b.merge(extra) { a, _ in a }
            return try Self.decode(b, .responses, root: root).thinking
        }
        #expect(try chat([:]) == nil)
        #expect(try chat(["reasoning_effort": "none"]) == false)
        #expect(try chat(["reasoning_effort": "minimal"]) == false)
        #expect(try chat(["reasoning_effort": "low"]) == true)
        #expect(try chat(["reasoning_effort": "high"]) == true)
        #expect(try chat(["chat_template_kwargs": ["enable_thinking": false]]) == false)
        #expect(try chat(["chat_template_kwargs": ["enable_thinking": true]]) == true)
        #expect(try responses([:]) == nil)
        #expect(try responses(["reasoning": ["summary": "auto"]]) == nil)
        #expect(try responses(["reasoning": NSNull()]) == nil)
        #expect(try responses(["reasoning": ["effort": "none"]]) == false)
        #expect(try responses(["reasoning": ["effort": "minimal"]]) == false)
        #expect(try responses(["reasoning": ["effort": "medium"]]) == true)
    }

    @Test func toolChoiceNoneDropsTools() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let fn: [String: Any] = ["type": "function", "function": ["name": "t", "parameters": ["type": "object"]]]
        let chat = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]], "tools": [fn],
                                    "tool_choice": "none"], .chatCompletions, root: root)
        #expect(chat.tools.isEmpty && chat.toolChoiceNone)
        let kept = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]], "tools": [fn],
                                    "tool_choice": "required"], .chatCompletions, root: root)
        #expect(kept.tools.count == 1 && !kept.toolChoiceNone)
        let resp = try Self.decode(["model": "m", "input": "x", "tool_choice": "none",
                                    "tools": [["type": "function", "name": "t"]]], .responses, root: root)
        #expect(resp.tools.isEmpty && resp.toolChoiceNone)
    }

    @Test func samplingAndMalformedBodies() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let r = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]], "temperature": 0.5,
                                 "top_p": 0.9, "max_tokens": 64, "seed": 7], .chatCompletions, root: root)
        #expect(r.temperature == 0.5 && r.topP == 0.9 && r.maxTokens == 64 && r.seed == 7)
        let error = #expect(throws: ServeError.self) {
            try ServeRequestDecoder.decode(Data("[1]".utf8), api: .chatCompletions, imageRoot: root)
        }
        #expect(error?.status == 400)
        #expect(throws: ServeError.self) { try Self.decode(["messages": []], .chatCompletions, root: root) }
    }

    @Test func presencePenaltyDecoded() throws {
        let root = try Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let r = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]], "presence_penalty": 0.5],
                                .chatCompletions, root: root)
        #expect(r.presencePenalty == 0.5)
        let high = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]], "presence_penalty": 5.0],
                                   .chatCompletions, root: root)
        #expect(high.presencePenalty == 2)
        let none = try Self.decode(["model": "m", "messages": [["role": "user", "content": "x"]]], .chatCompletions, root: root)
        #expect(none.presencePenalty == nil)
    }
}
