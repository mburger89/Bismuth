import AVFoundation
@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A local Qwen3.5 9B GGUF with its projector follows a generated four-scene video: the clip goes through the real
/// `VideoIntake`, the app's own planning (`ChatSession.resolveClips`, `ChatLog.wireMessages`) and the real engine process.
/// Gated by `BISMUTH_LIVE=1`; skipped unless the model and projector are on disk (`BISMUTH_TEST_VIDEO_MODEL` and
/// `BISMUTH_TEST_VIDEO_PROJECTOR` name them). Every wait has a limit, and a reply that does not end is reported.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveVideoTests {
    nonisolated static var model: String { ProcessInfo.processInfo.environment["BISMUTH_TEST_VIDEO_MODEL"] ?? "" }
    nonisolated static var projector: String { ProcessInfo.processInfo.environment["BISMUTH_TEST_VIDEO_PROJECTOR"] ?? "" }
    nonisolated static var present: Bool { !model.isEmpty && !projector.isEmpty && FileManager.default.fileExists(atPath: model) && FileManager.default.fileExists(atPath: projector) }

    static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/bismuth-engine")
    }

    /// Solid-colour scenes of `seconds` each, written with AVAssetWriter.
    /// `nonisolated`: the encode and the pixel fill run on the cooperative pool, never on the main actor other tests share.
    nonisolated static func writeClip(_ colours: [(UInt8, UInt8, UInt8)], seconds: Int, width: Int, height: Int, to url: URL) async throws {
        let fps = 10
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                          kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let total = colours.count * seconds * fps
        for frame in 0..<total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let rgb = colours[frame / (seconds * fps)]
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            let pixel: UInt32 = UInt32(rgb.2) | UInt32(rgb.1) << 8 | UInt32(rgb.0) << 16 | 0xFF << 24
            for y in 0..<height {
                (base + y * stride).withMemoryRebound(to: UInt32.self, capacity: width) { row in
                    row.update(repeating: pixel, count: width)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(total), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// Runs a generation with a time limit; a reply that does not end by then is cancelled and reported as hung.
    static func run(_ client: EngineClient, _ params: GenerateParams, limit: Duration) async throws
        -> (text: String, result: GenerateResult?, hung: Bool) {
        let box = Box()
        let task = Task {
            for try await event in await client.generate(params) {
                switch event {
                case .text(let piece): await box.add(piece)
                case .finished(let r): await box.finish(r)
                }
            }
        }
        let started = ContinuousClock.now
        while !task.isCancelled, started.duration(to: .now) < limit {
            if await box.result != nil { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        let hung = await box.result == nil
        if hung { await client.cancel(requestID: params.requestID) }
        let grace = ContinuousClock.now
        while await box.result == nil, grace.duration(to: .now) < .seconds(20) { try await Task.sleep(for: .milliseconds(200)) }
        task.cancel()
        return (await box.text, await box.result, hung)
    }

    actor Box {
        var text = ""
        var result: GenerateResult?
        func add(_ piece: String) { text += piece }
        func finish(_ r: GenerateResult) { result = r }
    }

    @Test(.enabled(if: LiveVideoTests.present)) func fourSceneVideoIsFollowedAndTheFollowUpReusesTheCache() async throws {
        let env = ProcessInfo.processInfo.environment
        let context = Int(env["BISMUTH_TEST_VIDEO_CONTEXT"] ?? "") ?? 8192
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-livevideo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("scenes.mp4")
        try await Self.writeClip([(220, 30, 30), (30, 200, 40), (30, 40, 220), (230, 220, 30)], seconds: 3, width: 1280, height: 720, to: source)

        let chat = UUID()
        let store = AttachmentStore(root: root.appendingPathComponent("attachments"))
        let video = try await VideoIntake.ingest(source, name: "scenes.mp4", chatID: chat, store: store)
        let clip = try #require(video.clip)

        let client = EngineClient(executable: Self.engineURL(), environment: ["BISMUTH_ENGINE_DEBUG": "1"])
        defer { Task { await client.stop() } }
        _ = try await client.start()
        let loaded = try await client.load(LoadParams(path: Self.model, contextLength: context, kvCache: .f16, gpuLayers: -1,
                                                      projectorPath: Self.projector))
        #expect(loaded.canSeeImages)
        #expect(loaded.mergesVideoFrames == true)
        let costs = ImageCosts(minimum: loaded.imageMinTokens ?? 0, tokenPixels: loaded.imageTokenPixels ?? 32, mergesVideoFrames: loaded.mergesVideoFrames)

        func params(_ id: String, blocks: [ChatBlock], withCard: Bool = true) async -> (GenerateParams, [WireMoment]) {
            let (moments, estimates) = await ChatSession.resolveClips(blocks: blocks, length: context, chatID: chat, costs: costs,
                                                                        attachments: store)
            var priced = costs
            priced.estimated = estimates
            let send = ImageSendContext(canSee: true, contextLength: context, path: { _ in nil }, costs: priced,
                                        clipMoments: { moments[$0] })
            let wire = ChatLog(blocks: blocks).wireMessages(systemPrompt: "", images: send)
            let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 300)
            // The task card the app appends on each step; a hybrid model's engine checkpoints before it, which is what lets a
            // follow-up reuse a prompt that has pictures or video in it.
            let card = withCard ? "[Task card \u{2014} kept by Bismuth for this chat. Not a message from the user.]\nGoal: say what happens in the video\n[End of task card]" : nil
            return (GenerateParams(requestID: id, messages: wire, sampling: sampling, thinking: false, taskCard: card), moments[video.id] ?? [])
        }

        var blocks: [ChatBlock] = [.user(id: "u1", text: "What colour is the screen in this video? Name every colour in order, with the time it appears.", images: [video])]
        let (first, sent) = await params("v1", blocks: blocks)
        let one = try await Self.run(client, first, limit: .seconds(240))
        let hungOne = one.hung
        print("LIVEVIDEO context \(context) moments sent \(sent.count) of \(clip.moments.count); times \(sent.map(\.seconds))")
        print("LIVEVIDEO turn1 hung=\(hungOne) text=\(one.text.debugDescription)")
        let r1 = try #require(one.result)
        print("LIVEVIDEO turn1 promptTokens=\(r1.promptTokens) ttft=\(Int(r1.timeToFirstTokenMs))ms cached=\(r1.cachedPromptTokens ?? -1) momentTokens=\(r1.momentTokens ?? []) imageTokens=\(r1.imageTokens ?? []) stop=\(r1.stopReason)")
        #expect(!hungOne)
        #expect(r1.momentTokens?.count == sent.count)  // one chunk per moment: neighbours of different moments did not merge
        let lowered = one.text.lowercased()
        let order = ["red", "green", "blue", "yellow"].compactMap { lowered.range(of: $0)?.lowerBound }
        #expect(order.count == 4 && order == order.sorted())

        blocks.append(.assistantText(id: "a1", text: one.text, modelName: "m"))
        blocks.append(.user(id: "u2", text: "And what colour was it at the very start?", images: []))
        let (second, _) = await params("v2", blocks: blocks)
        let two = try await Self.run(client, second, limit: .seconds(240))
        let hungTwo = two.hung
        let r2 = try #require(two.result)
        print("LIVEVIDEO turn2 hung=\(hungTwo) text=\(two.text.debugDescription)")
        print("LIVEVIDEO turn2 promptTokens=\(r2.promptTokens) ttft=\(Int(r2.timeToFirstTokenMs))ms cached=\(r2.cachedPromptTokens ?? -1) momentTokens=\(r2.momentTokens ?? [])")
        #expect(!hungTwo)
        // `cachedPromptTokens` counts positions, and a video chunk takes fewer positions than tokens (M-RoPE), so it is
        // compared with the positions the engine reports for the prompt, not with `promptTokens`.
        let lines = await client.helperStderrTail.split(separator: "\n").filter { $0.contains("prefix reuse") || $0.contains("checkpoint") || $0.contains("media chunk") }
        print("LIVEVIDEO engine lines:\n" + lines.joined(separator: "\n"))
        #expect((r2.cachedPromptTokens ?? 0) > 0)
        let frame = ClipPolicy.frameTokens(width: 1280, height: 720, longestSide: ClipPolicy.plan(clip, width: 1280, height: 720, contextLength: context, costs: costs).longestSide, costs: costs)
        print("LIVEVIDEO estimate per frame \(frame), measured \(r1.momentTokens ?? [])")
    }
}
