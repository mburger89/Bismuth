import BismuthCore
import Foundation
import Testing
@testable import BismuthEngine

/// Live check of the Inkling 2 format against the real model. Gated by `BISMUTH_LIVE=1`; needs `BISMUTH_TEST_MODEL` to point
/// at the Inkling 2 GGUF (skipped when unset). Prints `LIVE_INKLING` lines: the translated stream, the parsed calls, the
/// helper's stderr tail, timings. One model at a time on a shared Mac:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 BISMUTH_TEST_MODEL=<gguf> swift test --no-parallel --filter LiveInklingTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"
    && !(ProcessInfo.processInfo.environment["BISMUTH_TEST_MODEL"] ?? "").isEmpty)) struct LiveInklingTests {
    static let prompt = "give me an image of a cat it can be a link or actual image"
    static let search = ToolSpec(
        name: "web_search", description: "Search the web. Returns up to 10 numbered results with title, URL and snippet.",
        parameters: .object(["type": .string("object"),
                             "properties": .object(["query": .object(["type": .string("string"), "description": .string("What to search for.")])]),
                             "required": .array([.string("query")])]),
        isReadOnly: true, group: .web)
    static let sampling = Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, seed: UInt32(ProcessInfo.processInfo.environment["BISMUTH_LIVE_SEED"] ?? "") ?? 1, maxTokens: 1500)

    struct Outcome { var text = ""; var calls: [ToolCall] = []; var malformed: [String] = []; var result: GenerateResult? }

    /// Runs one generation and parses it as the app does (ThinkingSplitter then ToolCallParser).
    static func run(_ client: EngineClient, _ params: GenerateParams, format: ToolFormat) async throws -> Outcome {
        var out = Outcome()
        var parser = ToolCallParser(format: format, specs: params.tools ?? [])
        for try await event in await client.generate(params) {
            switch event {
            case .text(let piece):
                out.text += piece
                for p in parser.feed(piece) { absorb(p, &out) }
            case .finished(let r): out.result = r
            }
        }
        for p in parser.flush() { absorb(p, &out) }
        return out
    }

    static func absorb(_ p: ParsedPiece, _ out: inout Outcome) {
        switch p {
        case .call(let c), .bareCall(let c): out.calls.append(c)
        case .malformed(let raw, let reason): out.malformed.append("\(reason): \(raw)")
        case .text: break
        }
    }

    static func report(_ label: String, _ o: Outcome, _ client: EngineClient, _ loaded: LoadResult) async {
        let stderr = await client.helperStderrTail
        let r = o.result
        print("LIVE_INKLING [\(label)] fallback=\(loaded.chatTemplateFallback) format=\(loaded.toolFormat) opensThinking=\(loaded.opensThinking)")
        print("LIVE_INKLING [\(label)] stop=\(String(describing: r?.stopReason)) gen=\(r?.generatedTokens ?? -1) ttft=\(Int(r?.timeToFirstTokenMs ?? -1))ms tps=\(String(format: "%.1f", r?.tokensPerSecond ?? 0)) prompt=\(r?.promptTokens ?? -1)")
        print("LIVE_INKLING [\(label)] translated stream:\n<<<\(o.text)>>>")
        print("LIVE_INKLING [\(label)] calls=\(o.calls.map { "\($0.name) \($0.arguments)" }) malformed=\(o.malformed)")
        print("LIVE_INKLING [\(label)] stderr tail:\n\(stderr)")
    }

    static func withEngine(_ body: (EngineClient, LoadResult) async throws -> Void) async throws {
        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: LiveEngineTests.modelPath, contextLength: 8192, kvCache: .f16, gpuLayers: -1))
            try await body(client, loaded)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    @Test func thinkingOnCallThenAnswer() async throws {
        try await Self.withEngine { client, loaded in
            #expect(!loaded.chatTemplateFallback)
            #expect(loaded.toolFormat == .hermesJSON)
            let user = WireMessage(role: "user", content: Self.prompt)
            let first = try await Self.run(client, GenerateParams(requestID: "a1", messages: [user], sampling: Self.sampling, thinking: true,
                                                                   tools: [Self.search], toolGrammar: true), format: loaded.toolFormat)
            await Self.report("1 thinking on, step 1", first, client, loaded)
            #expect(first.text.contains("<think>"))
            #expect(first.calls.first?.name == "web_search")
            let tail = await client.helperStderrTail
            #expect(!tail.contains("rejected"))
            #expect(!tail.contains("not a single token"))

            let call = first.calls.first
            let wireCall = WireToolCall(id: "call_1", name: "web_search", arguments: call?.arguments ?? ["query": .string("cat image")])
            let messages = [user,
                            WireMessage(role: "assistant", content: "", toolCalls: [wireCall]),
                            WireMessage(role: "tool", content: "1. Cat photo - https://upload.wikimedia.org/wikipedia/commons/3/3a/Cat03.jpg\n2. Another cat - https://upload.wikimedia.org/wikipedia/commons/4/4d/Cat_November_2010-1a.jpg\n3. Kitten - https://upload.wikimedia.org/wikipedia/commons/1/15/Cat_August_2010-4.jpg",
                                        toolCallID: "call_1", name: "web_search")]
            let second = try await Self.run(client, GenerateParams(requestID: "a2", messages: messages, sampling: Self.sampling, thinking: true,
                                                                    tools: [Self.search], toolGrammar: true), format: loaded.toolFormat)
            await Self.report("2 thinking on, step 2 (tool result)", second, client, loaded)
        }
    }

    @Test func thinkingOff() async throws {
        try await Self.withEngine { client, loaded in
            let user = WireMessage(role: "user", content: Self.prompt)
            let out = try await Self.run(client, GenerateParams(requestID: "b1", messages: [user], sampling: Self.sampling, thinking: false,
                                                                 tools: [Self.search], toolGrammar: true), format: loaded.toolFormat)
            await Self.report("3 thinking off", out, client, loaded)
        }
    }
}
