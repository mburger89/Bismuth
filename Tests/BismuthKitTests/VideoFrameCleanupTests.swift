@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Frames are attachment files: the launch sweep, chat deletion and removing a draft's video all treat them as such.
@MainActor
@Suite struct VideoFrameCleanupTests {
    private func video(store: AttachmentStore, chat: UUID) throws -> ImageAttachment {
        let a = try store.saveFrame(Data("a".utf8), chatID: chat), b = try store.saveFrame(Data("b".utf8), chatID: chat)
        let clip = VideoClip(seconds: 2, start: 0, end: 2, sourcePath: "/gone/v.mov",
                             moments: [VideoMoment(seconds: 0, files: [a, b], startsScene: true)])
        return ImageAttachment(name: "v", file: a, pixelWidth: 1, pixelHeight: 1, byteCount: 2, clip: clip)
    }

    private func names(_ store: AttachmentStore, _ chat: UUID) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent(chat.uuidString).path)) ?? [])
    }

    @Test func sweepKeepsASavedChatsFramesAndDropsAnOrphans() async throws {
        try await withFixture { f in
            let store = f.app.attachmentStore
            let savedID = UUID(), orphanID = UUID()
            let saved = try video(store: store, chat: savedID)
            _ = try video(store: store, chat: orphanID)
            try await f.chats.save(ChatRecord(id: savedID, title: "Saved", createdAt: Date(), updatedAt: Date(),
                                              blocks: [StoredBlock(.user(id: "u", text: "hi", images: [saved]))]))
            await f.app.sweepOrphanAttachments(recentWindow: -1)
            #expect(names(store, savedID) == Set(saved.allFiles))
            #expect(names(store, orphanID).isEmpty)
        }
    }

    @Test func deletingTheChatTakesItsFrames() async throws {
        try await withFixture { f in
            let store = f.app.attachmentStore
            let chatID = UUID()
            let v = try video(store: store, chat: chatID)
            try await f.chats.save(ChatRecord(id: chatID, title: "T", createdAt: Date(), updatedAt: Date(),
                                              blocks: [StoredBlock(.user(id: "u", text: "hi", images: [v]))]))
            #expect(names(store, chatID).count == 2)
            await f.app.delete(chatID)
            #expect(names(store, chatID).isEmpty)
        }
    }

    @Test func removingAVideoFromADraftTakesItsFramesAndCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root)
        let chat = UUID()
        let v = try video(store: store, chat: chat)
        try Data("c".utf8).write(to: store.url(chatID: chat, file: v.clip!.moments[0].files[1] + ".model-640.png"))
        ComposerModel.discard(v, target: AttachmentTarget(chatID: chat, store: store, networkAllowed: { false }))
        for _ in 0..<100 where !names(store, chat).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(names(store, chat).isEmpty)
    }
}
