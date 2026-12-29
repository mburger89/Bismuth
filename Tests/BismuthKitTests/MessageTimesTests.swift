@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct MessageTimesTests {
    private func file(_ f: AppFixture, _ id: UUID) -> URL {
        f.root.appendingPathComponent("chats/\(id.uuidString).json")
    }

    @Test func timesAreSavedRestoredAndCutBack() async throws {
        try await withFixture(script: ["tokens": ["<think>hm", "</think>", "Hello"], "delayMs": 1]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            await f.send("hi")
            let session = try #require(f.app.current)
            let user = try #require(session.log.blocks.first?.id)
            let reply = try #require(session.log.blocks.last?.id)
            #expect(Set(session.log.times.keys) == [user, reply])
            #expect(session.log.thinkingSeconds.count == 1)

            let saved = try await f.chats.load(session.id)
            #expect(Set((saved.times ?? [:]).keys) == [user, reply])
            #expect(saved.thinkingSeconds?.count == 1)

            let again = f.relaunch()
            await again.open(session.id)
            let restored = try #require(again.current)
            #expect(Set(restored.log.times.keys) == [user, reply])
            #expect(restored.log.thinkingSeconds == saved.thinkingSeconds)
            await again.shutdown()

            session.log.truncate(after: user)
            f.app.persist(session)
            await f.app.flushSaves()
            let cut = try await f.chats.load(session.id)
            #expect(Set((cut.times ?? [:]).keys) == [user])
            #expect(cut.thinkingSeconds == nil)
        }
    }

    @Test func openingAnOldChatLeavesItsFileAlone() async throws {
        try await withFixture { f in
            let id = UUID()
            let bytes = Data(#"{"blocks":[{"id":"u1","kind":"user","text":"a"},{"id":"t2","kind":"thinking","text":"b"}],"createdAt":"2026-01-01T00:00:00Z","id":"\#(id.uuidString)","title":"t","updatedAt":"2026-01-01T00:00:00Z","version":1}"#.utf8)
            try bytes.write(to: file(f, id))
            await f.app.open(id)
            let session = try #require(f.app.current)
            #expect(session.id == id)
            #expect(session.log.times.isEmpty && session.log.thinkingSeconds.isEmpty)
            await f.app.flushSaves()
            #expect(try Data(contentsOf: file(f, id)) == bytes)
        }
    }
}
