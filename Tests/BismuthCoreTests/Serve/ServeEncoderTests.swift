import Foundation
import Testing
@testable import BismuthCore

/// Repeatable ids: `<prefix>` plus a 24-digit counter.
final class SeqIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next(_ prefix: String) -> String {
        lock.lock(); defer { lock.unlock() }
        n += 1
        return prefix + String(format: "%024d", n)
    }
    func run<T>(_ body: () throws -> T) rethrows -> T {
        try ServeIDs.$generator.withValue({ [self] in next($0) }) { try body() }
    }
}

@Suite struct ServeEncoderTests {
    // MARK: fixtures

    static let result = GenerateResult(stopReason: .endOfText, promptTokens: 120, generatedTokens: 30,
                                       timeToFirstTokenMs: 10, tokensPerSecond: 50, promptTokensPerSecond: 500,
                                       cachedPromptTokens: 100)
    static let call = ToolCall(id: "call_AAAAAAAAAAAAAAAAAAAAAAAA", name: "add", arguments: ["a": .number(1), "b": .number(2)])
    static let deltas: [ServeDelta] = [.thinking("Let me "), .thinking("think."), .text("Hello"), .text(" world"), .toolCall(call)]

    static func goldenURL(_ name: String, filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/golden/\(name)")
    }

    /// One parsed SSE block: its `event:` name (if any) and its data, parsed as JSON or kept as text (`[DONE]`).
    struct Block: Equatable { var event: String?; var json: JSONValue?; var text: String? }

