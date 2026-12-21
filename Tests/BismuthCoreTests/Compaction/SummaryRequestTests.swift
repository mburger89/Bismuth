@testable import BismuthCore
import Foundation
import Testing

@Suite struct SummaryRequestTests {
    private func tool(_ id: String, chars: Int, name: String = "read_file", path: String = "/a", status: ToolStatus = .done) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: ["path": .string(path)]),
                                              status: status, result: String(repeating: "x", count: chars)))
    }

    @Test func chunksClipToolResultsTo1200Chars() throws {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "read it"), .assistantText(id: "a2", text: "Reading.", modelName: "m"),
                                   tool("k3", chars: 5_000, path: "/notes.md")]
        let chunks = SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1", "a2", "k3"], contextLength: 8_192)
        let text = try #require(chunks.first)
        #expect(chunks.count == 1)
        #expect(text.contains("User: read it"))
        #expect(text.contains("Assistant: Reading."))
        #expect(text.contains("Step 1 — read_file(/notes.md) → ok:\n" + String(repeating: "x", count: 1_200)))
        #expect(!text.contains(String(repeating: "x", count: 1_201)))
    }

    // MARK: - Thinking and cut results

    @Test func coveredThinkingAppearsInOrderWithItsStep() throws {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "read it"), .thinking(id: "t2", text: "  I found the fourth code word: NEBULA-23.\n"),
                                   tool("k3", chars: 50, path: "/b.txt")]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1", "t2", "k3"], contextLength: 8_192).first)
        let notes = try #require(text.range(of: "Model's notes: I found the fourth code word: NEBULA-23."))
        let step = try #require(text.range(of: "Step 1 — read_file(/b.txt)"))
        #expect(text.range(of: "User: read it")!.lowerBound < notes.lowerBound)
        #expect(notes.upperBound <= step.lowerBound)
        #expect(!text.contains("NEBULA-23.\n\n\n"))
    }

    @Test func uncoveredThinkingIsLeftOut() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .thinking(id: "t2", text: "secret plan")]
        #expect(!SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1"], contextLength: 8_192).joined().contains("secret plan"))
    }

    @Test func longThinkingKeepsBothEnds() throws {
        let long = String(repeating: "a", count: 400) + String(repeating: "m", count: 500) + String(repeating: "z", count: 400)
        let blocks: [ChatBlock] = [.thinking(id: "t1", text: long)]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["t1"], contextLength: 8_192).first)
        #expect(text == "Model's notes: " + String(repeating: "a", count: 400) + "\n[…]\n" + String(repeating: "z", count: 400))
    }

    @Test func thinkingAtTheLimitIsKeptWhole() throws {
        let exact = String(repeating: "q", count: SummaryRequest.thinkingNoteLimit)
        let text = try #require(SummaryRequest.transcriptChunks(blocks: [.thinking(id: "t1", text: " " + exact + "\n")], coveredIDs: ["t1"],
                                                                 contextLength: 8_192).first)
        #expect(text == "Model's notes: " + exact)
        #expect(SummaryRequest.thinkingNoteLimit == 800)
    }

    @Test func blankThinkingAddsNothing() {
        let blocks: [ChatBlock] = [.thinking(id: "t1", text: ""), .thinking(id: "t2", text: " \n\t "), .user(id: "u3", text: "hi")]
        let chunks = SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["t1", "t2", "u3"], contextLength: 8_192)
        #expect(chunks == ["User: hi"])
    }

    @Test func noticesAndCompactionsStayOut() {
        let record = CompactionRecord(summary: "S", summarySkipped: false, covered: [], clipped: [], coveredSteps: 0, trigger: .auto,
                                      modelName: "m", at: Date(timeIntervalSince1970: 0))
        let blocks: [ChatBlock] = [.notice(id: "n1", kind: .info, text: "a notice"), .compaction(id: "c2", record: record)]
        #expect(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["n1", "c2"], contextLength: 8_192).isEmpty)
    }

    @Test func cutResultSaysHowMuchIsMissing() throws {
        let blocks: [ChatBlock] = [tool("k1", chars: 10_500, path: "/big.txt")]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["k1"], contextLength: 8_192).first)
        #expect(text.hasSuffix(String(repeating: "x", count: 1_200) + "\n[Cut here: 9300 more characters are not shown.]"))
    }

    @Test func resultAtOrUnderTheLimitHasNoCutLine() throws {
        for chars in [1_199, 1_200] {
            let text = try #require(SummaryRequest.transcriptChunks(blocks: [tool("k1", chars: chars)], coveredIDs: ["k1"], contextLength: 8_192).first)
            #expect(!text.contains("Cut here"))
            #expect(text.hasSuffix(String(repeating: "x", count: chars)))
        }
        let one = try #require(SummaryRequest.transcriptChunks(blocks: [tool("k1", chars: 1_201)], coveredIDs: ["k1"], contextLength: 8_192).first)
        #expect(one.hasSuffix("\n[Cut here: 1 more characters are not shown.]"))
    }

    @Test func onlyCoveredBlocksAreRendered() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "covered"), .user(id: "u2", text: "kept")]
        let text = SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1"], contextLength: 8_192).joined()
        #expect(text.contains("covered"))
        #expect(!text.contains("kept"))
    }

    @Test func imagesGoByNameAndText() throws {
        let image = ImageAttachment(name: "shot.png", file: "f", pixelWidth: 10, pixelHeight: 10, byteCount: 1,
                                    recognizedText: String(repeating: "t", count: 2_000))
        let plain = ImageAttachment(name: "blank.png", file: "g", pixelWidth: 10, pixelHeight: 10, byteCount: 1)
        let blocks: [ChatBlock] = [.user(id: "u1", text: "look", images: [image, plain])]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1"], contextLength: 8_192).first)
        #expect(text.contains("[Image \"shot.png\": " + String(repeating: "t", count: 1_200) + "]"))
        #expect(!text.contains(String(repeating: "t", count: 1_201)))
        #expect(text.contains("[Image \"blank.png\"]"))
    }

    @Test func videosGoByNameAndText() throws {
        let clip = ClipPolicyTests.clip(moments: 2)
        let read = ImageAttachment(name: "trip.mov", file: "f", pixelWidth: 10, pixelHeight: 10, byteCount: 1,
                                   recognizedText: String(repeating: "t", count: 2_000), clip: clip)
        let plain = ImageAttachment(name: "quiet.mov", file: "g", pixelWidth: 10, pixelHeight: 10, byteCount: 1, clip: clip)
        let blocks: [ChatBlock] = [.user(id: "u1", text: "look", images: [read, plain])]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1"], contextLength: 8_192).first)
        #expect(text.contains("[Video \"trip.mov\": " + String(repeating: "t", count: 1_200) + "]"))
        #expect(text.contains("[Video \"quiet.mov\"]"))
        #expect(!text.contains("[Image"))
    }

    @Test func chunkBudgetAt8K() {
        #expect(SummaryRequest.chunkBudgetTokens(contextLength: 8_192) == 4_137)
    }

    @Test func failedSummaryKeepsTheLastGoodText() {
        #expect(SummaryRequest.failedSummary(keeping: nil) == SummaryRequest.standIn)
        #expect(SummaryRequest.failedSummary(keeping: SummaryRequest.standIn) == SummaryRequest.standIn)
        let kept = SummaryRequest.failedSummary(keeping: "Word one is alpha.")
        #expect(kept == "Word one is alpha.\n\n" + SummaryRequest.standIn)
        #expect(SummaryRequest.failedSummary(keeping: kept) == kept)
        #expect(SummaryRequest.withoutStandIn(kept) == "Word one is alpha.")
        #expect(SummaryRequest.withoutStandIn(SummaryRequest.standIn) == nil)
        #expect(SummaryRequest.withoutStandIn("Plain.") == "Plain.")
    }

    private func many(_ count: Int) -> (blocks: [ChatBlock], ids: [String]) {
        // Each message is about 4,000 chars, so five or so fit one 4,137-token (16,548-char) chunk.
        let blocks = (0..<count).map { ChatBlock.user(id: "u\($0)", text: "m\($0) " + String(repeating: "w", count: 4_000)) }
        return (blocks, blocks.map(\.id))
    }

    @Test func longInputSplitsOldestFirst() {
        let (blocks, ids) = many(12)
        let chunks = SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ids, contextLength: 8_192)
        #expect(chunks.count == 3)
        let limit = SummaryRequest.chunkBudgetTokens(contextLength: 8_192) * 4
        #expect(chunks.allSatisfy { $0.count <= limit })
        #expect(chunks[0].contains("m0 "))
        #expect(chunks[2].contains("m11 "))
        #expect(!chunks[2].contains("m0 "))
    }

    @Test func moreThanFourChunksKeepsNewest() {
        let (blocks, ids) = many(40)
        let result = SummaryRequest.transcript(blocks: blocks, coveredIDs: ids, contextLength: 8_192)
        #expect(result.chunks.count == 4)
        #expect(result.droppedOldest)
        #expect(result.chunks.joined().contains("m39 "))
        #expect(!result.chunks.joined().contains("m0 "))
        #expect(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ids, contextLength: 8_192) == result.chunks)
        #expect(!SummaryRequest.transcript(blocks: Array(blocks.prefix(5)), coveredIDs: ids, contextLength: 8_192).droppedOldest)
    }

    @Test func oneHugeMessageIsSplitNotLost() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: String(repeating: "w", count: 40_000))]
        let chunks = SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1"], contextLength: 8_192)
        #expect(chunks.count == 3)
        #expect(chunks.allSatisfy { $0.count <= SummaryRequest.chunkBudgetTokens(contextLength: 8_192) * 4 })
    }

    @Test func messagesCarryPreviousSummaryCardAndHint() throws {
        let messages = SummaryRequest.messages(chunk: "User: hi", previousSummary: "Earlier we fixed the build.",
                                               card: "Goal: ship it", hint: "the failing test", capTokens: 800)
        #expect(messages.count == 2)
        #expect(messages[0].role == "system")
        #expect(messages[1].role == "user")
        #expect(messages[0].content.contains("600 words"))
        #expect(messages[0].content.contains("Focus on: the failing test"))
        #expect(!messages[0].content.contains("left out"))
        #expect(messages[1].content.contains("Earlier we fixed the build."))
        #expect(messages[1].content.contains("Goal: ship it"))
        #expect(messages[1].content.contains("User: hi"))

        let bare = SummaryRequest.messages(chunk: "User: hi", previousSummary: nil, card: nil, hint: nil, capTokens: 409)
        #expect(!bare[0].content.contains("Focus on"))
        #expect(!bare[1].content.contains("Earlier we fixed"))
        #expect(bare[0].content.contains("306 words"))
    }

    @Test func messagesSayWhenTheOldestPartWasLeftOut() {
        let messages = SummaryRequest.messages(chunk: "c", previousSummary: nil, card: nil, hint: nil, capTokens: 800, droppedOldest: true)
        #expect(messages[0].content.contains("oldest part of the work was left out"))
        #expect(messages[0].content.contains("recall"))
        #expect(messages[0].content.contains("task card"))
    }

    @Test func samplingIsCoolAndCapped() {
        let base = Sampling(temperature: 0.8, topP: 0.9, topK: 40, minP: 0.05, seed: 7, maxTokens: 4_000)
        let out = SummaryRequest.sampling(from: base, contextLength: 8_192)
        #expect(out.temperature == 0.3)
        #expect(out.maxTokens == 800)
        #expect(out.topP == 0.9)
        #expect(SummaryRequest.sampling(from: base, contextLength: 4_096).maxTokens == 409)
    }

    @Test func paramsTurnThinkingOffAndCarryTheSummarySampling() {
        let base = Sampling(temperature: 0.8, topP: 0.9, topK: 40, minP: 0.05, seed: 7, maxTokens: 4_000)
        let params = SummaryRequest.params(requestID: "s1", messages: [WireMessage(role: "user", content: "x")], base: base,
                                           contextLength: 8_192)
        #expect(params.thinking == false)
        #expect(params.tools == nil)
        #expect(params.taskCard == nil)
        #expect(params.sampling.temperature == 0.3)
        #expect(params.sampling.maxTokens == 800)
        #expect(params.requestID == "s1")
    }

    @Test func acceptRejectsEmptyAndThinkingOnly() {
        #expect(SummaryRequest.accept("<think>x</think>", capTokens: 800) == nil)
        #expect(SummaryRequest.accept("  ok  ", capTokens: 800) == nil)
        #expect(SummaryRequest.accept("", capTokens: 800) == nil)
        #expect(SummaryRequest.accept("12345 67890 12345 67890 !!!", capTokens: 800) == nil)
        #expect(SummaryRequest.accept("<think>plan</think>\n  The user wanted the build fixed, and it was.  ", capTokens: 800)
            == "The user wanted the build fixed, and it was.")
    }

    @Test func acceptCutsAtCap() throws {
        let raw = String(repeating: "word ", count: 200)
        let out = try #require(SummaryRequest.accept(raw, capTokens: 10))
        #expect(out.count <= 40)
        #expect(out.count >= 36)
    }

    @Test func standInExact() {
        #expect(SummaryRequest.standIn == "Earlier messages are not shown. The task card lists what was done; use recall to look up details.")
    }

    @Test func transcriptComesFirstAndTheTwoRulesAreSaid() throws {
        let messages = SummaryRequest.messages(chunk: "Step 1 — read_file(/n/file-01.txt) → ok:\nThe code word is cobaltfern.",
                                               previousSummary: "Bismuth listed the folder.",
                                               card: "Plan:\n[ ] Read file-05.txt", hint: nil, capTokens: 800)
        let instruction = messages[0].content
        // The transcript wins over the card and over the older summary, and that is said before either "keep" rule.
        let wins = try #require(instruction.range(of: "Where the card or the summary so far differs from the transcript, the transcript is right."))
        let keepResults = try #require(instruction.range(of: "Keep every result the user asked for (names, values, answers) exactly."))
        let keepSummary = try #require(instruction.range(of: "Keep what the summary so far says"))
        #expect(wins.upperBound <= keepResults.lowerBound)
        #expect(wins.upperBound <= keepSummary.lowerBound)
        #expect(!instruction.contains("Leave out anything the task card already lists"))
        #expect(instruction.contains("each result stays with the file or step it came from."))
        let body = messages[1].content
        // The older summary, then the transcript, then the card: the transcript is read before the plan.
        #expect(body.hasPrefix("Summary so far (of the work before the part below):\nBismuth listed the folder."))
        let summary = try #require(body.range(of: "Bismuth listed the folder."))
        let transcript = try #require(body.range(of: "Earlier work to summarise:\nStep 1"))
        let card = try #require(body.range(of: "Task card:\nPlan:"))
        #expect(summary.upperBound < transcript.lowerBound)
        #expect(transcript.upperBound < card.lowerBound)
        // With no summary yet, the transcript comes first.
        let first = SummaryRequest.messages(chunk: "User: hi", previousSummary: nil, card: "Goal: g", hint: nil, capTokens: 800)
        #expect(first[1].content.hasPrefix("Earlier work to summarise:\nUser: hi"))
        #expect(!first[0].content.contains("Keep what the summary so far says"))
    }
}
