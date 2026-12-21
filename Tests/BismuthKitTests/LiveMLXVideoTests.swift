import AVFoundation
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A local MLX Qwen3.5 model follows a generated four-scene video, and a picture next to a video, through the real
/// `VideoIntake`, the app's own planning and the real `bismuth-engine-mlx` process. Gated by `BISMUTH_LIVE=1`; needs
/// `BISMUTH_LIVE_MLX_MODEL`. No tools are offered. Every wait has a limit.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveMLXVideoTests {
    nonisolated static var model: String { ProcessInfo.processInfo.environment["BISMUTH_LIVE_MLX_MODEL"] ?? "" }

    static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_MLX_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/bismuth-engine-mlx")
    }

    struct Rig {
        let root: URL
        let chat: UUID
        let store: AttachmentStore
        let client: EngineClient
        let loaded: LoadResult
        let context: Int
        let costs: ImageCosts
        let video: ImageAttachment
        let picture: ImageAttachment
    }

    static func rig(context: Int = 8192) async throws -> Rig {
        try #require(!model.isEmpty, "set BISMUTH_LIVE_MLX_MODEL")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-livemlxvideo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("scenes.mp4")
        try await LiveVideoTests.writeClip([(220, 30, 30), (30, 200, 40), (30, 40, 220), (230, 220, 30)], seconds: 3, width: 1280, height: 720, to: source)
        let chat = UUID()
        let store = AttachmentStore(root: root.appendingPathComponent("attachments"))
        let video = try await VideoIntake.ingest(source, name: "scenes.mp4", chatID: chat, store: store)
        // A purple circle on white.
        let png = try LiveImageTests.writePNG("circle.png", in: root, width: 640, height: 360) { c in
            c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            c.setFillColor(CGColor(red: 0.55, green: 0.1, blue: 0.75, alpha: 1)); c.fillEllipse(in: CGRect(x: 220, y: 80, width: 200, height: 200))
        }
        let picture = try await ImageIntake.ingest(try Data(contentsOf: png), typeHint: "image/png", name: "circle.png", chatID: chat, store: store)
        let client = EngineClient(executable: engineURL())
        _ = try await client.start()
        let loaded = try await client.load(LoadParams(path: model, contextLength: context, kvCache: .f16, gpuLayers: -1))
        let costs = ImageCosts(minimum: loaded.imageMinTokens ?? 0, tokenPixels: loaded.imageTokenPixels ?? 32,
                               maximum: loaded.imageMaxTokens ?? .max, mergesVideoFrames: loaded.mergesVideoFrames)
        return Rig(root: root, chat: chat, store: store, client: client, loaded: loaded, context: context, costs: costs, video: video, picture: picture)
    }

    static func finish(_ rig: Rig) async {
        await rig.client.stop()
        try? FileManager.default.removeItem(at: rig.root)
    }

    static func params(_ rig: Rig, _ id: String, blocks: [ChatBlock], maxTokens: Int = 200) async -> (GenerateParams, [UUID: [WireMoment]]) {
        let (moments, estimates) = await ChatSession.resolveClips(blocks: blocks, length: rig.context, chatID: rig.chat, costs: rig.costs,
                                                                    attachments: rig.store)
        var priced = rig.costs
        priced.estimated = estimates
        let send = ImageSendContext(canSee: true, contextLength: rig.context, path: { [store = rig.store, chat = rig.chat] in store.url(chatID: chat, file: $0.file).path },
                                    costs: priced, clipMoments: { moments[$0] })
        let wire = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: send)
        let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: maxTokens)
        return (GenerateParams(requestID: id, messages: wire, sampling: sampling, thinking: false), moments)
    }

    static func report(_ label: String, _ r: (text: String, result: GenerateResult?, hung: Bool)) {
        let x = r.result
        print("LIVEMLXVIDEO \(label) hung=\(r.hung) stop=\(String(describing: x?.stopReason)) promptTokens=\(x?.promptTokens ?? -1) ttft=\(Int(x?.timeToFirstTokenMs ?? -1))ms imageTokens=\(x?.imageTokens ?? []) momentTokens=\(x?.momentTokens ?? [])")
        print("LIVEMLXVIDEO \(label) text=\(r.text.debugDescription)")
    }

    @Test func fourSceneVideoIsFollowed() async throws {
        let rig = try await Self.rig()
        defer { Task { await Self.finish(rig) } }
        #expect(rig.loaded.canSeeImages)
        #expect(rig.loaded.mergesVideoFrames == true)
        var blocks: [ChatBlock] = [.user(id: "u1", text: "What colour is the screen in this video? Name every colour in order, with the time it appears.", images: [rig.video])]
        let (first, moments) = await Self.params(rig, "v1", blocks: blocks)
        let sent = moments[rig.video.id] ?? []
        let one = try await LiveVideoTests.run(rig.client, first, limit: .seconds(240))
        print("LIVEMLXVIDEO context \(rig.context) moments sent \(sent.count) of \(rig.video.clip?.moments.count ?? 0); times \(sent.map(\.seconds))")
        Self.report("turn1", one)
        let r1 = try #require(one.result)
        #expect(!one.hung)
        #expect(r1.momentTokens?.count == sent.count)
        let lowered = one.text.lowercased()
        let order = ["red", "green", "blue", "yellow"].compactMap { lowered.range(of: $0)?.lowerBound }
        #expect(order.count == 4 && order == order.sorted())
        let clip = try #require(rig.video.clip)
        let frame = ClipPolicy.frameTokens(width: 1280, height: 720, longestSide: ClipPolicy.plan(clip, width: 1280, height: 720, contextLength: rig.context, costs: rig.costs).longestSide, costs: rig.costs)
        print("LIVEMLXVIDEO estimate per frame \(frame), measured \(r1.momentTokens ?? [])")

        blocks.append(.assistantText(id: "a1", text: one.text, modelName: "m"))
        blocks.append(.user(id: "u2", text: "And what colour was it at the very start?", images: []))
        let (second, _) = await Self.params(rig, "v2", blocks: blocks)
        let two = try await LiveVideoTests.run(rig.client, second, limit: .seconds(240))
        Self.report("turn2", two)
        #expect(!two.hung)
        #expect(two.text.lowercased().contains("red"))
    }

    @Test func aPictureAndAVideoInOneMessage() async throws {
        let rig = try await Self.rig()
        defer { Task { await Self.finish(rig) } }
        let q = "The picture shows a shape: what colour is it? The video has scenes of different colours: name them in order. Answer in two short lines."
        let blocks: [ChatBlock] = [.user(id: "u1", text: q, images: [rig.picture, rig.video])]
        let (p, moments) = await Self.params(rig, "m1", blocks: blocks)
        let run = try await LiveVideoTests.run(rig.client, p, limit: .seconds(240))
        Self.report("mixed", run)
        let r = try #require(run.result)
        #expect(!run.hung)
        #expect(r.imageTokens?.count == 1)
        #expect(r.momentTokens?.count == (moments[rig.video.id] ?? []).count)
        let lowered = run.text.lowercased()
        #expect(lowered.contains("purple") || lowered.contains("violet"))
        let order = ["red", "green", "blue", "yellow"].compactMap { lowered.range(of: $0)?.lowerBound }
        #expect(order.count == 4 && order == order.sorted())
    }

    @Test func aVideoBeforeAPictureInLaterMessages() async throws {
        let rig = try await Self.rig()
        defer { Task { await Self.finish(rig) } }
        var blocks: [ChatBlock] = [.user(id: "u1", text: "Name the colours of the scenes in this video, in order, in one line.", images: [rig.video])]
        let (first, _) = await Self.params(rig, "o1", blocks: blocks)
        let one = try await LiveVideoTests.run(rig.client, first, limit: .seconds(240))
        Self.report("order-turn1", one)
        blocks.append(.assistantText(id: "a1", text: one.text, modelName: "m"))
        blocks.append(.user(id: "u2", text: "Now this picture: what colour is the shape in it?", images: [rig.picture]))
        let (second, moments) = await Self.params(rig, "o2", blocks: blocks)
        let two = try await LiveVideoTests.run(rig.client, second, limit: .seconds(240))
        Self.report("order-turn2 (video first, picture after)", two)
        let r = try #require(two.result)
        #expect(!two.hung)
        #expect(r.imageTokens?.count == 1)
        #expect(r.momentTokens?.count == (moments[rig.video.id] ?? []).count)
        let lowered = two.text.lowercased()
        #expect(lowered.contains("purple") || lowered.contains("violet"))
    }

    @Test func aCancelDuringThePrefillStopsQuickly() async throws {
        let rig = try await Self.rig(context: 16384)
        defer { Task { await Self.finish(rig) } }
        let blocks: [ChatBlock] = [.user(id: "u1", text: "Describe the video in detail.", images: [rig.video])]
        let (p, _) = await Self.params(rig, "c1", blocks: blocks, maxTokens: 400)
        let started = ContinuousClock.now
        let task = Task { () -> GenerateResult? in
            var result: GenerateResult?
            for try await event in await rig.client.generate(p) { if case .finished(let r) = event { result = r } }
            return result
        }
        try await Task.sleep(for: .milliseconds(150))
        await rig.client.cancel(requestID: p.requestID)
        let deadline = ContinuousClock.now
        let result = try await task.value
        print("LIVEMLXVIDEO cancel: stopped after \(started.duration(to: .now)) (cancel sent at 150 ms, took \(deadline.duration(to: .now))) stop=\(String(describing: result?.stopReason))")
        #expect(result?.stopReason == .cancelled)
        #expect(deadline.duration(to: .now) < .seconds(5))
    }
}
