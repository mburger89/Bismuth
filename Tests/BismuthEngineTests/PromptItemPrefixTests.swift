import Testing
import llama
@testable import BismuthEngine

@Suite struct PromptItemPrefixTests {
    private static func tokens(_ values: [llama_token]) -> [PromptItem] { values.map { .token($0) } }

    @Test func textOnlyItemsMatchTokens() {
        let tokens: [llama_token] = [5, 9, 9, 1, 42]
        let items = LlamaGeneration.promptItems(tokens: tokens)
        #expect(items == tokens.map { PromptItem.token($0) })
        #expect(LlamaGeneration.positionCount(of: items[...]) == tokens.count)
        // Same reuse as the token form: one item is always left to decode.
        #expect(LlamaGeneration.commonPrefixLength(items, items) == 4)
        #expect(LlamaGeneration.commonPrefixLength(tokens, tokens) == 4)
        // Text-only checkpoint decisions equal the stage 1 rule, in items and in positions.
        for count in [100, 287, 288, 543, 544, 1000, 2080] {
            let prompt = LlamaGeneration.promptItems(tokens: [llama_token](repeating: 7, count: count))
            let old = LlamaGeneration.checkpointPosition(promptCount: count, reused: 0, microBatch: 256)
            let plan = LlamaGeneration.checkpointPlan(items: prompt, reusedItems: 0, microBatch: 256)
            #expect(plan?.items == old)
            #expect(plan?.position == old)
        }
    }

    @Test func prefixStopsAtImageBoundary() {
        let a = Self.tokens([1, 2]) + [.image(id: "A", nPos: 64)] + Self.tokens([3])
        let b = Self.tokens([1, 2]) + [.image(id: "B", nPos: 64)] + Self.tokens([3])
        #expect(LlamaGeneration.commonPrefixLength(a, b) == 2)
    }

    @Test func prefixIncludesWholeImage() {
        let cached = Self.tokens([1, 2]) + [.image(id: "A", nPos: 64)] + Self.tokens([3, 4])
        let new = Self.tokens([1, 2]) + [.image(id: "A", nPos: 64)] + Self.tokens([3, 9])
        let reused = LlamaGeneration.commonPrefixLength(cached, new)
        #expect(reused == 4)
        #expect(LlamaGeneration.positionCount(of: new[0..<reused]) == 2 + 64 + 1)
    }

    @Test func imageWithDifferentSizeDoesNotMatch() {
        let a: [PromptItem] = [.token(1), .image(id: "A", nPos: 64), .token(2)]
        let b: [PromptItem] = [.token(1), .image(id: "A", nPos: 30), .token(2)]
        #expect(LlamaGeneration.commonPrefixLength(a, b) == 1)
    }

    @Test func checkpointNeverInsideImage() {
        // 200 tokens, an image on positions 200..<300, 100 tokens: a plain boundary would be 256, inside the image.
        let items = Self.tokens([llama_token](repeating: 1, count: 200)) + [.image(id: "A", nPos: 100)]
            + Self.tokens([llama_token](repeating: 2, count: 100))
        let plan = LlamaGeneration.checkpointPlan(items: items, reusedItems: 0, microBatch: 128, minimum: 128)
        #expect(plan?.items == 200)
        #expect(plan?.position == 200)

        // The same moved checkpoint can fall below the minimum or the reused prefix: then there is none.
        #expect(LlamaGeneration.checkpointPlan(items: items, reusedItems: 0, microBatch: 128) == nil)

        // Sweep: whatever the layout, the position is an item boundary and never strictly inside an image.
        for before in stride(from: 0, through: 600, by: 37) {
            for npos in [1, 30, 64, 240] {
                for after in [40, 100, 400] {
                    let layout = Self.tokens([llama_token](repeating: 1, count: before)) + [.image(id: "A", nPos: npos)]
                        + Self.tokens([llama_token](repeating: 2, count: after))
                    guard let plan = LlamaGeneration.checkpointPlan(items: layout, reusedItems: 0, microBatch: 128, minimum: 0) else { continue }
                    let imageStart = before, imageEnd = before + npos
                    #expect(!(plan.position > imageStart && plan.position < imageEnd))
                    #expect(plan.position == LlamaGeneration.positionCount(of: layout[0..<plan.items]))
                    #expect(plan.position <= LlamaGeneration.positionCount(of: layout[...]) - 32)
                }
            }
        }
    }

    @Test func imageEvaluationStatusMapsPerChunkKind() {
        #expect(LlamaGeneration.mediaOutcome(status: 0, isImage: true) == .ok)
        #expect(LlamaGeneration.mediaOutcome(status: 1, isImage: false) == .contextFull)
        // On an image chunk status 1 is an encoder error, not a full cache.
        #expect(LlamaGeneration.mediaOutcome(status: 1, isImage: true) == .failed)
        #expect(LlamaGeneration.mediaOutcome(status: 2, isImage: false) == .failed)
    }
}
