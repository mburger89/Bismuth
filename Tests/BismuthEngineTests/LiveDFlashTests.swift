import BismuthCore
import Foundation
import Testing
import llama
@testable import BismuthEngine

/// DFlash 2 with real files, against the model alone with the same seed. Gated by `BISMUTH_LIVE=1`,
/// `BISMUTH_TEST_MTP_MODEL` (a model with an MTP layer) and `BISMUTH_TEST_DFLASH` (its DFlash 2 drafter); run alone.
/// Pictures and video need its projector, `BISMUTH_TEST_MTP_PROJECTOR` or one beside the model. `LiveDFlashEngineTests`
/// starts a helper process with a model of its own, so run the two suites apart.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveDFlashTests {
    typealias Base = LiveMTPTests
    static var drafter: String { Base.variable("BISMUTH_TEST_DFLASH") }
    static var ready: Bool { !Base.model.isEmpty && !drafter.isEmpty }

    /// With the MTP layer too, which the comparison with MTP needs. Loaded per test: a model still held when the process ends
    /// trips an assertion in ggml's Metal teardown.
    private static func load() throws -> (model: LlamaModel, draft: LlamaModel) {
        try (LlamaModel(path: Base.model, gpuLayers: -1, loadMTP: true), LlamaModel(path: drafter, gpuLayers: -1))
    }

    private static func turn(_ prompt: String, _ maxTokens: Int, _ temperature: Double) -> Base.Turn {
        Base.Turn(prompt: { _ in prompt }, sampling: Base.seeded(maxTokens, temperature: temperature))
    }

    private static func accepted(_ replies: [Base.Reply]) -> Int { replies.compactMap(\.result.acceptedTokens).reduce(0, +) }

    @Test(.enabled(if: ready)) func sameTextPlain() throws {
        let (model, draft) = try Self.load()
        for temperature in [0, 0.7] {
            let turns = [Self.turn(Base.chat("Explain how a lighthouse works, then count to twenty."), 120, temperature)]
            #expect(Self.accepted(try Base.expectSame("plain", model, turns, variant: .dflash, draft: draft)) > 0)
        }
    }

    @Test(.enabled(if: ready)) func sameTextWithToolGrammar() throws {
        let (model, draft) = try Self.load()
        let system = "You can call tools. To call one, write exactly <tool_call>{\"name\": \"get_weather\", "
            + "\"arguments\": {\"city\": \"...\"}}</tool_call>."
        for temperature in [0, 0.7] {
            var turn = Self.turn(Base.chat("What is the weather in Paris, Tokyo and Cairo? Call the tool once for each.", system: system),
                                 120, temperature)
            turn.grammar = ToolGrammar.gbnf(for: [], extraNames: ["get_weather"])
            let on = try Base.expectSame("grammar", model, [turn], variant: .dflash, draft: draft)
            #expect(on[0].text.contains("<tool_call>"))
            #expect(Self.accepted(on) > 0)
        }
    }

    @Test(.enabled(if: ready)) func stopMidReplyThenNextTurnMatches() throws {
        let (model, draft) = try Self.load()
        let first = Base.chat("Here are some numbers: \(Base.counting)\nNow describe a lighthouse.")
        for temperature in [0, 0.7] {
            var stopped = Self.turn(first, 120, temperature)
            stopped.cancelAfter = 20
            let partial = try Base.run(model, .plain, [stopped])[0].text
            let next = Self.turn(first + partial + "<|im_end|>\n" + Base.chat("Say that again in one sentence."), 60, temperature)
            let on = try Base.expectSame("stop", model, [stopped, next], variant: .dflash, draft: draft)
            #expect(on[0].result.stopReason == .cancelled)
            #expect((on[1].result.cachedPromptTokens ?? 0) > 0)
            #expect((on[1].result.acceptedTokens ?? 0) > 0)  // guessing resumed after the restore
        }
    }

    @Test(.enabled(if: ready)) func replyLimitIsExact() throws {
        let (model, draft) = try Self.load()
        for limit in [1, 2, 9] {
            for temperature in [0, 0.7] {
                let turns = [Self.turn(Base.chat("Count from one to thirty."), limit, temperature)]
                let on = try Base.expectSame("limit \(limit)", model, turns, variant: .dflash, draft: draft)
                #expect(on[0].result.stopReason == .maxTokens)
                #expect(on[0].result.generatedTokens == limit)
                #expect(on[0].tokens.count == limit)
            }
        }
    }

    /// Prose and code of about 5,000 tokens. Every part has its own numbers, so that no stretch is a copy of another.
    private static var longMaterial: String {
        (1...63).map { i in
            """
            ## Warehouse \(i)

            Warehouse \(i) receives deliveries on \(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"][i % 5]) and keeps
            \(i * 37 + 11) pallets at most. When fewer than \(i + 4) are free, new deliveries wait in the yard.

            func freePallets\(i)(used: Int) -> Int {
                let capacity = \(i * 37 + 11)
                return max(0, capacity - used)
            }


            """
        }.joined()
    }

    /// A chat well past the 2,048 positions the drafter's attention looks back over. The second turn parts from the cache at
    /// the thinking and goes back to the checkpoint.
    @Test(.enabled(if: ready)) func longChatPastTheDraftersWindowMatches() throws {
        let (model, draft) = try Self.load()
        let user = Self.longMaterial + "Explain what these warehouses share, then rewrite the first function so it also "
            + "rejects a negative number of used pallets."
        let tokens = try LlamaGeneration(model: model, contextLength: 64, kvCache: .f16).tokenize(Base.chat(user)).count
        try #require((4_500...5_500).contains(tokens), "the prompt has \(tokens) tokens")
        let history = "<|im_start|>user\n\(user)<|im_end|>\n"
        for temperature in [0, 0.7] {
            let turns = [Self.turn(history + "<|im_start|>assistant\n<think>\n", 200, temperature),
                         Self.turn(history + Base.chat("Which warehouse keeps the most pallets?"), 200, temperature)]
            let on = try Base.expectSame("long chat", model, turns, variant: .dflash, draft: draft, contextLength: 8192)
            for reply in on {
                #expect((reply.result.draftedTokens ?? 0) > 0)
                #expect((reply.result.acceptedTokens ?? 0) > 0)
            }
            #expect(on[1].dropped > 0)
            #expect((on[1].result.cachedPromptTokens ?? 0) > 4_000)
        }
    }

    /// The second turn goes back to the checkpoint.
    @Test(.enabled(if: ready)) func secondTurnFromCheckpointMatches() throws {
        let (model, draft) = try Self.load()
        let history = "<|im_start|>user\n\(Base.preamble)What is the largest one?<|im_end|>\n"
        let runs = try Base.expectReuse("second turn", model, variant: .dflash, draft: draft) { temperature in
            [Self.turn(history + "<|im_start|>assistant\n<think>\n", 60, temperature),
             Self.turn(history + Base.chat("Now count from one to twenty."), 60, temperature)]
        }
        for run in runs { #expect(run[1].dropped > 0) }
    }

    @Test(.enabled(if: ready)) func readAheadThenReplyMatches() throws {
        let (model, draft) = try Self.load()
        let history = "<|im_start|>system\n\(Base.preamble)<|im_end|>\n"
        try Base.expectReuse("read ahead", model, variant: .dflash, draft: draft) { temperature in
            var ahead = Self.turn(history + Base.chat("?"), 80, temperature)
            ahead.prefillOnly = true
            return [ahead, Self.turn(history + Base.chat("Count from one to thirty."), 80, temperature)]
        }
    }

    @Test(.enabled(if: ready)) func failedRollbackReadsAgain() throws {
        let (model, draft) = try Self.load()
        let prompt = Base.chat("Here are some numbers: \(Base.counting)\nNow write a poem about the sea.")
        let on = try Base.expectSame("failed rollback", model, [Self.turn(prompt, 60, 0.7)], variant: .dflash,
                                     failRollbacks: true, draft: draft)
        #expect(on[0].rereads > 0)
        #expect(Self.accepted(on) > 0)
    }

    /// The same greedy text with neither drafter, with MTP and with DFlash 2.
    @Test(.enabled(if: ready)) func greedyTextIsTheSameWithEitherDrafter() throws {
        let (model, draft) = try Self.load()
        let prompts = ["Write a Swift function that reverses a linked list.",
                       "Make up a JSON array of 4 books with title, author and year. Reply with the JSON only.",
                       "Erkläre in wenigen Sätzen, wie ein Kühlschrank Wärme nach außen befördert."]
        for (i, prompt) in prompts.enumerated() {
            let turns = [Self.turn(Base.chat(prompt), 100, 0)]
            let plain = try Base.run(model, .plain, turns)[0]
            let mtp = try Base.run(model, .mtp, turns)[0]
            let dflash = try Base.run(model, .dflash, turns, draft: draft)[0]
            print("LIVE_DFLASH greedy \(i) mtp same=\(mtp.tokens == plain.tokens) dflash same=\(dflash.tokens == plain.tokens) "
                  + "tokens=\(plain.tokens.count) mtp \(mtp.result.acceptedTokens ?? 0)/\(mtp.result.draftedTokens ?? 0) "
                  + "dflash \(dflash.result.acceptedTokens ?? 0)/\(dflash.result.draftedTokens ?? 0)")
            #expect(mtp.tokens == plain.tokens)
            #expect(dflash.tokens == plain.tokens)
        }
    }

    // MARK: Pictures and video

    private static func withPicture(_ body: ((model: LlamaModel, draft: LlamaModel), VisionSupport, String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-dflash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = try LiveVisionTests.writeFixture(in: directory)
        let projector = try #require(Base.projector)
        let loaded = try load()
        let vision = try #require(VisionSupport(projectorPath: projector.path, model: loaded.model))
        try body(loaded, vision, picture.path)
    }

    /// The reply to the prompt with the picture or video has to have guesses, and so has a second turn that reuses it.
    private static func expectMedia(_ label: String, _ loaded: (model: LlamaModel, draft: LlamaModel), _ vision: VisionSupport, _ head: String, pictures: [String],
                                    video: Bool) throws {
        let (model, draft) = loaded
        let prompt = Base.chat(Base.preamble + head + "\nWhat does it say? Then count to twenty.")
        for temperature in [0, 0.7] {
            var first = turn(prompt, 60, temperature)
            (first.pictures, first.video) = (pictures, video)
            let reply = try Base.run(model, .plain, [first], vision: vision)[0].text
            var second = turn(prompt + reply + "<|im_end|>\n" + Base.chat("Say that again in one sentence."), 60, temperature)
            (second.pictures, second.video) = (pictures, video)
            let on = try Base.expectSame(label, model, [first, second], variant: .dflash, vision: vision, draft: draft)
            #expect((on[0].result.acceptedTokens ?? 0) > 0)
            #expect((on[1].result.cachedPromptTokens ?? 0) > 0)
            #expect((on[1].result.acceptedTokens ?? 0) > 0)
        }
    }

    @Test(.enabled(if: ready && Base.projector != nil)) func pictureRepliesMatch() throws {
        try Self.withPicture { loaded, vision, picture in
            try Self.expectMedia("picture", loaded, vision, vision.marker, pictures: [picture], video: false)
        }
    }

    @Test(.enabled(if: ready && Base.projector != nil)) func videoRepliesMatch() throws {
        try Self.withPicture { loaded, vision, picture in
            try Self.expectMedia("video", loaded, vision, "<1.0 seconds>\(vision.marker)\(vision.marker)", pictures: [picture, picture],
                                 video: true)
        }
    }
}

/// The helper process: what a load reports, and falling back.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveDFlashEngineTests {
    @Test(.enabled(if: LiveDFlashTests.ready)) func loadReportsTheDrafterAndFallsBackToMTP() async throws {
        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            func load(_ dflash: String) async throws -> (LoadResult, GenerateResult?) {
                let loaded = try await client.load(LoadParams(path: LiveMTPTests.model, contextLength: 8192, kvCache: .f16,
                                                              gpuLayers: -1, mtp: MTPParams(), dflash: DFlashParams(path: dflash)))
                var sampling = LiveEngineTests.sampling
                sampling.maxTokens = 32
                let (_, result) = try await LiveEngineTests.collect(
                    await client.generate(LiveEngineTests.request("dflash-\(dflash.count)", "Count from one to thirty.", sampling: sampling)))
                let resident = try await client.status().residentBytes
                print("LIVE_DFLASH load dflash=\(String(describing: loaded.dflashActive)) mtp=\(String(describing: loaded.mtpActive)) "
                      + "failure=\(loaded.dflashFailure ?? "-") drafted=\(result?.draftedTokens ?? -1) "
                      + "accepted=\(result?.acceptedTokens ?? -1) resident=\(resident / 1_048_576)MiB")
                return (loaded, result)
            }
            let (on, reply) = try await load(LiveDFlashTests.drafter)
            #expect(on.dflashActive == true && on.mtpActive == false && on.dflashFailure == nil)
            #expect((reply?.acceptedTokens ?? 0) > 0)
            let (missing, fallback) = try await load(LiveDFlashTests.drafter + ".missing")
            #expect(missing.dflashActive == false && missing.mtpActive == true && missing.dflashFailure != nil)
            #expect((fallback?.draftedTokens ?? 0) > 0)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }
}
