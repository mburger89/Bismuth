@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// What a turn sends of the model's own reasoning: `reasoning_content` between tool steps, and `preserve_thinking` only for
/// the families that keep it.
@MainActor
@Suite struct ReasoningTurnTests {
    static let preserveTemplate = "{% if enable_thinking %}<think>{% endif %}{% if preserve_thinking is defined %}{% endif %}"
        + "{% for m in messages %}{{ m.content }}{% endfor %}"

    private static func callText() -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["name": "stub_tool", "arguments": [String: Any]()])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    private func with(name: String, architecture: String, template: String, replies: [[String]] = [["ok"]],
                      _ body: (AppFixture, ChatSession, URL) async throws -> Void) async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-rsn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path], withModels: false,
                               tools: ToolRegistry(tools: [StubTool(name: "stub_tool", group: .files, readOnly: true)]))
        do {
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("model.gguf"), name: name,
                                 architecture: architecture, chatTemplate: template)
            await f.app.refreshModels()
            await f.app.select(model: try f.model(name))
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            try await body(f, session, record)
        } catch {
            await f.tearDown()
            throw error
        }
        await f.tearDown()
    }

    private func params(_ file: URL) -> [GenerateParams] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
    }

    @Test func qwen38FamilyGetsPreserve() async throws {
        try await with(name: "Qwen3.8 Test", architecture: "qwen35moe", template: Self.preserveTemplate) { f, session, _ in
            let model = try f.model("Qwen3.8 Test")
            #expect(f.app.family(for: model) == .qwen38)
            let p = await session.generateParams(requestID: "r")
            #expect(p.preserveThinking == true)
        }
    }

    @Test func qwen38WithoutTheSwitchGetsNone() async throws {
        try await with(name: "Qwen3.8 Test", architecture: "qwen35moe",
                       template: "{% if enable_thinking %}<think>{% endif %}{{ messages }}") { _, session, _ in
            #expect(await session.generateParams(requestID: "r").preserveThinking == nil)
        }
    }

    @Test func qwen36GetsNoPreserve() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe", template: Self.preserveTemplate) { f, session, _ in
            let model = try f.model("Qwen3.6 Test")
            #expect(f.app.family(for: model) == .qwen36)
            #expect(await session.generateParams(requestID: "r").preserveThinking == nil)
        }
    }

    @Test func reasoningReachesTheEngine() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe", template: Self.preserveTemplate,
                       replies: [["<think>plan</think>", Self.callText()], ["done"]]) { f, session, record in
            await f.send("go")
            let sent = params(record)
            #expect(sent.count == 2)
            #expect(sent.first?.messages.contains { $0.reasoningContent != nil } == false)
            let assistants = sent.last?.messages.filter { $0.role == "assistant" } ?? []
            #expect(assistants.count == 1)
            #expect(assistants.first?.reasoningContent == "plan")
            #expect(assistants.first?.toolCalls?.count == 1)
        }
    }
}
