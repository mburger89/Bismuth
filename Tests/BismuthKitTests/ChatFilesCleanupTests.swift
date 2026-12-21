@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A retry or an edit takes the files of the blocks it removes, and only those.
@MainActor
@Suite(.serialized) struct ChatFilesCleanupTests {
    private func start(_ f: AppFixture) async throws -> ChatSession {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        return try #require(f.app.current)
    }

    private func exists(_ f: AppFixture, _ chat: UUID, _ file: String) -> Bool {
        FileManager.default.fileExists(atPath: f.app.attachmentStore.url(chatID: chat, file: file).path)
    }

    private func image(_ f: AppFixture, chat: UUID) throws -> ImageAttachment {
        let file = try f.app.attachmentStore.save(Data([1, 2, 3]), ext: "png", chatID: chat)
        return ImageAttachment(name: "i.png", file: file, pixelWidth: 10, pixelHeight: 10, byteCount: 3)
    }

    private func firstUserID(_ session: ChatSession) -> String {
        session.log.blocks.compactMap { if case .user(let id, _, _) = $0 { id } else { nil } }.first ?? ""
    }

    @Test func anEditTakesTheFilesOfTheMessagesAfterItAndKeepsItsOwn() async throws {
        try await withFixture { f in
            let session = try await start(f)
            let first = try image(f, chat: session.id), second = try image(f, chat: session.id)
            #expect(session.send("one", images: [first]) == nil)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.send("two", images: [second]) == nil)
            #expect(await waitUntil { !session.isGenerating })
            session.edit(firstUserID(session), newText: "one, changed")
            #expect(await waitUntil { !exists(f, session.id, second.file) })
            #expect(exists(f, session.id, first.file), "the edited message keeps its attachment")
            #expect(await waitUntil { !session.isGenerating })
            #expect(exists(f, session.id, first.file))
        }
    }

    @Test func aQueuedOrDraftedPictureIsNotDeleted() async throws {
        try await withFixture { f in
            let session = try await start(f)
            session.ui.composer.host = session
            let first = try image(f, chat: session.id), second = try image(f, chat: session.id)
            #expect(session.send("one", images: [first]) == nil)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.send("two", images: [second]) == nil)
            #expect(await waitUntil { !session.isGenerating })
            // The same attachment sits in the composer (as after a pull back) when the edit takes its message out.
            session.ui.composer.attachments = [second]
            session.edit(firstUserID(session), newText: "one, changed")
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(200))
            #expect(exists(f, session.id, second.file))
        }
    }

    @Test func aRetryKeepsTheMessageItRepliesTo() async throws {
        try await withFixture { f in
            let session = try await start(f)
            let only = try image(f, chat: session.id)
            #expect(session.send("one", images: [only]) == nil)
            #expect(await waitUntil { !session.isGenerating })
            session.rerunLast()
            #expect(await waitUntil { !session.isGenerating })
            try await Task.sleep(for: .milliseconds(200))
            #expect(exists(f, session.id, only.file))
        }
    }

    @Test func deletingAChatStopsAnIntakeStillRunning() async throws {
        try await withFixture { f in
            let session = try await start(f)
            session.ui.composer.host = session
            session.ui.composer.attach(data: ComposerImageTests.png(width: 1_500, height: 1_500), typeHint: "png", name: "big.png")
            #expect(session.ui.composer.pending == 1)
            await f.app.delete(session.id)
            #expect(session.ui.composer.pending == 0)
            try await Task.sleep(for: .milliseconds(300))
            #expect(!FileManager.default.fileExists(atPath: f.app.attachmentStore.root.appendingPathComponent(session.id.uuidString).path),
                    "nothing is saved for a chat that is gone")
        }
    }
}
