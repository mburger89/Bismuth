@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Hidden pictures: saved with the chat, started by the new-chat setting, fixed per chat at its first run.
@MainActor
@Suite struct ToolPictureHideTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let folder: URL
        var session: ChatSession { f.app.current! }
        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }
        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func call(_ path: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": "read_file", "arguments": ["path": path]])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    private func rig(reads: Int = 1) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-hide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0..<reads { try ComposerImageTests.png(width: 40 + i, height: 30).write(to: folder.appendingPathComponent("p\(i).png")) }
        let replies = try (0..<reads).map { [try call(folder.appendingPathComponent("p\($0).png").path)] } + [["Done."]]
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "canSeeImages": true],
                               tools: ToolRegistry(tools: [ReadFileTool()]))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            f.app.current?.permissionLevel = .fullAccess
            return Rig(f: f, folder: folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @Test func hideIsSavedWithTheChat() async throws {
        let r = try await rig()
        defer { await r.finish() }
        await r.f.send("look")
        let id = try #require(r.session.log.blocks.compactMap { b -> String? in if case .tool(let i, _) = b { i } else { nil } }.first)
        r.session.setPictureHidden(id, hidden: true)
        await r.f.app.flushSaves()
        let saved = try await r.f.chats.load(r.session.id)
        let block = try #require(saved.blocks.compactMap { $0.chatBlock }.compactMap { b -> ToolBlockRecord? in if case .tool(_, let rec) = b { rec } else { nil } }.first)
        #expect(block.pictureHidden == true)
        r.session.setPictureHidden(id, hidden: false)
        await r.f.app.flushSaves()
        let shown = try await r.f.chats.load(r.session.id)
        let again = try #require(shown.blocks.compactMap { $0.chatBlock }.compactMap { b -> ToolBlockRecord? in if case .tool(_, let rec) = b { rec } else { nil } }.first)
        #expect(again.pictureHidden == nil)
    }

    @Test func settingOnHidesPicturesInNewChat() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.send("look")
        #expect(r.records.first?.snapshotFile != nil)
        #expect(r.records.first?.pictureHidden == true)
        #expect(r.records.first?.hasModelImage == true)
        let saved = try await r.f.chats.load(r.session.id)
        #expect(saved.hidesToolPictures == true)
    }

    @Test func settingOffShowsThem() async throws {
        let r = try await rig()
        defer { await r.finish() }
        await r.f.send("look")
        #expect(r.records.first?.snapshotFile != nil)
        #expect(r.records.first?.pictureHidden == nil)
        #expect(try await r.f.chats.load(r.session.id).hidesToolPictures == nil)
    }

    @Test func settingChangeDoesNotAffectStartedChatOffThenOn() async throws {
        let r = try await rig(reads: 2)
        defer { await r.finish() }
        await r.f.send("one")
        #expect(r.records.first?.pictureHidden == nil)
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.send("two")
        #expect(r.records.count == 2)
        #expect(r.records.allSatisfy { $0.pictureHidden == nil })
        #expect(r.session.toolPicturesStartHidden == false)
    }

    @Test func settingChangeDoesNotAffectStartedChatOnThenOff() async throws {
        let r = try await rig(reads: 2)
        defer { await r.finish() }
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.send("one")
        r.f.app.setHideToolPicturesInNewChats(false)
        await r.f.send("two")
        #expect(r.records.count == 2)
        #expect(r.records.allSatisfy { $0.pictureHidden == true })
    }

    /// Opens the saved chat again (the window moves to a new chat first) and returns its session.
    private func reopen(_ r: Rig) async throws -> ChatSession {
        let id = r.session.id
        r.f.app.newChat()
        await r.f.app.open(id)
        return try #require(r.f.app.current.flatMap { $0.id == id ? $0 : nil })
    }

    @Test func reopenedChatKeepsItsChoice() async throws {
        let r = try await rig(reads: 2)
        defer { await r.finish() }
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.send("one")
        r.f.app.setHideToolPicturesInNewChats(false)
        let reopened = try await reopen(r)
        #expect(reopened.toolPicturesStartHidden == true)
        reopened.permissionLevel = .fullAccess
        await r.f.send("two")
        #expect(r.records.count == 2)
        #expect(r.records[1].snapshotFile != nil)
        #expect(r.records[1].pictureHidden == true)
    }

    @Test func olderChatFileStartsShown() async throws {
        let r = try await rig(reads: 2)
        defer { await r.finish() }
        await r.f.send("one")
        // Rewrite the saved file as an older build left it: no hidesToolPictures key.
        var record = try await r.f.chats.load(r.session.id)
        record.hidesToolPictures = nil
        try await r.f.chats.save(record)
        r.f.app.setHideToolPicturesInNewChats(true)
        let reopened = try await reopen(r)
        #expect(reopened.toolPicturesStartHidden == false)
        for rec in r.records { #expect(rec.pictureHidden == nil) }
        reopened.permissionLevel = .fullAccess
        await r.f.send("two")
        #expect(r.records.count == 2)
        #expect(r.records[1].snapshotFile != nil)
        #expect(r.records.allSatisfy { $0.pictureHidden == nil })
    }

    @Test func appModelSettingIsWrittenToTheSettingsFile() async throws {
        let r = try await rig()
        defer { await r.finish() }
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.app.flushSaves()
        #expect(await r.f.settings.hideToolPicturesInNewChats == true)
        let fresh = SettingsStore(file: r.f.root.appendingPathComponent("settings.json"))
        #expect(await fresh.hideToolPicturesInNewChats == true)
    }

    @Test func hidingDoesNotChangeWhatTheModelGets() async throws {
        let r = try await rig()
        defer { await r.finish() }
        await r.f.send("look")
        let id = try #require(r.session.log.blocks.compactMap { b -> String? in if case .tool(let i, _) = b { i } else { nil } }.first)
        let before = ChatLog.toolContent(try #require(r.records.first))
        let revision = r.session.log.toolRevision
        r.session.setPictureHidden(id, hidden: true)
        #expect(ChatLog.toolContent(try #require(r.records.first)) == before)
        #expect(r.records.first?.hasModelImage == true)
        #expect(r.session.log.toolRevision == revision)
    }
}
