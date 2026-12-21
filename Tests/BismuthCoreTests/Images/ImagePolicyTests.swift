import Foundation
import Testing
@testable import BismuthCore

@Suite struct ImagePolicyTests {
    private func image(_ name: String, text: String? = nil, w: Int = 640, h: Int = 480) -> ImageAttachment {
        ImageAttachment(name: name, file: "\(name).png", pixelWidth: w, pixelHeight: h, byteCount: 1, recognizedText: text)
    }

    private func context(canSee: Bool, contextLength: Int = 32_768) -> ImageSendContext {
        ImageSendContext(canSee: canSee, contextLength: contextLength) { "/data/\($0.file).model.png" }
    }

    @Test func textOnlyModelGetsRecognisedText() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "why?", images: [image("shot", text: "Error 42")])])
        let wire = log.wireMessages(systemPrompt: "", images: context(canSee: false))
        #expect(wire.count == 1)
        #expect(wire[0].content == "[Text read from image \"shot\":]\nError 42\n\nwhy?")
        #expect(wire[0].imagePaths == nil)
    }

    @Test func noTextImageSaysSo() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "what is this", images: [image("photo", text: ""), image("blank", text: "")])])
        let wire = log.wireMessages(systemPrompt: "", images: context(canSee: false))
        #expect(wire[0].content == "[No text found in image \"photo\".]\n\n[No text found in image \"blank\".]\n\nwhat is this")
    }

    @Test func visionModelKeepsPicturesWhileTheyFitHalfTheContext() {
        let log = ChatLog(blocks: [
            .user(id: "u1", text: "one", images: [image("a", text: "AAA")]),
            .assistantText(id: "a2", text: "ok", modelName: "m"),
            .user(id: "u3", text: "plain"),
            .user(id: "u4", text: "two", images: [image("b", text: "BBB"), image("c")]),
            .user(id: "u5", text: "three", images: [image("d", text: "DDD")]),
        ])
        // Each picture costs the projector's minimum, 1,100: the newest three (3,300) fit half of 8,192; the fourth (4,400) would not.
        let costed = ImageSendContext(canSee: true, contextLength: 8_192, path: { "/data/\($0.file).model.png" },
                                      costs: ImageCosts(minimum: 1_100))
        let wire = log.wireMessages(systemPrompt: "", images: costed)
        #expect(wire[0].imagePaths == nil)
        #expect(wire[0].content == "[Earlier image \"a\", text read from it:]\nAAA\n\none")
        #expect(wire[2].imagePaths == nil)
        #expect(wire[3].imagePaths == ["/data/b.png.model.png", "/data/c.png.model.png"])
        #expect(wire[3].content == "[Text read from image \"b\":]\nBBB\n\ntwo")
        #expect(wire[4].imagePaths == ["/data/d.png.model.png"])
        #expect(wire[4].content == "[Text read from image \"d\":]\nDDD\n\nthree")
    }

    @Test func visionModelAlsoGetsCappedText() {
        let long = String(repeating: "x", count: 1_199) + "e\u{301}" + "tail"
        let log = ChatLog(blocks: [.user(id: "u1", text: "q", images: [image("a", text: long)])])
        let wire = log.wireMessages(systemPrompt: "", images: context(canSee: true))
        let expected = "[Text read from image \"a\":]\n" + String(repeating: "x", count: 1_199) + "e\u{301}" + "\n\nq"
        #expect(wire[0].content == expected)
    }

    @Test func textOnlyCapFollowsToolBudget() {
        let long = String(repeating: "y", count: 40_000)
        let log = ChatLog(blocks: [.user(id: "u1", text: "", images: [image("a", text: long)])])
        let wire = log.wireMessages(systemPrompt: "", images: context(canSee: false, contextLength: 8_192))
        let cap = toolResultBudgetTokens(contextLength: 8_192) * 4
        #expect(wire[0].content == "[Text read from image \"a\":]\n" + String(repeating: "y", count: cap))
    }

    @Test func reopenedAsTextOnlySendsAllAsText() {
        let log = ChatLog(blocks: [
            .user(id: "u1", text: "one", images: [image("a", text: "AAA")]),
            .user(id: "u2", text: "two", images: [image("b", text: "BBB")]),
        ])
        let wire = log.wireMessages(systemPrompt: "sys", images: context(canSee: false))
        #expect(wire.allSatisfy { $0.imagePaths == nil })
        #expect(wire[1].content == "[Text read from image \"a\":]\nAAA\n\none")
        #expect(wire[2].content == "[Text read from image \"b\":]\nBBB\n\ntwo")
    }

    @Test func stage2SignatureUnchanged() {
        let log = ChatLog(blocks: [.user(id: "u1", text: "hi")])
        #expect(log.wireMessages(systemPrompt: "") == [WireMessage(role: "user", content: "hi")])
    }

    @Test func estimatedTokensForScreenshot() {
        let a = image("s", w: 5120, h: 2880)
        #expect(ImagePolicy.estimatedTokens(a) == 1300)
        #expect(ImagePolicy.estimatedTokens(image("small", w: 280, h: 280)) == 100 + 4)
    }

    @Test func capScalesDownForSmallContext() {
        let a = image("s", w: 5120, h: 2880)
        let cap = 4_096 / 8
        #expect(cap == 512)
        let side = ImagePolicy.sendLongestSide(a, contextLength: 4_096)
        #expect(side < 1_344)
        #expect(ImagePolicy.estimatedTokens(a, longestSide: side) <= cap)
        #expect(ImagePolicy.estimatedTokens(a, longestSide: side + 1) > cap)
        #expect(ImagePolicy.sendLongestSide(a, contextLength: 262_144) == 1_344)
    }

    @Test func tooManyForContextRefused() {
        let shots = (0..<8).map { image("s\($0)", w: 5120, h: 2880) }
        #expect(!ImagePolicy.fits(images: shots, contextLength: 4_096))
        #expect(ImagePolicy.fits(images: Array(shots.prefix(1)), contextLength: 4_096))
        #expect(ImagePolicy.fits(images: shots, contextLength: 262_144))
    }

    // MARK: - Model-aware budget (Ruling P15)

    private func shots(_ n: Int, prefix: String, text: String? = nil) -> [ImageAttachment] {
        (0..<n).map { image("\(prefix)\($0)", text: text, w: 2880, h: 1800) }
    }

    @Test func twoFourScreenshotMessagesStayUnderContextOnVisionModel() {
        let older = shots(4, prefix: "o"), newer = shots(4, prefix: "n")
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a", images: older), .user(id: "u2", text: "b", images: newer)]
        let length = 8_192
        #expect(ImagePolicy.fits(images: newer, contextLength: length))
        let seen = ImagePolicy.imageMessageIndices(in: blocks, contextLength: length)
        #expect(seen == [1])
        let wire = ChatLog(blocks: blocks).wireMessages(
            systemPrompt: "", images: ImageSendContext(canSee: true, contextLength: length) { "/d/\($0.file)" })
        #expect(wire[0].imagePaths == nil)
        #expect(wire[1].imagePaths?.count == 4)
        let total = newer.reduce(0) { $0 + ImagePolicy.estimatedTokens($1, longestSide: ImagePolicy.sendLongestSide($1, contextLength: length)) }
        #expect(total <= length / 2)
    }

    @Test func smallOlderMessageKeepsItsImages() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a", images: [image("a")]), .user(id: "u2", text: "b", images: [image("b")])]
        #expect(ImagePolicy.imageMessageIndices(in: blocks, contextLength: 8_192) == [0, 1])
    }

    @Test func visionRefusesOnlyWhenTheNewMessageAloneIsTooBig() {
        #expect(!ImagePolicy.fits(images: shots(8, prefix: "x"), contextLength: 4_096))
        #expect(ImagePolicy.fits(images: shots(4, prefix: "x"), contextLength: 8_192))
    }

    @Test func textOnlyAcceptsFiveLargeScreenshotsWithShortText() {
        #expect(ImagePolicy.fits(images: shots(5, prefix: "s", text: "Error 42"), contextLength: 8_192, canSee: false))
    }

    @Test func textOnlyRefusesEightDenseScreenshots() {
        let dense = String(repeating: "word ", count: 2_000)
        #expect(!ImagePolicy.fits(images: shots(8, prefix: "s", text: dense), contextLength: 8_192, canSee: false))
    }
}
