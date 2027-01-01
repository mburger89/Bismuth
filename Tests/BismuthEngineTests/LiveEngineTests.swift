import BismuthCore
import Foundation
import Testing
import llama
@testable import BismuthEngine

/// Drives the real `bismuth-engine` with a real model. Gated by `BISMUTH_LIVE=1`; run one at a time on a shared Mac:
/// `swift build --product bismuth-engine && BISMUTH_LIVE=1 swift test --no-parallel --filter LiveEngineTests`.
/// `BISMUTH_TEST_MODEL` picks the GGUF (default: the LM Studio Nemotron 3 Nano 4B Q4_K_M).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveEngineTests {
    static var modelPath: String {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_MODEL"], !path.isEmpty { return path }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/models/lmstudio-community/NVIDIA-Nemotron-3-Nano-4B-GGUF/NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf").path
    }

    static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        // Tests/BismuthEngineTests/LiveEngineTests.swift -> package root.
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/bismuth-engine")
    }

    static let sampling = Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, seed: 1, maxTokens: 64)

    /// Runs `body` against a started, loaded engine and always stops it afterwards.
    static func withEngine(contextLength: Int = 4096, kvCache: KVCacheType = .f16,
                           _ body: (EngineClient, LoadResult) async throws -> Void) async throws {
        let client = EngineClient(executable: engineURL())
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: modelPath, contextLength: contextLength, kvCache: kvCache, gpuLayers: -1))
            try await body(client, loaded)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    static func request(_ id: String, _ text: String, sampling: Sampling = sampling, thinking: Bool = false) -> GenerateParams {
        GenerateParams(requestID: id, messages: [WireMessage(role: "user", content: text)], sampling: sampling, thinking: thinking)
    }

    /// Collects the pieces and the final result of one generation.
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

    @Test func liveGeneratesNonEmptyReply() async throws {
        try await Self.withEngine { client, loaded in
            let (pieces, result) = try await Self.collect(await client.generate(Self.request("r1", "Say hello.")))
            let r = try #require(result)
            #expect(!pieces.isEmpty)
            #expect(r.stopReason == .endOfText || r.stopReason == .maxTokens)
            #expect(r.generatedTokens > 0)
            print("LIVE_TIMING load=\(Int(loaded.loadMilliseconds))ms ttft=\(Int(r.timeToFirstTokenMs))ms "
                + "tps=\(String(format: "%.1f", r.tokensPerSecond)) promptTps=\(String(format: "%.1f", r.promptTokensPerSecond)) "
                + "promptTokens=\(r.promptTokens) generated=\(r.generatedTokens) fallback=\(loaded.chatTemplateFallback)")
        }
    }

    /// llama_decode returns before Metal is done, so a reading clock stopped there reports a speed the reply never saw. A
    /// prompt of one batch shows it most: nearly all of it is still being computed.
    @Test func liveReadingTimeCoversTheRead() async throws {
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 8
            let text = String(repeating: "The keeper trims the lamp and counts the ships. ", count: 30)
            let (_, result) = try await Self.collect(await client.generate(Self.request("read", text, sampling: sampling)))
            let r = try #require(result)
            let readingMs = Double(r.promptTokens - (r.cachedPromptTokens ?? 0)) / r.promptTokensPerSecond * 1000
            print("LIVE_READING promptTokens=\(r.promptTokens) reading=\(Int(readingMs))ms ttft=\(Int(r.timeToFirstTokenMs))ms")
            #expect(readingMs > r.timeToFirstTokenMs / 2)
        }
    }

    /// Prints cold and warm timings for the performance comparison with LM Studio; asserts only that they are sane.
    @Test func liveTimings() async throws {
        try await Self.withEngine { client, loaded in
            var sampling = Self.sampling
            sampling.maxTokens = 200
            let story = "Write a long story about a lighthouse keeper and a stubborn seagull."
            for (label, id) in [("cold", "t1"), ("warm", "t2")] {
                let (_, result) = try await Self.collect(await client.generate(Self.request(id, story, sampling: sampling)))
                let r = try #require(result)
                #expect(r.tokensPerSecond > 0)
                print("LIVE_TIMING \(label) load=\(Int(loaded.loadMilliseconds))ms ttft=\(Int(r.timeToFirstTokenMs))ms "
                    + "tps=\(String(format: "%.1f", r.tokensPerSecond)) promptTps=\(String(format: "%.1f", r.promptTokensPerSecond)) "
                    + "promptTokens=\(r.promptTokens) generated=\(r.generatedTokens)")
            }
        }
    }

    /// Turn 2 of a chat shares its history with turn 1: the engine must reuse that prefix and answer much sooner than a
    /// fresh engine given the same prompt.
    @Test func livePrefixReuseSpeedsSecondTurn() async throws {
        let filler = (0..<150).map { "Item \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }
            .joined(separator: "\n")
        let history = [WireMessage(role: "user", content: "Remember this list, then answer briefly.\n" + filler)]
        var sampling = Self.sampling
        sampling.maxTokens = 24
        var warm: GenerateResult?
        var turn2: [WireMessage] = []
        try await Self.withEngine(contextLength: 8192) { client, _ in
            let params1 = GenerateParams(requestID: "p1", messages: history, sampling: sampling, thinking: false)
            let (pieces, first) = try await Self.collect(await client.generate(params1))
            #expect(first?.promptTokens ?? 0 > 1200)
            turn2 = history + [WireMessage(role: "assistant", content: pieces.joined()),
                               WireMessage(role: "user", content: "Say OK.")]
            let params2 = GenerateParams(requestID: "p2", messages: turn2, sampling: sampling, thinking: false)
            let (reply, second) = try await Self.collect(await client.generate(params2))
            #expect(!reply.isEmpty)
            warm = second
        }
        var cold: GenerateResult?
        try await Self.withEngine(contextLength: 8192) { client, _ in
            let params = GenerateParams(requestID: "p3", messages: turn2, sampling: sampling, thinking: false)
            cold = try await Self.collect(await client.generate(params)).result
        }
        let w = try #require(warm), c = try #require(cold)
        print("LIVE_TIMING prefixReuse warmTtft=\(Int(w.timeToFirstTokenMs))ms coldTtft=\(Int(c.timeToFirstTokenMs))ms "
            + "cached=\(w.cachedPromptTokens ?? -1) of \(w.promptTokens)")
        #expect((w.cachedPromptTokens ?? 0) > 1000)
        #expect(w.timeToFirstTokenMs < c.timeToFirstTokenMs * 0.5)
    }

    /// Cancelling turn 1 leaves the cache valid: a follow-up whose prompt extends turn 1's reuses its prefix.
    @Test func liveCancelThenFollowUpReusesPrefix() async throws {
        let filler = (0..<150).map { "Item \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }
            .joined(separator: "\n")
        let history = [WireMessage(role: "user", content: "Here is a list.\n" + filler
            + "\nNow write the integers from 1 to 300, one per line, with no other text.")]
        var sampling = Self.sampling
        sampling.maxTokens = 500
        try await Self.withEngine(contextLength: 8192) { client, _ in
            let stream = await client.generate(GenerateParams(requestID: "c1", messages: history, sampling: sampling, thinking: false))
            let (pieces, first) = try await Self.collect(stream) { count in
                if count == 5 { await client.cancel(requestID: "c1") }
            }
            print("LIVE_TIMING cancelTurn1 stop=\(String(describing: first?.stopReason)) pieces=\(pieces.count) generated=\(first?.generatedTokens ?? -1)")
            #expect(first?.stopReason == .cancelled)
            let follow = history + [WireMessage(role: "assistant", content: pieces.joined()),
                                    WireMessage(role: "user", content: "Say OK.")]
            sampling.maxTokens = 16
            let (reply, second) = try await Self.collect(await client.generate(
                GenerateParams(requestID: "c2", messages: follow, sampling: sampling, thinking: false)))
            #expect(!reply.isEmpty)
            let r = try #require(second)
            print("LIVE_TIMING cancelFollowUp cached=\(r.cachedPromptTokens ?? -1) of \(r.promptTokens) ttft=\(Int(r.timeToFirstTokenMs))ms")
            #expect((r.cachedPromptTokens ?? 0) > 0)
        }
    }

    /// Closing stdin ends the helper with exit 0 and nothing on stderr about a leaked continuation.
    @Test func liveExitsCleanlyOnEOF() async throws {
        let process = Process()
        process.executableURL = Self.engineURL()
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let hello = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\(EngineMethod.hello)\"}".utf8)
        stdin.fileHandleForWriting.write(RPCFrame.encode(hello))
        let reply = stdout.fileHandleForReading.availableData
        #expect(String(decoding: reply, as: UTF8.self).contains("protocolVersion"))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        let errors = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(!errors.contains("MISUSE"))
        #expect(!errors.contains("leaked"))
    }

    /// Greedy turn 2 after a checkpoint restore is token-identical to the same prompt on a fresh engine.
    @Test func liveCheckpointRestoreMatchesColdRun() async throws {
        let filler = (0..<100).map { "Item \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }
            .joined(separator: "\n")
        let history = [WireMessage(role: "user", content: "Here is a list.\n" + filler + "\nSummarise it in one sentence.")]
        let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 48)
        var turn2: [WireMessage] = []
        var warm: (pieces: [String], result: GenerateResult?) = ([], nil)
        try await Self.withEngine(contextLength: 8192) { client, _ in
            let (pieces, _) = try await Self.collect(await client.generate(
                GenerateParams(requestID: "m1", messages: history, sampling: sampling, thinking: false)))
            turn2 = history + [WireMessage(role: "assistant", content: pieces.joined()), WireMessage(role: "user", content: "Now in three words.")]
            warm = try await Self.collect(await client.generate(
                GenerateParams(requestID: "m2", messages: turn2, sampling: sampling, thinking: false)))
        }
        var cold: (pieces: [String], result: GenerateResult?) = ([], nil)
        try await Self.withEngine(contextLength: 8192) { client, _ in
            cold = try await Self.collect(await client.generate(
                GenerateParams(requestID: "m3", messages: turn2, sampling: sampling, thinking: false)))
        }
        #expect((warm.result?.cachedPromptTokens ?? 0) > 500)
        #expect(cold.result?.cachedPromptTokens == 0)
        #expect(!warm.pieces.isEmpty)
        #expect(warm.pieces.joined() == cold.pieces.joined())
    }

    /// Mid-length prompt (544 to 2,048 tokens): the checkpoint sits on a micro-batch boundary, and the restored turn 2
    /// must match a cold run (greedy).
    @Test func liveMidLengthCheckpointRestoreMatchesColdRun() async throws {
        let filler = (0..<45).map { "Item \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }
            .joined(separator: "\n")
        let history = [WireMessage(role: "user", content: "Here is a list.\n" + filler + "\nSummarise it in one sentence.")]
        let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 48)
        var turn2: [WireMessage] = []
        var warm: (pieces: [String], result: GenerateResult?) = ([], nil)
        try await Self.withEngine(contextLength: 4096) { client, _ in
            let (pieces, first) = try await Self.collect(await client.generate(
                GenerateParams(requestID: "k1", messages: history, sampling: sampling, thinking: false)))
            let count = first?.promptTokens ?? 0
            #expect(count > 544 && count < 2048)
            turn2 = history + [WireMessage(role: "assistant", content: pieces.joined()), WireMessage(role: "user", content: "Now in three words.")]
            warm = try await Self.collect(await client.generate(
                GenerateParams(requestID: "k2", messages: turn2, sampling: sampling, thinking: false)))
        }
        var cold: (pieces: [String], result: GenerateResult?) = ([], nil)
        try await Self.withEngine(contextLength: 4096) { client, _ in
            cold = try await Self.collect(await client.generate(
                GenerateParams(requestID: "k3", messages: turn2, sampling: sampling, thinking: false)))
        }
        let cached = warm.result?.cachedPromptTokens ?? 0
        #expect(cached >= 256)
        // The checkpoint sits on an n_ubatch boundary, computed as the engine does (256, or 512 for a MoE model).
        let model = try LlamaModel(path: Self.modelPath, gpuLayers: 0)
        #expect(cached % LlamaGeneration.microBatch(hasExperts: model.hasExperts) == 0)
        #expect(cold.result?.cachedPromptTokens == 0)
        #expect(!warm.pieces.isEmpty)
        #expect(warm.pieces.joined() == cold.pieces.joined())
    }

    /// A checkpoint of an old chat must not pin KV cells once a new, unrelated prompt arrives.
    @Test func liveStaleCheckpointDoesNotStarveNewPrompt() async throws {
        func chat(_ tag: String) -> [WireMessage] {
            let body = (0..<70).map { "\(tag) \($0): the quick brown fox number \($0) jumps over the lazy dog again and again." }
                .joined(separator: "\n")
            return [WireMessage(role: "user", content: body + "\nSay OK.")]
        }
        var sampling = Self.sampling
        sampling.maxTokens = 8
        try await Self.withEngine(contextLength: 2048) { client, _ in
            let (_, first) = try await Self.collect(await client.generate(
                GenerateParams(requestID: "s1", messages: chat("alpha"), sampling: sampling, thinking: false)))
            #expect(first?.promptTokens ?? 0 > 1000)
            #expect(first?.stopReason != .contextFull)
            let (pieces, second) = try await Self.collect(await client.generate(
                GenerateParams(requestID: "s2", messages: chat("omega"), sampling: sampling, thinking: false)))
            #expect(!pieces.isEmpty)
            #expect(second?.stopReason == .endOfText || second?.stopReason == .maxTokens)
        }
    }

    @Test func liveContextFull() async throws {
        try await Self.withEngine(contextLength: 512) { client, _ in
            let long = (0..<600).map { "word\($0)" }.joined(separator: " ")
            let (pieces, result) = try await Self.collect(await client.generate(Self.request("r2", long)))
            #expect(result?.stopReason == .contextFull)
            #expect(pieces.isEmpty)
            #expect(result?.generatedTokens == 0)
        }
    }

    @Test func liveCancel() async throws {
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 500
            let stream = await client.generate(Self.request("r3", "Count from 1 to 300, one number per line.", sampling: sampling))
            let (pieces, result) = try await Self.collect(stream) { count in
                if count == 5 { await client.cancel(requestID: "r3") }
            }
            #expect(result?.stopReason == .cancelled)
            #expect(pieces.count < 100)
        }
    }

    @Test func liveNoReplacementCharacters() async throws {
        try await Self.withEngine { client, _ in
            var sampling = Self.sampling
            sampling.maxTokens = 300
            let (pieces, _) = try await Self.collect(await client.generate(Self.request("r4", "Write 3 emoji and the word naïve", sampling: sampling)))
            let text = pieces.joined()
            #expect(!text.isEmpty)
            #expect(!text.contains("\u{FFFD}"))
        }
    }

    @Test func liveQuantizedKVLoads() async throws {
        try await Self.withEngine(kvCache: .q8_0) { client, _ in
            let (pieces, result) = try await Self.collect(await client.generate(Self.request("r5", "Say hello.")))
            #expect(!pieces.isEmpty)
            #expect(result?.generatedTokens ?? 0 > 0)
        }
    }

    /// With ignoreEOS a short answer keeps going until exactly maxTokens.
    @Test func liveIgnoreEOSYieldsExactlyMaxTokens() async throws {
        let sampling = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: 1, maxTokens: 200, ignoreEOS: true)
        try await Self.withEngine { client, _ in
            let (_, result) = try await Self.collect(await client.generate(Self.request("eos1", "Reply with just the word OK.", sampling: sampling)))
            #expect(result?.generatedTokens == 200)
            #expect(result?.stopReason == .maxTokens)
        }
    }

    /// The rendered prompt gets exactly one BOS when the vocab has one, and none when it has none (Nemotron).
    @Test func liveTokenizesWithAtMostOneBOS() throws {
        let model = try LlamaModel(path: Self.modelPath, gpuLayers: -1)
        let generation = try LlamaGeneration(model: model, contextLength: 512, kvCache: .f16)
        let prompt = PromptBuilder(template: model.chatTemplate)
            .render([WireMessage(role: "user", content: "Hello")], thinking: false).prompt
        let tokens = try generation.tokenize(prompt)
        let bos = llama_vocab_bos(model.vocab)
        let count = tokens.filter { $0 == bos }.count
        print("live BOS check: bosText=\(model.bosText ?? "nil") bosCount=\(count) first=\(tokens.first ?? -1) total=\(tokens.count) promptStartsWithBOS=\(model.bosText.map { prompt.hasPrefix($0) } ?? false)")
        #expect(count == (model.bosText == nil ? 0 : 1))
        if let bosText = model.bosText {
            #expect(tokens.first == bos)
            // A prompt that already starts with the BOS text (Llama-3/Gemma-style templates) must not get a second one.
            let pre = try generation.tokenize(bosText + prompt)
            #expect(pre.filter { $0 == bos }.count == 1)
        }
    }

    /// A prompt that nearly fills the context ends as contextFull or a normal reply, never as a raw error.
    @Test func liveNearFullPromptIsNotAnError() async throws {
        try await Self.withEngine(contextLength: 512) { client, _ in
            for words in [300, 380, 420, 440, 460, 480, 500] {
                let text = (0..<words).map { "w\($0)" }.joined(separator: " ")
                let (_, result) = try await Self.collect(await client.generate(Self.request("n\(words)", text)))
                #expect(result != nil)
            }
        }
    }
}

/// The tool-call grammar must compile in llama. Gated by `BISMUTH_LIVE=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct ToolGrammarLiveTests {
    @Test func grammarParsesInLlama() throws {
        let model = try LlamaModel(path: LiveEngineTests.modelPath, gpuLayers: 0)
        let tools = [
            ToolSpec(name: "read_file", description: "Read.", parameters: .object([:]), isReadOnly: true, group: .files),
            ToolSpec(name: "web_search", description: "Search.", parameters: .object([:]), isReadOnly: true, group: .web),
        ]
        let gbnf = ToolGrammar.gbnf(for: tools)
        let plain = llama_sampler_init_grammar(model.vocab, gbnf, "root")
        #expect(plain != nil)
        if let plain { llama_sampler_free(plain) }
        let lazy = ToolGrammar.triggerPattern.withCString { pattern -> UnsafeMutablePointer<llama_sampler>? in
            var patterns: [UnsafePointer<CChar>?] = [pattern]
            return llama_sampler_init_grammar_lazy_patterns(model.vocab, gbnf, "root", &patterns, 1, nil, 0)
        }
        #expect(lazy != nil)
        if let lazy { llama_sampler_free(lazy) }
    }
}
