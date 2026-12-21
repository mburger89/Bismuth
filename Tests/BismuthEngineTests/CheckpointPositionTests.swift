import Testing
@testable import BismuthEngine

@Suite struct CheckpointPositionTests {
    private func position(_ count: Int, reused: Int = 0, ubatch: Int = 256) -> Int? {
        LlamaGeneration.checkpointPosition(promptCount: count, reused: reused, microBatch: ubatch)
    }

    @Test func shortPromptsGetNoCheckpoint() {
        #expect(position(0) == nil)
        #expect(position(100) == nil)
        #expect(position(287) == nil)
    }

    @Test func firstBoundaryAt288() {
        #expect(position(288) == 256)
        #expect(position(511) == 256)
        #expect(position(543) == 256)
    }

    @Test func exactBoundaries() {
        #expect(position(544) == 512)  // 544 - 32 = 512 exactly on a boundary
        #expect(position(543) == 256)
        #expect(position(800) == 768)
        #expect(position(2080) == 2048)
    }

    @Test func positionIsAtLeastMarginFromEnd() throws {
        for count in 288...3000 {
            let at = try #require(position(count))
            #expect(at <= count - 32 && at % 256 == 0 && count - 32 - at < 256)
        }
    }

    @Test func reusedPrefixShiftsBoundaries() {
        #expect(position(1000, reused: 600) == 600 + 256 * 1)  // room 368 -> one chunk
        #expect(position(700, reused: 600) == nil)  // room 68 < ubatch
        #expect(position(900, reused: 300) == 300 + 256 * 2)
    }

    @Test func minimumStillApplies() {
        // Reused 0, boundary 128 with ubatch 128 is below the 256 minimum.
        #expect(LlamaGeneration.checkpointPosition(promptCount: 170, reused: 0, microBatch: 128) == nil)
        #expect(LlamaGeneration.checkpointPosition(promptCount: 300, reused: 0, microBatch: 128) == 256)
    }

    @Test func degenerateMicroBatch() {
        #expect(position(1000, ubatch: 0) == nil)
    }
}

@Suite struct CardCheckpointTests {
    private func items(_ count: Int) -> [PromptItem] { LlamaGeneration.promptItems(tokens: [Int32](repeating: 7, count: count)) }

    @Test func checkpointAtTheExactCardCut() {
        // 3,000 items, the card at item 2,400, end = 2,400 - 16: the checkpoint is at the cut, not the ubatch boundary before it.
        let plan = LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 0, microBatch: 256, end: 2384)
        #expect(plan?.position == 2384)
        #expect(plan?.items == 2384)
    }

    @Test func checkpointFromReusedPrefixWithCard() {
        let plan = LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 1000, microBatch: 256, end: 2384)
        #expect(plan?.position == 2384)
    }

    @Test func noCardKeepsStage1Rule() {
        let prompt = items(1000)
        let old = LlamaGeneration.checkpointPosition(promptCount: 1000, reused: 0, microBatch: 256)
        #expect(LlamaGeneration.checkpointPlan(items: prompt, reusedItems: 0, microBatch: 256, end: nil)?.position == old)
        #expect(LlamaGeneration.checkpointPlan(items: prompt, reusedItems: 0, microBatch: 256)?.position == old)
    }

    @Test func cardTooEarlyNoCheckpoint() {
        #expect(LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 0, microBatch: 256, end: 255) == nil)
        #expect(LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 0, microBatch: 256, end: 0) == nil)
        // Nothing new to decode before the card: the cut does not pass the reused prefix.
        #expect(LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 2384, microBatch: 256, end: 2384) == nil)
        #expect(LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 2400, microBatch: 256, end: 2384) == nil)
        // A short pass before the card is worth a checkpoint: 84 new tokens before the cut.
        #expect(LlamaGeneration.checkpointPlan(items: items(3000), reusedItems: 2300, microBatch: 256, end: 2384)?.position == 2384)
    }

    @Test func endPastPromptIsClamped() {
        let plan = LlamaGeneration.checkpointPlan(items: items(600), reusedItems: 0, microBatch: 256, end: 5000)
        #expect(plan?.position == 600)
    }

    @Test func cardCheckpointNeverInsideImage() {
        // 200 tokens, an image on positions 200..<300, then 400 tokens; end 450 would give 384 on a 128 grid.
        let layout = items(200) + [.image(id: "A", nPos: 100)] + items(400)
        let plan = LlamaGeneration.checkpointPlan(items: layout, reusedItems: 0, microBatch: 128, end: 450, minimum: 128)
        #expect(plan?.position == 450)  // past the image: the cut outside it stays
        let inside = LlamaGeneration.checkpointPlan(items: layout, reusedItems: 0, microBatch: 128, end: 290, minimum: 128)
        #expect(inside?.position == 200)  // 256 is inside the image, so it moves back to the image start
        for end in stride(from: 0, through: 700, by: 13) {
            guard let plan = LlamaGeneration.checkpointPlan(items: layout, reusedItems: 0, microBatch: 128, end: end, minimum: 0) else { continue }
            #expect(!(plan.position > 200 && plan.position < 300))
            #expect(plan.position <= end)
        }
    }

    /// A hybrid model's step after a picture read: text, the picture, then the last text segment holding the card.
    private var imagePrompt: (items: [PromptItem], segments: [(isImage: Bool, items: Range<Int>)]) {
        let layout = items(600) + [.image(id: "A", nPos: 100)] + items(500)
        return (layout, [(false, 0..<600), (true, 600..<601), (false, 601..<1101)])
    }

    @Test func imagePromptCheckpointLandsBeforeTheCard() throws {
        let prompt = imagePrompt
        // The last segment starts at position 700; 300 of its tokens come before the card, which starts at 1000.
        let end = try #require(LlamaGeneration.mediaCardEnd(items: prompt.items, segments: prompt.segments, stableTailTokens: 300))
        #expect(end == 700 + 300 - LlamaGeneration.cardHeaderMargin)
        let plan = try #require(LlamaGeneration.checkpointPlan(items: prompt.items, reusedItems: 0, microBatch: 512, end: end))
        #expect(plan.position == end)
        #expect(plan.position < 1000)
        // The micro-batch rule alone lands at 1024, inside the card, so the next step could not restore it.
        let old = LlamaGeneration.checkpointPlan(items: prompt.items, reusedItems: 0, microBatch: 512)
        #expect(old?.position == 1024)
    }

    @Test func imagePromptEndingInAPictureHasNoCardCut() {
        let layout = items(600) + [.image(id: "A", nPos: 100)]
        #expect(LlamaGeneration.mediaCardEnd(items: layout, segments: [(false, 0..<600), (true, 600..<601)], stableTailTokens: 5) == nil)
    }

    @Test func tailIsTheTextAfterTheLastMarker() {
        #expect(LlamaGeneration.textAfterLastMarker("a<m>b<m>c d", marker: "<m>") == "c d")
        #expect(LlamaGeneration.textAfterLastMarker("plain", marker: "<m>") == "plain")
    }
}
