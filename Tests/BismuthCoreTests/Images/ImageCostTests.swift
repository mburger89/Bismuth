import Foundation
import Testing
@testable import BismuthCore

/// What a picture costs: the engine's count, the projector's minimum, and the half-context budget that replaced the
/// two-message cap.
@Suite struct ImageCostTests {
    private func image(_ name: String, w: Int = 640, h: Int = 480) -> ImageAttachment {
        ImageAttachment(name: name, file: "\(name).png", pixelWidth: w, pixelHeight: h, byteCount: 1, recognizedText: nil)
    }

    private func look(_ id: String) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "c\(id)", name: "web_look", arguments: [:]), status: .done,
                                              result: "r", url: "https://a.test/", snapshotFile: "\(id).jpg"))
    }

    @Test func measuredCostWins() {
        let costs = ImageCosts(minimum: 0, measured: ["a": 1_100])
        #expect(costs.tokens(path: "a", estimate: 50) == 1_100)
        #expect(costs.tokens(path: "b", estimate: 50) == 50)
        #expect(costs.tokens(path: nil, estimate: 50) == 50)
    }

    @Test func minimumFloorsTheEstimate() {
        let costs = ImageCosts(minimum: 1_024)
        #expect(costs.tokens(path: "a", estimate: 50) == 1_024)
        #expect(costs.tokens(path: "a", estimate: 2_000) == 2_000)
        // A measured count is what the engine took, whatever the minimum.
        #expect(ImageCosts(minimum: 1_024, measured: ["a": 900]).tokens(path: "a", estimate: 50) == 900)
    }

    /// The engine never gives a picture more than its maximum (the MLX Qwen processors stop at 1,280 tokens): the estimate
    /// of a big square picture stops there too, so it is not 40 % too high.
    @Test func maximumCapsTheEstimate() {
        let big = image("sq", w: 1_500, h: 1_500)
        let uncapped = ImagePolicy.estimatedTokens(big, longestSide: 1_344, tokenPixels: 32)
        #expect(uncapped == 1_768)
        #expect(ImagePolicy.estimatedTokens(big, longestSide: 1_344, tokenPixels: 32, maximum: 1_280) == 1_280)
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280)
        let context = ImageSendContext(canSee: true, contextLength: 16_384, path: { "/d/\($0.file)" }, costs: costs)
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "x", images: [big]), context) == 1_280)
        // A small picture is still raised to the minimum, and a count the engine gave still wins.
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "x", images: [image("s", w: 448, h: 252)]), context) == 1_024)
        var counted = costs
        counted.measured = ["/d/sq.png": 1_225]
        let measuredContext = ImageSendContext(canSee: true, contextLength: 16_384, path: { "/d/\($0.file)" }, costs: counted)
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "x", images: [big]), measuredContext) == 1_225)
    }

    @Test func noCountCapOnPictures() {
        // Five small pictures at 300 tokens each fit half of 8,192.
        let blocks: [ChatBlock] = (0..<5).map { .user(id: "u\($0)", text: "x", images: [image("p\($0)")]) }
        let seen = ImagePolicy.imageMessageIndices(in: blocks, contextLength: 8_192, cost: { _ in 300 })
        #expect(seen == [0, 1, 2, 3, 4])
        // And through the wire: all five go as pictures.
        let context = ImageSendContext(canSee: true, contextLength: 8_192, path: { "/d/\($0.file)" },
                                       costs: ImageCosts(minimum: 300))
        let wire = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: context)
        #expect(wire.allSatisfy { $0.imagePaths?.count == 1 })
    }

    @Test func newestAlwaysKept() {
        let blocks: [ChatBlock] = [.user(id: "u0", text: "x", images: [image("p")])]
        #expect(ImagePolicy.imageMessageIndices(in: blocks, contextLength: 8_192, cost: { _ in 5_000 }) == [0])
        // An older one that would push past half is demoted.
        let two: [ChatBlock] = [.user(id: "u0", text: "x", images: [image("a")]), .user(id: "u1", text: "x", images: [image("b")])]
        #expect(ImagePolicy.imageMessageIndices(in: two, contextLength: 8_192, cost: { _ in 3_000 }) == [1])
    }

    @Test func toolPictureUsesItsEstimate() {
        let context = ImageSendContext(canSee: true, contextLength: 32_768, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                       costs: ImageCosts(minimum: 3_000))
        #expect(ImagePolicy.blockCost(look("k"), context) == 3_000)               // max(2308, minimum)
        let small = ImageSendContext(canSee: true, contextLength: 32_768, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                     costs: ImageCosts(minimum: 1_024))
        #expect(ImagePolicy.blockCost(look("k"), small) == ImagePolicy.toolPictureEstimate)
        #expect(ImagePolicy.toolPictureEstimate == 2_308)
        let measured = ImageSendContext(canSee: true, contextLength: 32_768, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                        costs: ImageCosts(minimum: 1_024, measured: ["/s/k.jpg": 1_500]))
        #expect(ImagePolicy.blockCost(look("k"), measured) == 1_500)
    }

    @Test func toolPictureWithKnownSizeCostsItsSentSize() {
        let context = ImageSendContext(canSee: true, contextLength: 8_192, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                       lookSize: { _ in (1_344, 1_344) }, costs: ImageCosts(minimum: 1_024))
        // Sent at most context / 8 = 1,024 tokens, and the minimum is 1,024.
        #expect(ImagePolicy.blockCost(look("k"), context) == 1_024)
    }

    @Test func minimumDemotesOlderPicturesOnSmallContext() {
        let blocks: [ChatBlock] = (0..<6).map { look("k\($0)") }
        let costs = ImageCosts(minimum: 1_024)
        // Sizes known: each is sent scaled to the 1,024-token cap, so four fit the 4,096 budget.
        let sized = ImageSendContext(canSee: true, contextLength: 8_192, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                     lookSize: { _ in (1_344, 1_344) }, costs: costs)
        let wire = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: sized).filter { $0.role == "tool" }
        #expect(wire.map { $0.imagePaths != nil } == [false, false, true, true, true, true])
        #expect(wire.prefix(2).allSatisfy { $0.content.hasSuffix("[Earlier page image from https://a.test/.]") })
        // Sizes unknown: each costs 2,308, so only the newest stays.
        let unknown = ImageSendContext(canSee: true, contextLength: 8_192, path: { _ in nil }, lookPath: { "/s/\($0)" }, costs: costs)
        let one = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: unknown).filter { $0.role == "tool" }
        #expect(one.map { $0.imagePaths != nil } == [false, false, false, false, false, true])
        // The estimate counts every picture that is sent, at least the minimum each.
        let all = ImageSendContext(canSee: true, contextLength: 8_192, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                   lookSize: { _ in (1_344, 1_344) }, costs: costs)
        let sentAll = blocks.indices.map { i in WireMessage(role: "tool", content: "", toolCallID: "c\(i)", name: "web_look",
                                                            imagePaths: ["/s/k\(i).jpg"]) }
        let total = PromptEstimate.estimate(messages: sentAll, newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                            compactionID: nil, blockCount: 6, contextLength: 8_192, imageCosts: all.costs)
        #expect(total >= 6 * 1_024)
    }

    @Test func smallContextNeverShrinksBelowMinimum() {
        let a = image("s", w: 5_120, h: 2_880)
        // Cap at 4,096 is 512; with a minimum of 1,024 the picture is sent at the largest side whose estimate fits 1,024.
        let side = ImagePolicy.sendLongestSide(a, contextLength: 4_096, minimum: 1_024)
        #expect(side > 100)
        #expect(ImagePolicy.estimatedTokens(a, longestSide: side) <= 1_024)
        #expect(ImagePolicy.estimatedTokens(a, longestSide: side + 1) > 1_024)
        #expect(ImagePolicy.sendLongestSide(a, contextLength: 4_096) < side)
        // fits sums max(estimate, minimum): one picture is 1,024 of the 2,048 half; two are not.
        #expect(ImagePolicy.fits(images: [a], contextLength: 4_096, minimum: 1_024))
        #expect(!ImagePolicy.fits(images: [a, a], contextLength: 4_096, minimum: 1_024 + 1))
        #expect(!ImagePolicy.fits(images: [image("t", w: 28, h: 28), image("u", w: 28, h: 28), image("v", w: 28, h: 28)],
                                  contextLength: 4_096, minimum: 1_024))
    }

    @Test func estimateUsesCountedPaths() {
        let message = WireMessage(role: "user", content: "", imagePaths: ["/a", "/b"])
        func total(_ costs: ImageCosts) -> Int {
            PromptEstimate.estimate(messages: [message], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                    compactionID: nil, blockCount: 1, contextLength: 32_768, imageCosts: costs)
        }
        let flat = total(ImageCosts())
        #expect(total(ImageCosts(measured: ["/a": 100, "/b": 100])) == flat - 2 * 2_308 + 200)
    }

    @Test func unmeasuredPictureIsPricedAtItsSentSize() {
        // A 640 x 480 picture sent as is: 23 x 18 + 4 = 418 tokens, not the flat 2,308.
        let message = WireMessage(role: "user", content: "", imagePaths: ["/a"])
        func total(_ costs: ImageCosts) -> Int {
            PromptEstimate.estimate(messages: [message], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                    compactionID: nil, blockCount: 1, contextLength: 32_768, imageCosts: costs)
        }
        #expect(total(ImageCosts(estimated: ["/a": 418])) == total(ImageCosts()) - 2_308 + 418)
        #expect(total(ImageCosts(minimum: 1_024, estimated: ["/a": 418])) == total(ImageCosts()) - 2_308 + 1_024)
    }

    @Test func qwen3PatchesAre32Pixels() {
        let a = image("s", w: 640, h: 480)
        #expect(ImagePolicy.estimatedTokens(a) == 23 * 18 + 4)
        #expect(ImagePolicy.estimatedTokens(a, tokenPixels: 32) == 20 * 15 + 4)
        let context = ImageSendContext(canSee: true, contextLength: 32_768, path: { _ in "/a" }, costs: ImageCosts(tokenPixels: 32))
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "", images: [a]), context) == 20 * 15 + 4)
    }
}