    static func blocks(_ s: String) -> [Block] {
        s.components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { chunk in
            var b = Block()
            for line in chunk.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("event: ") { b.event = String(line.dropFirst(7)) }
                if line.hasPrefix("data: ") {
                    let d = String(line.dropFirst(6))
                    if let v = JSONValue.parse(Data(d.utf8)) { b.json = v } else { b.text = d }
                }
            }
            return b
        }
    }

    /// Compares against a golden file after normalising JSON key order. `BISMUTH_WRITE_GOLDEN=1` rewrites the file.
    static func expectGolden(_ name: String, _ actual: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let url = goldenURL(name)
        if ProcessInfo.processInfo.environment["BISMUTH_WRITE_GOLDEN"] == "1" {
            try actual.write(to: url, atomically: true, encoding: .utf8)
        }
        let golden = try String(contentsOf: url, encoding: .utf8)
        if name.hasSuffix(".sse") {
            #expect(blocks(actual) == blocks(golden), sourceLocation: sourceLocation)
        } else {
            let a = JSONValue.parse(Data(actual.utf8)), g = JSONValue.parse(Data(golden.utf8))
            #expect(a != nil && a == g, sourceLocation: sourceLocation)
        }
    }

    static func chat(stream: Bool, includeUsage: Bool = true, deltas: [ServeDelta] = deltas, end: ServeFinish = .completed(result),
                     toolNames: [String: ServeToolName] = [:]) -> String {
        var e = ServeChatCompletionsEncoder(model: "qwen", stream: stream, includeUsage: includeUsage, toolNames: toolNames, created: 1_700_000_000)
        var data = e.opening()
        for d in deltas { data += e.encode(d) }
        data += e.finish(end)
        return String(decoding: data, as: UTF8.self)
    }

    static func responses(stream: Bool, deltas: [ServeDelta] = deltas, end: ServeFinish = .completed(result),
                          toolNames: [String: ServeToolName] = [:]) -> String {
        var e = ServeResponsesEncoder(model: "qwen", stream: stream, toolNames: toolNames, created: 1_700_000_000)
        var data = e.opening()
        for d in deltas { data += e.encode(d) }
        data += e.finish(end)
        return String(decoding: data, as: UTF8.self)
    }

    static let namespaced: [String: ServeToolName] = ["mcp__fake__add": ServeToolName(name: "add", namespace: "mcp__fake")]
    static let namespacedDeltas: [ServeDelta] = [
        .toolCall(ToolCall(id: "call_BBBBBBBBBBBBBBBBBBBBBBBB", name: "mcp__fake__add", arguments: ["a": .number(1)]))]

    // MARK: Chat Completions

    @Test func chatStreamingGolden() throws {
        let out = SeqIDs().run { Self.chat(stream: true) }
        try Self.expectGolden("chat-stream.sse", out)
        #expect(out.hasPrefix("data: {"))
        #expect(out.hasSuffix("data: [DONE]\n\n"))
    }

    @Test func chatStreamingWithoutUsageOmitsUsageChunk() {
        let out = SeqIDs().run { Self.chat(stream: true, includeUsage: false) }
        #expect(!out.contains("\"usage\""))
        #expect(out.contains("\"finish_reason\":\"tool_calls\""))
    }

    @Test func chatFinishReasons() {
        func reason(_ deltas: [ServeDelta], _ end: ServeFinish) -> String {
            let out = SeqIDs().run { Self.chat(stream: true, deltas: deltas, end: end) }
            let r = Self.blocks(out).compactMap { $0.json?["choices"]?.arrayValue?.first?["finish_reason"]?.stringValue }
            return r.last ?? ""
        }
        var max = Self.result; max.stopReason = .maxTokens
        #expect(reason([.text("x")], .completed(Self.result)) == "stop")
        #expect(reason([.text("x")], .completed(max)) == "length")
        #expect(reason([.toolCall(Self.call)], .completed(Self.result)) == "tool_calls")
        #expect(reason([.text("x")], .stoppedInBismuth(nil)) == "stop")
    }

    @Test func chatNonStreamingGolden() throws {
        let out = SeqIDs().run { Self.chat(stream: false) }
        try Self.expectGolden("chat-nonstream.json", out)
    }

    @Test func chatNonStreamingEmitsNothingBeforeFinish() {
        var e = ServeChatCompletionsEncoder(model: "m", stream: false, includeUsage: false, toolNames: [:], created: 1)
        #expect(e.opening().isEmpty)
        #expect(e.encode(.text("x")).isEmpty)
    }

    @Test func chatErrorMidStreamGolden() throws {
        let err = ServeError.contextFull(model: "qwen", tokens: 9000)
        let out = SeqIDs().run { Self.chat(stream: true, deltas: [.text("Hi")], end: .failed(err)) }
        try Self.expectGolden("chat-error.sse", out)
        #expect(out.hasSuffix("data: [DONE]\n\n"))
    }

    @Test func chatNonStreamingFailureIsTheErrorBody() {
        let err = ServeError.contextFull(model: "qwen", tokens: 9000)
        let out = Self.chat(stream: false, deltas: [], end: .failed(err))
        #expect(JSONValue.parse(Data(out.utf8)) == JSONValue.parse(err.body()))
        #expect(ServeHTTPStatus.forNonStreaming(.failed(err)) == 400)
        #expect(ServeHTTPStatus.forNonStreaming(.completed(Self.result)) == 200)
        #expect(ServeHTTPStatus.forNonStreaming(.stoppedInBismuth(nil)) == 200)
    }

    @Test func chatEscapesText() {
        let out = SeqIDs().run { Self.chat(stream: true, deltas: [.text("a\"b\\c\nd\u{1}é😀")], end: .completed(Self.result)) }
        let texts = Self.blocks(out).compactMap { $0.json?["choices"]?.arrayValue?.first?["delta"]?["content"]?.stringValue }
        #expect(texts.contains("a\"b\\c\nd\u{1}é😀"))
    }

    // MARK: Responses

    @Test func responsesStreamingGolden() throws {
        let out = SeqIDs().run { Self.responses(stream: true) }
        try Self.expectGolden("responses-stream.sse", out)
        #expect(out.hasPrefix("event: response.created\ndata: {"))
        #expect(out.hasSuffix("\n\n"))
    }

    @Test func responsesNonStreamingGolden() throws {
        let out = SeqIDs().run { Self.responses(stream: false) }
        try Self.expectGolden("responses-nonstream.json", out)
    }

    @Test func responsesNonStreamingKeepsProductionOrder() {
        let out = SeqIDs().run { Self.responses(stream: false, deltas: [.text("a"), .toolCall(Self.call), .text("b")]) }
        let types = JSONValue.parse(Data(out.utf8))?["output"]?.arrayValue?.compactMap { $0["type"]?.stringValue }
        #expect(types == ["message", "function_call", "message"])
    }

    @Test func responsesInterruptedGolden() throws {
        let out = SeqIDs().run { Self.responses(stream: true, deltas: [.text("Partial")], end: .stoppedInBismuth(Self.result)) }
        try Self.expectGolden("responses-interrupted.sse", out)
    }

    @Test func responsesFailedGolden() throws {
        let err = ServeError.contextFull(model: "qwen", tokens: 9000)
        let out = SeqIDs().run { Self.responses(stream: true, deltas: [], end: .failed(err)) }
        try Self.expectGolden("responses-failed.sse", out)
        #expect(out.contains("\"code\":\"context_length_exceeded\""))
    }

    @Test func responsesMaxTokensIsIncomplete() {
        var max = Self.result; max.stopReason = .maxTokens
        let out = SeqIDs().run { Self.responses(stream: true, deltas: [.text("cut")], end: .completed(max)) }
        let last = Self.blocks(out).last
        #expect(last?.event == "response.incomplete")
        #expect(last?.json?["response"]?["incomplete_details"]?["reason"]?.stringValue == "max_output_tokens")
    }

    @Test func responsesMaxTokensFromBismuthSettingIsCompleted() {
        var max = Self.result; max.stopReason = .maxTokens
        var e = ServeResponsesEncoder(model: "qwen", stream: true, toolNames: [:], created: 1, capSetByClient: false)
        _ = e.opening()
        _ = e.encode(.text("cut"))
        let out = String(decoding: e.finish(.completed(max)), as: UTF8.self)
        #expect(Self.blocks(out).last?.event == "response.completed")
        #expect(!out.contains("incomplete_details"))
        // Chat Completions says "length" either way.
        let chat = SeqIDs().run { Self.chat(stream: true, deltas: [.text("x")], end: .completed(max)) }
        #expect(chat.contains("\"finish_reason\":\"length\""))
    }

    /// Pins the exact bytes of the framing, which the parsed goldens do not.
    @Test func wireFramingIsExact() {
        let resp = SeqIDs().run { Self.responses(stream: true) }
        let first = resp.components(separatedBy: "\n\n")[0]
        let lines = first.components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines[0] == "event: response.created")
        #expect(lines[1].hasPrefix("data: {\"type\":\"response.created\",\"sequence_number\":0,"))
        #expect(resp.hasPrefix("event: response.created\ndata: {"))
        #expect(resp.hasSuffix("}\n\n"))
        let chat = SeqIDs().run { Self.chat(stream: true) }
        let chunks = chat.components(separatedBy: "\n\n")
        #expect(chunks.last == "")   // ends with the blank-line separator
        #expect(chunks.dropLast().allSatisfy { $0.hasPrefix("data: ") && !$0.contains("\n") })
        #expect(chunks.dropLast().last == "data: [DONE]")
        #expect(chat.hasSuffix("}\n\ndata: [DONE]\n\n"))
    }

    @Test func namespaceRoundTripGolden() throws {
        let out = SeqIDs().run { Self.responses(stream: true, deltas: Self.namespacedDeltas, toolNames: Self.namespaced) }
        try Self.expectGolden("responses-namespace.sse", out)
        let done = Self.blocks(out).first { $0.event == "response.output_item.done" }
        #expect(done?.json?["item"]?["name"]?.stringValue == "add")
        #expect(done?.json?["item"]?["namespace"]?.stringValue == "mcp__fake")
    }

    @Test func unmappedNameHasNoNamespace() {
        let out = SeqIDs().run { Self.responses(stream: false) }
        let item = JSONValue.parse(Data(out.utf8))?["output"]?.arrayValue?.first { $0["type"]?.stringValue == "function_call" }
        #expect(item?["name"]?.stringValue == "add")
        #expect(item?["namespace"] == nil)
        #expect(item?["arguments"]?.stringValue == "{\"a\":1,\"b\":2}")
    }

    // MARK: round trip

    @Test func codexDecodesWhatWeEncode() throws {
        let out = SeqIDs().run { Self.responses(stream: false, toolNames: Self.namespaced) }
        let output = try #require(JSONValue.parse(Data(out.utf8))?["output"]?.arrayValue)
        let input: [JSONValue] = [
            .object(["type": .string("message"), "role": .string("user"),
                     "content": .array([.object(["type": .string("input_text"), "text": .string("add 1 and 2")])])])
        ] + output
        let body = try JSONEncoder().encode(JSONValue.object(["model": .string("qwen"), "input": .array(input)]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("serve-rt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let req = try ServeRequestDecoder.decode(body, api: .responses, imageRoot: root)
        #expect(req.skipped.isEmpty)
        let assistant = try #require(req.messages.last)
        #expect(assistant.role == "assistant")
        #expect(assistant.content.contains("Hello world"))
        #expect(assistant.toolCalls?.map(\.id) == ["call_AAAAAAAAAAAAAAAAAAAAAAAA"])
        #expect(assistant.toolCalls?.first?.arguments == ["a": .number(1), "b": .number(2)])
        #expect(!req.messages.contains { $0.content.contains("Let me think") })
    }

    @Test func namespacedCallRoundTrips() throws {
        let out = SeqIDs().run { Self.responses(stream: false, deltas: Self.namespacedDeltas, toolNames: Self.namespaced) }
        let output = try #require(JSONValue.parse(Data(out.utf8))?["output"]?.arrayValue)
        let body = try JSONEncoder().encode(JSONValue.object(["model": .string("qwen"), "input": .array(output)]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("serve-rt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let req = try ServeRequestDecoder.decode(body, api: .responses, imageRoot: root)
        #expect(req.messages.last?.toolCalls?.first?.name == "mcp__fake__add")
        #expect(req.messages.last?.toolCalls?.first?.id == "call_BBBBBBBBBBBBBBBBBBBBBBBB")
    }
}

@Suite struct ServeEncoderPerf {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func encodeCostPerDelta() {
        let n = 10_000
        let clock = ContinuousClock()
        var chat = ServeChatCompletionsEncoder(model: "qwen", stream: true, includeUsage: true, toolNames: [:], created: 1)
        var bytes = 0
        let c = clock.measure { for _ in 0..<n { bytes += chat.encode(.text("Hello world, this is a token run. ")).count } }
        var resp = ServeResponsesEncoder(model: "qwen", stream: true, toolNames: [:], created: 1)
        _ = resp.opening()
        let r = clock.measure { for _ in 0..<n { bytes += resp.encode(.text("Hello world, this is a token run. ")).count } }
        func us(_ d: Duration) -> Double { (Double(d.components.seconds) * 1e6 + Double(d.components.attoseconds) / 1e12) / Double(n) }
        print("PERF chat us/delta=\(us(c)) responses us/delta=\(us(r)) bytes=\(bytes)")
        #expect(us(c) < 50)
        #expect(us(r) < 50)
    }
}
