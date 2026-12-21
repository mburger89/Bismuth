import Foundation
import Testing
@testable import BismuthCore

@Suite struct ClipMessagesTests {
    private func video(_ name: String, text: String? = nil, moments: Int = 4) -> ImageAttachment {
        let clip = ClipPolicyTests.clip(moments: moments, scenes: [0], seconds: 75)
        return ImageAttachment(name: name, file: "\(name)-0a.jpg", pixelWidth: 1920, pixelHeight: 1080, byteCount: 1,
                               recognizedText: text, clip: clip)
    }

    private func picture(_ name: String) -> ImageAttachment {
        ImageAttachment(name: name, file: "\(name).png", pixelWidth: 640, pixelHeight: 480, byteCount: 1)
    }

    /// Every moment of every clip resolves to one path unless `gone` holds the attachment's id.
    private func context(canSee: Bool = true, length: Int = 32_768, gone: Set<UUID> = [],
                         costs: ImageCosts = ImageCosts(tokenPixels: 32, mergesVideoFrames: true)) -> ImageSendContext {
        ImageSendContext(canSee: canSee, contextLength: length, path: { "/data/\($0.file)" }, costs: costs,
                         clipMoments: { id in
                             gone.contains(id) ? nil : (0..<4).map { WireMoment(seconds: Double($0) * 10, paths: ["/data/\(id.uuidString)-\($0).jpg"]) }
                         })
    }

    @Test func newestVideoGoesAsClipsWithItsLine() {
        let v = video("trip", text: "Sale 50%")
        let wire = ChatLog(blocks: [.user(id: "u1", text: "what happens?", images: [v])]).wireMessages(systemPrompt: "", images: context())
        #expect(wire[0].clips?.count == 1)
        #expect(wire[0].clips?[0].count == 4)
        #expect(wire[0].imagePaths == nil)
        #expect(wire[0].content == "[Video \"trip\", 1:15, 4 frames from 0:00 to 1:15.]\n\n[Text read from image \"trip\":]\nSale 50%\n\nwhat happens?")
    }

    @Test func picturesComeBeforeVideosInTextAndPaths() {
        let v = video("clip")
        let p = picture("shot")
        let wire = ChatLog(blocks: [.user(id: "u1", text: "q", images: [v, p])]).wireMessages(systemPrompt: "", images: context())
        #expect(wire[0].imagePaths == ["/data/shot.png"])
        #expect(wire[0].clips?.count == 1)
        #expect(wire[0].content == "[Video \"clip\", 1:15, 4 frames from 0:00 to 1:15.]\n\nq")
    }

