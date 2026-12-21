import BismuthCore
import MLXLLM
import Foundation
import Testing
@testable import BismuthEngineMLX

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
            #expect(loaded.canSeeImages)
            #expect(loaded.imageTokenPixels == 32)
            #expect(loaded.imageMinTokens == MLXPictures.qwenMinimumTokens)
            #expect(loaded.imageMaxTokens == MLXPictures.qwenMaximumTokens)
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

    // MARK: - Pictures

    static let greedy = Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, seed: 1, maxTokens: 48)

    static func pictureFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func ask(_ client: EngineClient, _ id: String, _ messages: [WireMessage], maxTokens: Int = 48) async throws
        -> (text: String, result: GenerateResult) {
        var sampling = greedy
        sampling.maxTokens = maxTokens
        let params = GenerateParams(requestID: id, messages: messages, sampling: sampling, thinking: false, tools: nil)
        let (pieces, result) = try await collect(client.generate(params))
        return (pieces.joined(), try #require(result))
    }

    @Test func liveOnePicture() async throws {
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let path = try TestPictures.write(TestPictures.cards[0], to: folder)
        try await Self.withEngine { client, loaded in
            #expect(loaded.canSeeImages)
            let question = "What word is written in this picture, and what colour is the background? Answer in one short line."
            let (text, r) = try await Self.ask(client, "p1", [WireMessage(role: "user", content: question, imagePaths: [path])])
            print("LIVE_MLX one picture: \(text.replacingOccurrences(of: "\n", with: " ")) | prompt=\(r.promptTokens) imageTokens=\(r.imageTokens ?? []) ttft=\(Int(r.timeToFirstTokenMs))ms tps=\(Int(r.tokensPerSecond))")
            #expect(text.lowercased().contains("fox"))
            #expect(text.lowercased().contains("red"))
            #expect((r.imageTokens?.first ?? 0) >= 1_024)
            #expect(r.promptTokens > (r.imageTokens?.first ?? 0))
        }
    }

    @Test func liveTwoPicturesInOrder() async throws {
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let fox = try TestPictures.write(TestPictures.cards[0], to: folder)
        let boat = try TestPictures.write(TestPictures.cards[2], to: folder)
        try await Self.withEngine { client, _ in
            let question = "Two pictures follow in order. Give the word on the first picture and the word on the second picture as 'first: X, second: Y'."
            let (text, r) = try await Self.ask(client, "p2", [WireMessage(role: "user", content: question, imagePaths: [fox, boat])])
            print("LIVE_MLX two pictures: \(text.replacingOccurrences(of: "\n", with: " ")) | imageTokens=\(r.imageTokens ?? []) ttft=\(Int(r.timeToFirstTokenMs))ms")
            #expect(r.imageTokens?.count == 2)
            let lower = text.lowercased()
            let foxAt = try #require(lower.range(of: "fox")?.lowerBound)
            let boatAt = try #require(lower.range(of: "boat")?.lowerBound)
            #expect(foxAt < boatAt)
            let (swapped, _) = try await Self.ask(client, "p2b", [WireMessage(role: "user", content: question, imagePaths: [boat, fox])])
            print("LIVE_MLX two pictures swapped: \(swapped.replacingOccurrences(of: "\n", with: " "))")
            let lowerSwapped = swapped.lowercased()
            let a = try #require(lowerSwapped.range(of: "boat")?.lowerBound)
            let b = try #require(lowerSwapped.range(of: "fox")?.lowerBound)
            #expect(a < b)
        }
    }

    @Test func liveEarlierPictureThenATextQuestion() async throws {
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let path = try TestPictures.write(TestPictures.cards[3], to: folder)
        try await Self.withEngine { client, _ in
            let messages = [
                WireMessage(role: "user", content: "Look at this picture.", imagePaths: [path]),
                WireMessage(role: "assistant", content: "I see a picture with a word on it."),
                WireMessage(role: "user", content: "Which word was written on it? One word."),
            ]
            let (text, r) = try await Self.ask(client, "p3", messages)
            print("LIVE_MLX earlier picture: \(text.replacingOccurrences(of: "\n", with: " ")) | imageTokens=\(r.imageTokens ?? []) ttft=\(Int(r.timeToFirstTokenMs))ms")
            #expect(text.lowercased().contains("star"))
        }
    }

    @Test func liveMissingPictureThenAWorkingTextMessage() async throws {
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let gone = folder.appendingPathComponent("gone.png").path
        try await Self.withEngine { client, _ in
            do {
                _ = try await Self.ask(client, "m1", [WireMessage(role: "user", content: "What is this?", imagePaths: [gone])])
                Issue.record("expected an error")
            } catch {
                guard case EngineError.rpc(let rpc) = error else { Issue.record("not an engine error: \(error)"); return }
                #expect(rpc.message == "Couldn't read image gone.png.")
            }
            let (text, r) = try await Self.ask(client, "m2", [WireMessage(role: "user", content: "Say hello in one word.")], maxTokens: 12)
            #expect(r.generatedTokens > 0)
            print("LIVE_MLX after missing picture: \(text.replacingOccurrences(of: "\n", with: " "))")
        }
    }

    @Test func liveCancelDuringAPicturePromptReturnsQuickly() async throws {
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let path = try TestPictures.write(TestPictures.cards[1], to: folder, width: 1344, height: 756)
        var filler = ""
        for i in 0..<120 { filler += "(\(i)) The quick brown fox jumps over the lazy dog while the river keeps flowing past the old stone bridge. " }
        try await Self.withEngine { client, _ in
            let messages = [WireMessage(role: "user", content: filler + "\nWhat word is on the picture?", imagePaths: [path])]
            // Warm up so the vision tower is loaded; the cancel then lands in the prefill.
            _ = try await Self.ask(client, "w0", [WireMessage(role: "user", content: "Hi.", imagePaths: [path])], maxTokens: 2)
            var sampling = Self.greedy
            sampling.maxTokens = 64
            let params = GenerateParams(requestID: "k1", messages: messages, sampling: sampling, thinking: false, tools: nil)
            let task = Task { try await Self.collect(client.generate(params)) }
            try await Task.sleep(for: .milliseconds(400))
            let cancelAt = ContinuousClock.now
            await client.cancel(requestID: "k1")
            let (_, result) = try await task.value
            let ms = cancelAt.duration(to: .now).seconds * 1000
            print("LIVE_MLX cancel -> return \(Int(ms)) ms, stop \(String(describing: result?.stopReason)), prompt \(result?.promptTokens ?? 0)")
            #expect(result?.stopReason == .cancelled)
            #expect(ms < 2_000)
        }
    }

    /// A text-only request on the VLM-loaded model gives the same greedy reply as the same model loaded by the LLM factory.
    @Test func liveTextOnlyMatchesTheLLMFactory() async throws {
        try #require(!Self.modelPath.isEmpty, "set BISMUTH_LIVE_MLX_MODEL")
        let viaVLM = try await MLXModelLoader.load(path: Self.modelPath, requestedContext: 8192)
        #expect(viaVLM.canSeeImages)
        let url = URL(fileURLWithPath: Self.modelPath)
        let llm = try await LLMModelFactory.shared.loadContainer(from: url, using: FolderTokenizerLoader())
        let viaLLM = MLXLoadedModel(container: llm, folder: viaVLM.folder, renderer: viaVLM.renderer, path: viaVLM.path,
                                    contextLength: viaVLM.contextLength, toolFormat: viaVLM.toolFormat)
        #expect(!viaLLM.canSeeImages)
        let messages = [WireMessage(role: "user", content: "Name three rivers in Europe, one per line.")]
        func reply(_ model: MLXLoadedModel) async throws -> (String, Int, Double) {
            let prompt = model.renderer.render(model.mediaPlan(messages).messages, tools: nil, thinking: false, card: nil).prompt
            let box = TextBox()
            var sampling = Self.greedy
            sampling.maxTokens = 48
            let result = try await MLXGeneration.generate(model, prompt: prompt, sampling: sampling, inkling: false,
                                                          isCancelled: { false }, emit: { box.add($0) })
            return (box.text, result.promptTokens, result.tokensPerSecond)
        }
        let a = try await reply(viaVLM)
        let b = try await reply(viaLLM)
        print("LIVE_MLX text-only vlm tps=\(Int(a.2)) llm tps=\(Int(b.2)) promptTokens \(a.1) vs \(b.1)")
        #expect(a.0 == b.0)
        #expect(a.1 == b.1)
        #expect(!a.0.isEmpty)
    }

    final class TextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func add(_ piece: String) { lock.lock(); value += piece; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Step 5: the words and colours the model reads in six pictures, with the library's own minimum and with 1,024 tokens.
    @Test func liveQwenMinimumScore() async throws {
        try #require(!Self.modelPath.isEmpty, "set BISMUTH_LIVE_MLX_MODEL")
        let folder = try Self.pictureFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try TestPictures.cards.map { try TestPictures.write($0, to: folder) }
        var model = try await MLXModelLoader.load(path: Self.modelPath, requestedContext: 8192)
        let side = try #require(model.imageTokenPixels)
        let question = "What word is written in this picture, and what colour is the background? Answer in one short line."
        var report = ""
        for (label, limits) in [("library minimum", MLXPictures.limits(minimumTokens: nil, tokenSide: side)),
                                ("1024 tokens", MLXPictures.limits(minimumTokens: 1_024, tokenSide: side))] {
            model.imageLimits = limits
            var words = 0, colours = 0
            var tokens: [Int] = []
            for (card, path) in zip(TestPictures.cards, paths) {
                let messages = [WireMessage(role: "user", content: question, imagePaths: [path])]
                let prompt = model.renderer.render(model.mediaPlan(messages).messages, tools: nil, thinking: false, card: nil).prompt
                let box = TextBox()
                var sampling = Self.greedy
                sampling.maxTokens = 40
                let result = try await MLXGeneration.generate(model, prompt: prompt, inputs: [.picture(path)], sampling: sampling, inkling: false,
                                                              isCancelled: { false }, emit: { box.add($0) })
                let lower = box.text.lowercased()
                if lower.contains(card.word.lowercased()) { words += 1 }
                if lower.contains(card.colour) { colours += 1 }
                tokens.append(result.imageTokens?.first ?? 0)
                print("LIVE_MLX score[\(label)] \(card.word)/\(card.colour): \(box.text.replacingOccurrences(of: "\n", with: " "))")
            }
            report += "\(label): words \(words)/6, colours \(colours)/6, image tokens \(tokens)\n"
        }
        print("LIVE_MLX SCORES\n\(report)")
    }
}
