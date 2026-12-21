import Foundation
import Testing
@testable import BismuthCore

@Suite struct VideoIntakeTests {
    private func store() throws -> (AttachmentStore, URL) {
        let dir = try TestClip.tempDir()
        return (AttachmentStore(root: dir.appendingPathComponent("Attachments")), dir)
    }

    private func files(_ store: AttachmentStore, _ chat: UUID) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent(chat.uuidString).path)) ?? []
    }

    @Test func ingestKeepsFramesAsAttachmentFiles() async throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.mp4")
        try await TestClip.write(TestClip.fourScenes, to: url)
        let chat = UUID()
        let a = try await VideoIntake.ingest(url, name: "a.mp4", chatID: chat, store: store, readsText: false)
        let clip = try #require(a.clip)
        #expect(a.file == clip.moments[0].files[0])
        #expect(clip.sourcePath == url.path)
        #expect(clip.start == 0 && abs(clip.end - 12) < 0.5)
        #expect(Set(files(store, chat)) == Set(clip.frameFiles))
        #expect(a.pixelWidth == 320 && a.pixelHeight == 180)
        #expect(clip.pixelWidth == 320 && clip.pixelHeight == 180)
        #expect(store.imageCount(chatID: chat) == 0)   // frames are not pictures
        store.delete(a, chatID: chat)
        #expect(files(store, chat).isEmpty)
    }

    @Test func deletingAnAttachmentTakesFramesAndScaledCopies() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = UUID()
        let f1 = try store.saveFrame(Data([1]), chatID: chat), f2 = try store.saveFrame(Data([2]), chatID: chat)
        let keep = try store.saveFrame(Data([3]), chatID: chat)
        let copy = store.url(chatID: chat, file: f2 + ".model-640.png")
        try Data([9]).write(to: copy)
        let clip = VideoClip(seconds: 1, start: 0, end: 1, moments: [VideoMoment(seconds: 0, files: [f1, f2], startsScene: true)])
        let a = ImageAttachment(name: "v", file: f1, pixelWidth: 1, pixelHeight: 1, byteCount: 1, clip: clip)
        store.delete(a, chatID: chat)
        #expect(files(store, chat) == [keep])
        try store.deleteAll(chatID: chat)
        #expect(files(store, chat).isEmpty)
    }

    @Test func aFileWithNoPictureFailsAndLeavesNothing() async throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("x.mp4")
        try Data(repeating: 0, count: 100).write(to: url)
        let chat = UUID()
        await #expect(throws: VideoError.self) { _ = try await VideoIntake.ingest(url, name: "x", chatID: chat, store: store, readsText: false) }
        #expect(files(store, chat).isEmpty)
    }

    @Test func textMomentsPreferSceneStartsAndStopAtSixteen() {
        let moments = (0..<32).map { VideoMoment(seconds: Double($0), files: ["f"], startsScene: [3, 10, 20].contains($0)) }
        let chosen = VideoIntake.textMomentIndices(moments)
        #expect(chosen.count == 16)
        #expect([3, 10, 20].allSatisfy(chosen.contains))
        #expect(chosen == chosen.sorted())
    }
}
