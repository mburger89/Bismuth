@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Which frames of a video a send resolves, and what stays when some files are gone.
@MainActor
@Suite struct ResolveClipsTests {
    private func makeClip(store: AttachmentStore, chat: UUID, moments: Int) throws -> ImageAttachment {
        let jpeg = ComposerImageTests.png(width: 320, height: 180)
        var list: [VideoMoment] = []
        for i in 0..<moments {
            let a = try store.save(jpeg, ext: "png", chatID: chat), b = try store.save(jpeg, ext: "png", chatID: chat)
            list.append(VideoMoment(seconds: Double(i) * 2, files: [a, b], startsScene: i == 0))
        }
        let clip = VideoClip(seconds: Double(moments) * 2, start: 0, end: Double(moments) * 2, sourcePath: "/gone/v.mov", moments: list)
        return ImageAttachment(name: "v", file: list[0].files[0], pixelWidth: 1920, pixelHeight: 1080, byteCount: 1, clip: clip)
    }

    @Test func partlyGoneFramesSendTheMomentsThatRemain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let store = AttachmentStore(root: root)
        let video = try makeClip(store: store, chat: chat, moments: 4)
        let clip = try #require(video.clip)
        // Moment 1 loses both frames, moment 2 only its second.
        for f in clip.moments[1].files { try FileManager.default.removeItem(at: store.url(chatID: chat, file: f)) }
        try FileManager.default.removeItem(at: store.url(chatID: chat, file: clip.moments[2].files[1]))
        let costs = ImageCosts(tokenPixels: 32, mergesVideoFrames: true)
        let blocks: [ChatBlock] = [.user(id: "u1", text: "", images: [video])]
        let (moments, estimates) = await ChatSession.resolveClips(blocks: blocks, length: 32_768, chatID: chat, costs: costs, attachments: store)
        let found = try #require(moments[video.id])
        #expect(found.map(\.seconds) == [0, 4, 6])
        #expect(found[0].paths.count == 2 && found[1].paths.count == 1)
        #expect(estimates[found[0].paths[0]] == 448)
    }

    @Test func noFramesLeftMeansNoMoments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let store = AttachmentStore(root: root)
        let video = try makeClip(store: store, chat: chat, moments: 2)
        try store.deleteAll(chatID: chat)
        let (moments, _) = await ChatSession.resolveClips(blocks: [.user(id: "u1", text: "", images: [video])], length: 32_768, chatID: chat,
                                                          costs: ImageCosts(), attachments: store)
        #expect(moments.isEmpty)
    }

    @Test func scaledCopiesAreMadePerFileAndSide() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let store = AttachmentStore(root: root)
        let png = ComposerImageTests.png(width: 896, height: 504)
        let file = try store.save(png, ext: "png", chatID: chat)
        let moments = (0..<8).map { VideoMoment(seconds: Double($0), files: [file], startsScene: $0 == 0) }
        let clip = VideoClip(seconds: 8, start: 0, end: 8, moments: moments)
        let video = ImageAttachment(name: "v", file: file, pixelWidth: 1920, pixelHeight: 1080, byteCount: 1, clip: clip)
        // 8,192 context: the plan takes 640 on the long side, so the frame is scaled once, to <file>.model-640.png.
        let (found, _) = await ChatSession.resolveClips(blocks: [.user(id: "u", text: "", images: [video])], length: 8_192, chatID: chat,
                                                        costs: ImageCosts(tokenPixels: 32, mergesVideoFrames: true), attachments: store)
        let paths = try #require(found[video.id]).flatMap(\.paths)
        #expect(paths.allSatisfy { $0.hasSuffix(file + ".model-640.png") })
        store.delete(video, chatID: chat)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(chat.uuidString).path)) ?? []).isEmpty)
    }

    @Test func threeVideosOfOneMessageSendWhatTheCheckPriced() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let store = AttachmentStore(root: root)
        let videos = try (0..<3).map { _ in try makeClip(store: store, chat: chat, moments: 32) }
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true)
        let (moments, estimates) = await ChatSession.resolveClips(blocks: [.user(id: "u", text: "", images: videos)], length: 8_192, chatID: chat,
                                                                  costs: costs, attachments: store)
        #expect(videos.allSatisfy { moments[$0.id]?.isEmpty == false })
        let sent = videos.reduce(0) { total, video in
            total + (moments[video.id] ?? []).reduce(0) { $0 + (estimates[$1.paths[0]] ?? 0) + ClipPolicy.timeTokens }
        }
        #expect(sent <= 8_192 / 2)
        #expect(sent == ImagePolicy.imageTokens(videos, contextLength: 8_192, minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true))
    }

    @Test func theRefusalNamesVideosOnlyWhenThereIsOne() throws {
        let picture = ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1)
        let video = ImageAttachment(name: "v", file: "f", pixelWidth: 10, pixelHeight: 10, byteCount: 1,
                                    clip: VideoClip(seconds: 1, start: 0, end: 1, moments: []))
        #expect(ChatSession.imagesTooBig(for: [picture]) == ChatSession.imagesTooBig)
        #expect(ChatSession.imagesTooBig(for: [picture, video]) == "These images or videos don't fit in this model's context. Remove some, or use a model with a longer context.")
    }

    /// A clip of eight 896 x 504 frames, which a plan at 640 scales to copies.
    private func bigClip(store: AttachmentStore, chat: UUID) throws -> ImageAttachment {
        let png = ComposerImageTests.png(width: 896, height: 504)
        let file = try store.save(png, ext: "png", chatID: chat)
        let moments = (0..<8).map { VideoMoment(seconds: Double($0), files: [file], startsScene: $0 == 0) }
        return ImageAttachment(name: "v", file: file, pixelWidth: 1920, pixelHeight: 1080, byteCount: 1,
                               clip: VideoClip(seconds: 8, start: 0, end: 8, moments: moments))
    }

    @Test func aVideoThatIsNotSentIsNotScaled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let store = AttachmentStore(root: root)
        let videos = try (0..<3).map { _ in try bigClip(store: store, chat: chat) }
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true)
        // 8,192 context: one video costs 1,840 tokens, so the newest two fit in half and the oldest does not.
        let blocks: [ChatBlock] = videos.enumerated().map { .user(id: "u\($0.offset)", text: "", images: [$0.element]) }
        let found = await ChatSession.resolveVideos(blocks: blocks, length: 8_192, chatID: chat, costs: costs, attachments: store)
        #expect(found.moments[videos[2].id] != nil && found.moments[videos[1].id] != nil && found.moments[videos[0].id] == nil)
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(chat.uuidString).path)) ?? [])
        func copies(_ video: ImageAttachment) -> Bool { names.contains { $0.hasPrefix(video.file + ".model") } }
        #expect(copies(videos[1]) && copies(videos[2]))
        #expect(!copies(videos[0]), "the oldest video is not sent, so none of its frames is scaled")
    }
}
