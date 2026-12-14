import BismuthCore
import Foundation
import Testing

/// Drives the real `bismuth-engine-mlx` with a real MLX model. Gated by `BISMUTH_LIVE=1`; needs `BISMUTH_LIVE_MLX_MODEL`
/// (an MLX model folder, Qwen3.5 4B 4-bit). Run one at a time on a shared Mac.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveMLXEngineTests {
    static var modelPath: String {
        ProcessInfo.processInfo.environment["BISMUTH_LIVE_MLX_MODEL"] ?? ""
    }

    static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_MLX_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let release = root.appendingPathComponent(".build/release/bismuth-engine-mlx")
        if FileManager.default.isExecutableFile(atPath: release.path) { return release }
        return root.appendingPathComponent(".build/debug/bismuth-engine-mlx")
    }

    static func withEngine(contextLength: Int = 8192,
                           _ body: (EngineClient, LoadResult) async throws -> Void) async throws {
        try #require(!modelPath.isEmpty, "set BISMUTH_LIVE_MLX_MODEL")
        let client = EngineClient(executable: engineURL())
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: modelPath, contextLength: contextLength, kvCache: .f16, gpuLayers: -1))
            try await body(client, loaded)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    @Test func liveLoadReportsQwenFacts() async throws {
        try await Self.withEngine { client, loaded in
            #expect(loaded.contextLength == 8192)
            #expect(loaded.toolFormat == .qwenXML)
            #expect(!loaded.chatTemplateFallback)
            #expect(!loaded.canSeeImages)
            #expect(try await client.status().loadedModelPath == Self.modelPath)
            try await client.unload()
            #expect(try await client.status().loadedModelPath == nil)
            print("LIVE_MLX load=\(Int(loaded.loadMilliseconds))ms")
        }
    }

    @Test func liveContextCapsAtTrained() async throws {
        try await Self.withEngine(contextLength: 1_000_000) { _, loaded in
            #expect(loaded.contextLength == 262_144)
        }
    }

    // MARK: - Generation

    static let sampling = Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, seed: 1, maxTokens: 64)

    static func request(_ id: String, _ text: String, sampling: Sampling = sampling, thinking: Bool = false,
                        tools: [ToolSpec]? = nil) -> GenerateParams {
        GenerateParams(requestID: id, messages: [WireMessage(role: "user", content: text)], sampling: sampling,
                       thinking: thinking, tools: tools)
    }

    static func collect(_ stream: AsyncThrowingStream<GenerateEvent, Error>, onPiece: (Int) async -> Void = { _ in }) async throws
        -> (pieces: [String], result: GenerateResult?) {
        var pieces: [String] = []
        var result: GenerateResult?
        for try await event in stream {
            switch event {
            case .text(let text):
                pieces.append(text)
                await onPiece(pieces.count)
            case .finished(let r): result = r
            }
        }
        return (pieces, result)
    }

    @Test func liveStreamsAReply() async throws {
        try await Self.withEngine { client, _ in
            let (pieces, result) = try await Self.collect(client.generate(Self.request("r1", "Say hello.")))
            let r = try #require(result)
            #expect(!pieces.isEmpty)
            #expect(r.stopReason == .endOfText || r.stopReason == .maxTokens)
            #expect(r.generatedTokens > 0)
            print("LIVE_MLX ttft=\(Int(r.timeToFirstTokenMs))ms tps=\(r.tokensPerSecond) promptTps=\(r.promptTokensPerSecond)")
        }
    }

    @Test func liveThinkingOnThenOff() async throws {
        try await Self.withEngine { client, loaded in
            var sampling = Self.sampling
            sampling.maxTokens = 400
            let on = try await Self.collect(client.generate(Self.request("t1", "What is 17*23? Answer briefly.", sampling: sampling, thinking: true)))
            let onText = on.pieces.joined()
            #expect(onText.contains(loaded.opensThinking ? "</think>" : "<think>"))
            let off = try await Self.collect(client.generate(Self.request("t2", "What is 17*23? Answer briefly.", sampling: sampling, thinking: false)))
            let offText = off.pieces.joined()
            #expect(!offText.contains("<think>") && !offText.contains("</think>"))
        }
    }

    @Test func liveCancelStopsBetweenTokens() async throws {
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 64
            sampling.ignoreEOS = true
            let (_, result) = try await Self.collect(client.generate(Self.request("c1", "Count from one to one hundred.", sampling: sampling))) { count in
                if count == 3 { await client.cancel(requestID: "c1") }
            }
            let r = try #require(result)
            #expect(r.stopReason == .cancelled)
            #expect(r.generatedTokens < 64)
        }
    }

    @Test func liveContextFullAtLimit() async throws {
        try await Self.withEngine(contextLength: 512) { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = nil
            sampling.ignoreEOS = true
            let filler = Array(repeating: "alpha", count: 300).joined(separator: " ")
            let (_, result) = try await Self.collect(client.generate(Self.request("x1", "Repeat after me: " + filler, sampling: sampling)))
            let r = try #require(result)
            #expect(r.stopReason == .contextFull)
            #expect(r.promptTokens + r.generatedTokens == 512)
        }
    }

    @Test func liveIgnoreEOSRunsToMaxTokens() async throws {
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 32
            sampling.ignoreEOS = true
            let (_, result) = try await Self.collect(client.generate(Self.request("e1", "Say hi.", sampling: sampling)))
            let r = try #require(result)
            #expect(r.generatedTokens == 32)
            #expect(r.stopReason == .maxTokens)
        }
    }

    @Test func liveToolCallComesOutAsQwenXML() async throws {
        let spec = ToolSpec(name: "read_file", description: "Read a text file.",
                            parameters: .object(["type": .string("object"),
                                                 "properties": .object(["path": .object(["type": .string("string"), "description": .string("File path")])]),
                                                 "required": .array([.string("path")])]),
                            isReadOnly: true, group: .files)
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 300
            let (pieces, _) = try await Self.collect(client.generate(Self.request("q1", "Use the read_file tool to read notes.txt.", sampling: sampling, thinking: false, tools: [spec])))
            var parser = ToolCallParser(format: .qwenXML, specs: [spec])
            var calls: [ToolCall] = []
            for piece in pieces { for p in parser.feed(piece) { if case .call(let c) = p { calls.append(c) } } }
            for p in parser.flush() { if case .call(let c) = p { calls.append(c) } }
            #expect(calls.count == 1)
            #expect(calls.first?.name == "read_file")
            if case .string(let path)? = calls.first?.arguments["path"] { #expect(path.contains("notes.txt")) } else { Issue.record("no path argument") }
        }
    }
}