    @Test func theLineIsTheSameOnEveryTurn() {
        let v = video("trip")
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a", images: [v]), .assistantText(id: "a1", text: "ok", modelName: "m")]
        let first = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: context())
        let later = ChatLog(blocks: blocks + [.user(id: "u2", text: "more")]).wireMessages(systemPrompt: "", images: context())
        #expect(first[0] == later[0])
    }

    @Test func anOlderVideoOverHalfTheContextIsATextLine() {
        // 8,192 context: each video costs 4 moments of 640x360 (220 + 10)... a larger one is forced by a big per-moment price.
        let costs = ImageCosts(measured: [:], tokenPixels: 32, mergesVideoFrames: true)
        var priced = costs
        let old = video("old"), new = video("new")
        priced.measured = (0..<4).reduce(into: [:]) { $0["/data/\(old.id.uuidString)-\($1).jpg"] = 1_100 }
        let blocks: [ChatBlock] = [.user(id: "u1", text: "one", images: [old]), .assistantText(id: "a", text: "ok", modelName: "m"),
                                   .user(id: "u2", text: "two", images: [new])]
        let wire = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: context(length: 8_192, costs: priced))
        #expect(wire[0].clips == nil)
        #expect(wire[0].content == "[Earlier video \"old\", 1:15, not shown.]\n\none")
        #expect(wire[2].clips?.count == 1)
    }

    @Test func framesGoneFromDiskMeansTheTextLine() {
        let v = video("trip", text: "Hello")
        let wire = ChatLog(blocks: [.user(id: "u1", text: "q", images: [v])]).wireMessages(systemPrompt: "", images: context(gone: [v.id]))
        #expect(wire[0].clips == nil)
        #expect(wire[0].content == "[Earlier video \"trip\", 1:15, not shown.]\n\n[Earlier image \"trip\", text read from it:]\nHello\n\nq")
    }

    @Test func aModelThatCannotSeeGetsItsLine() {
        let v = video("trip", text: "Hello")
        let wire = ChatLog(blocks: [.user(id: "u1", text: "q", images: [v])]).wireMessages(systemPrompt: "", images: .textOnly(contextLength: 8_192))
        #expect(wire[0].clips == nil)
        #expect(wire[0].content == "[Video \"trip\", 1:15. This model can't see it.]\n\n[Text read from image \"trip\":]\nHello\n\nq")
    }

    @Test func aVideoCostsItsMomentsAndTheirTimes() {
        let v = video("trip")
        let c = context()
        // Merged frames at 896 on a 1920x1080 video: 448 each, +10 for the time, 4 moments resolved.
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "", images: [v]), c) == 4 * 458)
        var counted = c
        counted.costs.measured = ["/data/\(v.id.uuidString)-0.jpg": 100]
        #expect(ImagePolicy.blockCost(.user(id: "u", text: "", images: [v]), counted) == 100 + 10 + 3 * 458)
    }

    @Test func theSendCheckPricesAClipTheWayItWillBeSent() {
        let v = video("trip", moments: 32)
        // 2,048 context: as a picture a moment costs the projector's minimum, 1,024, and one moment is half the context plus
        // its time; merged, four small frames fit.
        #expect(!ImagePolicy.fits(images: [v], contextLength: 2_048, minimum: 1_024, tokenPixels: 32))
        #expect(ImagePolicy.fits(images: [v], contextLength: 2_048, minimum: 1_024, tokenPixels: 32, mergesVideoFrames: true))
    }

    @Test func aToolsVideoIsPricedAtItsOwnSize() {
        var clip = ClipPolicyTests.clip(moments: 32, scenes: [])
        clip.pixelWidth = 1440
        clip.pixelHeight = 1080
        let record = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done, clip: clip)
        let c = context()
        #expect(ImagePolicy.blockCost(.tool(id: "t", record: record), c) == 13 * (588 + 10))
        clip.pixelWidth = nil
        clip.pixelHeight = nil
        let plain = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done, clip: clip)
        #expect(ImagePolicy.blockCost(.tool(id: "t", record: plain), c) == 17 * (448 + 10))
    }

    @Test func aToolsVideoIsPlacedOnItsMessage() {
        let record = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done, result: "ok",
                                     clip: ClipPolicyTests.clip(moments: 2))
        var c = context()
        c.toolClipMoments = { $0 == "c1" ? [WireMoment(seconds: 1, paths: ["/data/t.jpg"])] : nil }
        let wire = ChatLog(blocks: [.user(id: "u", text: "go"), .tool(id: "t1", record: record)]).wireMessages(systemPrompt: "", images: c)
        let tool = wire.first { $0.role == "tool" }
        #expect(tool?.clips == [[WireMoment(seconds: 1, paths: ["/data/t.jpg"])]])
        #expect(tool?.content == "ok")
    }

    @Test func aToolsVideoThatIsNotSentLeavesALine() {
        let record = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done,
                                     result: "Frames from 0:00 to 0:10 of \"a.mov\", 0:10.", clip: ClipPolicyTests.clip(moments: 2))
        let blocks: [ChatBlock] = [.user(id: "u", text: "go"), .tool(id: "t1", record: record)]
        // Frames gone from disk.
        let gone = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: context()).first { $0.role == "tool" }
        #expect(gone?.clips == nil)
        #expect(gone?.content == "Frames from 0:00 to 0:10 of \"a.mov\", 0:10.\n[Earlier video frames, not shown.]")
        // A model that cannot see.
        var blind = context(canSee: false)
        blind.toolClipMoments = { _ in [WireMoment(seconds: 1, paths: ["/data/t.jpg"])] }
        let text = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: blind).first { $0.role == "tool" }
        #expect(text?.clips == nil && text?.content.hasSuffix(ClipPolicy.earlierFramesLine) == true)
        // A newer one pushes the older one out of half the context: only the older gets the line.
        var small = context(length: 4_096, costs: ImageCosts(minimum: 1_500))
        small.toolClipMoments = { _ in [WireMoment(seconds: 1, paths: ["/data/t.jpg"])] }
        var newer = record
        newer.call = ToolCall(id: "c2", name: "watch_video", arguments: [:])
        let two = ChatLog(blocks: blocks + [.tool(id: "t2", record: newer)]).wireMessages(systemPrompt: "", images: small).filter { $0.role == "tool" }
        #expect(two.count == 2 && two[0].clips == nil && two[0].content.hasSuffix(ClipPolicy.earlierFramesLine))
        #expect(two[1].clips != nil && !two[1].content.contains("Earlier video"))
    }

    @Test func theBadgeIsPerVideoAndFollowsWhatIsSent() {
        let seen = video("seen"), lost = video("lost"), text = ImageAttachment(name: "p", file: "p.png", pixelWidth: 1, pixelHeight: 1, byteCount: 1)
        var log = ChatLog(blocks: [.user(id: "u", text: "x", images: [seen, lost, text])])
        let id = lost.id
        log.recordImageDelivery(canSee: true, contextLength: 32_768, clipSent: { $0.id != id })
        guard case .user(_, _, let images) = log.blocks[0] else { Issue.record("no user block"); return }
        #expect(images.map(\.sentAsImage) == [true, false, true])
        var blind = ChatLog(blocks: [.user(id: "u", text: "x", images: [seen])])
        blind.recordImageDelivery(canSee: false)
        guard case .user(_, _, let b) = blind.blocks[0] else { return }
        #expect(b[0].sentAsImage == false)
        // Older than the half-context budget: text only.
        let older = video("older")
        var two = ChatLog(blocks: [.user(id: "u1", text: "", images: [older]), .user(id: "u2", text: "", images: [seen])])
        two.recordImageDelivery(canSee: true, contextLength: 4_096, cost: { _ in 3_000 })
        let flags = two.blocks.compactMap { b -> Bool? in if case .user(_, _, let i) = b { i[0].sentAsImage } else { nil } }
        #expect(flags == [false, true])
    }

    @Test func promptEstimateCountsMoments() {
        let moments = (0..<4).map { WireMoment(seconds: Double($0), paths: ["/p/\($0).jpg"]) }
        let plain = PromptEstimate.estimate(messages: [WireMessage(role: "user", content: "")], newMessagesFrom: nil, baseline: nil,
                                            toolsChars: 0, card: nil, compactionID: nil, blockCount: 1, contextLength: 8_192)
        let withClip = PromptEstimate.estimate(messages: [WireMessage(role: "user", content: "", clips: [moments])], newMessagesFrom: nil,
                                               baseline: nil, toolsChars: 0, card: nil, compactionID: nil, blockCount: 1,
                                               contextLength: 8_192, imageCosts: ImageCosts(tokenPixels: 32, mergesVideoFrames: true))
        #expect(withClip - plain == 4 * (448 + 10))
        var counted = ImageCosts(tokenPixels: 32, mergesVideoFrames: true)
        counted.measured = ["/p/0.jpg": 50]
        let measured = PromptEstimate.estimate(messages: [WireMessage(role: "user", content: "", clips: [moments])], newMessagesFrom: nil,
                                               baseline: nil, toolsChars: 0, card: nil, compactionID: nil, blockCount: 1,
                                               contextLength: 8_192, imageCosts: counted)
        #expect(measured - plain == 50 + 10 + 3 * 458)
    }

    @Test func wireCodingKeepsOldMessagesAndAddsClips() throws {
        let old = try JSONDecoder().decode(WireMessage.self, from: Data(#"{"role":"user","content":"x"}"#.utf8))
        #expect(old.clips == nil)
        let message = WireMessage(role: "user", content: "x", clips: [[WireMoment(seconds: 1.5, paths: ["/a", "/b"])]])
        #expect(try JSONDecoder().decode(WireMessage.self, from: JSONEncoder().encode(message)) == message)
        #expect(!String(decoding: try JSONEncoder().encode(WireMessage(role: "user", content: "x")), as: UTF8.self).contains("clips"))
        let load = try JSONDecoder().decode(LoadResult.self, from: Data(#"{"loadMilliseconds":1,"contextLength":2,"chatTemplateFallback":false}"#.utf8))
        #expect(load.mergesVideoFrames == nil)
    }
}
