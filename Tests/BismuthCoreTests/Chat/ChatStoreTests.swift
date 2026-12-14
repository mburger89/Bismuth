import Foundation
import Testing
@testable import BismuthCore

@Suite struct ChatStoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-chat-\(UUID().uuidString)")
    }

    private func record(_ text: String, at seconds: TimeInterval = 0, reply: String = "ok") -> ChatRecord {
        ChatRecord(createdAt: Date(timeIntervalSince1970: seconds), blocks: [
            .user(id: "u1", text: text), .thinking(id: "t2", text: "secret thought"),
            .assistant(id: "a3", text: reply, modelName: "m"),
            .notice(id: "n4", kind: .error, text: "oops")])
    }

    @Test func saveThenLoadRoundTrips() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        var rec = record("hello", at: 1_700_000_000)
        rec.modelID = "model-x"
        try await store.save(rec)
        #expect(try await store.load(rec.id) == rec)
    }

    @Test func listIsNewestFirst() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let old = record("old", at: 100), new = record("new", at: 200)
        try await store.save(old)
        try await store.save(new)
        #expect(await store.list().map(\.id) == [new.id, old.id])
    }

    @Test func searchMatchesBodyText() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let rec = record("hello", reply: "the quick brown fox")
        try await store.save(rec)
        try await store.save(record("other"))
        #expect(await store.search("brown fox").map(\.id) == [rec.id])
        #expect(await store.search("secret thought").isEmpty)
    }

    @Test func searchIsCaseInsensitive() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let rec = record("Hello World")
        try await store.save(rec)
        #expect(await store.search("hELLO wor").count == 1)
    }

    @Test func deleteRemovesFromListAndSearch() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let rec = record("findme")
        try await store.save(rec)
        try await store.delete(rec.id)
        #expect(await store.list().isEmpty)
        #expect(await store.search("findme").isEmpty)
        var threw = false
        do { _ = try await store.load(rec.id) } catch { threw = true }
        #expect(threw)
    }

    @Test func indexIsBuiltFromFilesAtInit() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = record("persisted words")
        try await ChatStore(directory: dir).save(rec)
        let reopened = ChatStore(directory: dir)
        #expect(await reopened.search("persisted").map(\.id) == [rec.id])
    }

    @Test func corruptFileIsSkippedNotFatal() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = record("good")
        try await ChatStore(directory: dir).save(rec)
        try Data("not json {".utf8).write(to: dir.appendingPathComponent("garbage.json"))
        let store = ChatStore(directory: dir)
        #expect(await store.list().map(\.id) == [rec.id])
    }

    @Test func unknownBlockKindIsSkipped() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","title":"t","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
         "blocks":[{"kind":"user","id":"u1","text":"hi"},{"kind":"hologram","id":"x","text":"future","payload":1}]}
        """
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(id.uuidString).json"))
        let loaded = try await ChatStore(directory: dir).load(id)
        #expect(loaded.blocks == [.user(id: "u1", text: "hi")])
    }

    private func writeRaw(_ dir: URL, id: UUID, blocks: String) throws -> URL {
        let json = """
        {"id":"\(id.uuidString)","title":"t","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
         "blocks":[\(blocks)]}
        """
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id.uuidString).json")
        try Data(json.utf8).write(to: url)
        return url
    }

    @Test func unknownBlockSurvivesResave() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: """
            {"kind":"user","id":"u1","text":"hi"},{"kind":"hologram","id":"x","payload":{"n":[1,2.5,null,true]}},
            {"kind":"assistant","id":"a2","text":"yo","modelName":"m"}
            """)
        let store = ChatStore(directory: dir)
        let loaded = try await store.load(id)
        #expect(loaded.blocks.count == 2)
        try await store.save(loaded)
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(raw.contains("hologram") && raw.contains("payload"))
        // Order is preserved: the unknown block sits between the two known ones.
        let again = try await ChatStore(directory: dir).load(id)
        #expect(again == loaded)
        let userAt = try #require(raw.range(of: "\"u1\""))
        let holoAt = try #require(raw.range(of: "hologram"))
        let asstAt = try #require(raw.range(of: "\"a2\""))
        #expect(userAt.lowerBound < holoAt.lowerBound && holoAt.lowerBound < asstAt.lowerBound)
    }

    @Test func unknownBlockSurvivesSaveOfRebuiltRecord() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: #"{"kind":"user","id":"u1","text":"hi"},{"kind":"hologram","id":"x"}"#)
        let store = ChatStore(directory: dir)
        var rebuilt = try await store.load(id)
        rebuilt.unknownBlocks = []
        try await store.save(rebuilt)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("hologram"))
    }

    @Test func knownBlockWithBadFieldMakesRecordUnloadableButFileUntouched() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: #"{"kind":"user","id":"u1","text":"hi"},{"kind":"user","id":"u2"}"#)
        let before = try Data(contentsOf: url)
        let store = ChatStore(directory: dir)
        #expect(await store.list().isEmpty)
        var threw = false
        do { _ = try await store.load(id) } catch { threw = true }
        #expect(threw)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func saveOverUnloadableFileSetsItAside() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: #"{"kind":"user","id":"u1"}"#)
        let before = try Data(contentsOf: url)
        let store = ChatStore(directory: dir)
        let fresh = ChatRecord(id: id, createdAt: Date(timeIntervalSince1970: 100), blocks: [.user(id: "n1", text: "new")])
        try await store.save(fresh)
        #expect(try await store.load(id) == fresh)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(names.first { $0.contains(".json.corrupt-") })
        #expect(try Data(contentsOf: dir.appendingPathComponent(aside)) == before)
    }

    @Test func unknownBlockFollowsItsAnchorAcrossRerun() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: """
            {"kind":"user","id":"u1","text":"q"},{"kind":"hologram","id":"x","text":"h"},
            {"kind":"assistant","id":"a2","text":"r","modelName":"m"}
            """)
        let store = ChatStore(directory: dir)
        var rebuilt = try await store.load(id)
        rebuilt.unknownBlocks = []
        // A new known block now precedes u1, so the unknown block's old index (1) would be wrong.
        rebuilt.blocks = [.notice(id: "n0", kind: .info, text: "new"), .user(id: "u1", text: "q"),
                          .assistant(id: "a2", text: "r", modelName: "m")]
        try await store.save(rebuilt)
        let raw = try String(contentsOf: url, encoding: .utf8)
        let userAt = try #require(raw.range(of: "\"u1\""))
        let holoAt = try #require(raw.range(of: "hologram"))
        let asstAt = try #require(raw.range(of: "\"a2\""))
        #expect(userAt.lowerBound < holoAt.lowerBound && holoAt.lowerBound < asstAt.lowerBound)
    }

    @Test func saveRefusedWhenUnloadableFileCannotBeSetAside() async throws {
        let dir = tempDir()
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: #"{"kind":"user","id":"u1"}"#)
        let before = try Data(contentsOf: url)
        let store = ChatStore(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        var threw = false
        do { try await store.save(ChatRecord(id: id, blocks: [.user(id: "n1", text: "new")])) } catch { threw = true }
        #expect(threw)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func truncationDropsUnknownBlocksWithRemovedAnchor() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let url = try writeRaw(dir, id: id, blocks: """
            {"kind":"user","id":"u1","text":"q"},{"kind":"keepme","id":"k"},
            {"kind":"assistant","id":"a2","text":"r","modelName":"m"},{"kind":"dropme","id":"d"}
            """)
        let store = ChatStore(directory: dir)
        var rebuilt = try await store.load(id)
        rebuilt.unknownBlocks = []
        rebuilt.blocks = [.user(id: "u1", text: "q")]
        try await store.save(rebuilt)
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(raw.contains("keepme") && !raw.contains("dropme"))
    }

    @Test func sameSecondOrderIsStable() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let records = (0..<6).map { _ in record("same", at: 500) }
        for r in records { try await store.save(r) }
        let expected = records.map(\.id).sorted { $0.uuidString < $1.uuidString }
        #expect(await store.list().map(\.id) == expected)
        #expect(await ChatStore(directory: dir).list().map(\.id) == expected)
    }

    @Test func fractionalSecondsRoundTripAndOldFilesStillLoad() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let a = ChatRecord(createdAt: Date(timeIntervalSince1970: 1000.25), updatedAt: Date(timeIntervalSince1970: 1000.25))
        let b = ChatRecord(createdAt: Date(timeIntervalSince1970: 1000.75), updatedAt: Date(timeIntervalSince1970: 1000.75))
        try await store.save(a)
        try await store.save(b)
        #expect(await store.list().map(\.id) == [b.id, a.id])
        #expect(try await store.load(a.id).updatedAt == a.updatedAt)
        let old = UUID()
        _ = try writeRaw(dir, id: old, blocks: "")
        #expect(try await store.load(old).createdAt == Date(timeIntervalSince1970: 1_767_225_600))
    }

    @Test func searchIsCaseInsensitiveForNonASCII() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let lower = record("Naïve approach"), upper = record("NAÏVE APPROACH")
        try await store.save(lower)
        try await store.save(upper)
        #expect(Set(await store.search("NAÏVE").map(\.id)) == [lower.id, upper.id])
        #expect(Set(await store.search("naïve").map(\.id)) == [lower.id, upper.id])
    }

    @Test func titleFromFirstUserMessage() {
        #expect(ChatRecord.title(fromFirstUserMessage: nil) == "New Chat")
        #expect(ChatRecord.title(fromFirstUserMessage: "  \n ") == "New Chat")
        #expect(ChatRecord.title(fromFirstUserMessage: "line one\nline two") == "line one line two")
        #expect(ChatRecord.title(fromFirstUserMessage: String(repeating: "a", count: 100)).count == 60)
        #expect(ChatRecord(blocks: []).title == "New Chat")
        let shot = ImageAttachment(name: "Error dialog.png", file: "f.png", pixelWidth: 1, pixelHeight: 1, byteCount: 1)
        #expect(ChatRecord(blocks: [.user(id: "u", text: "", images: [shot])]).title == "Error dialog.png")
        #expect(ChatRecord(blocks: [.user(id: "u", text: "why?", images: [shot])]).title == "why?")
        #expect(ChatRecord(blocks: [.assistant(id: "a", text: "x", modelName: "m"), .user(id: "u", text: "Q")]).title == "Q")
    }

    @Test func storedBlockMirrorsChatBlock() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .assistantText(id: "a2", text: "b", modelName: "m"),
                                   .thinking(id: "t3", text: "c"), .notice(id: "n4", kind: .info, text: "d")]
        #expect(blocks.map { StoredBlock($0).chatBlock } == blocks)
    }

    @Test func fileCarriesAVersionAndMissingVersionReadsAsOne() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let rec = record("hello")
        try await store.save(rec)
        let url = dir.appendingPathComponent("\(rec.id.uuidString).json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["version"] as? Int == 1)
        json["version"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(try await ChatStore(directory: dir).load(rec.id).version == 1)
    }

    @Test func unknownKeysSurviveAResaveByThisBuild() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let rec = record("hello")
        try await store.save(rec)
        let url = dir.appendingPathComponent("\(rec.id.uuidString).json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["version"] = 2
        json["pinned"] = true
        json["tags"] = ["a", "b"]
        var blocks = try #require(json["blocks"] as? [[String: Any]])
        blocks[2]["tokens"] = 42
        blocks[2]["meta"] = ["k": "v"]
        json["blocks"] = blocks
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        // A relaunch loads it, the live app rebuilds a plain record and saves it.
        let reopened = ChatStore(directory: dir)
        var rebuilt = ChatRecord(id: rec.id, createdAt: rec.createdAt, updatedAt: Date(), blocks: rec.blocks)
        rebuilt.blocks[2] = .assistant(id: "a3", text: "edited", modelName: "m")
        try await reopened.save(rebuilt)
        let after = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(after["pinned"] as? Bool == true)
        #expect(after["tags"] as? [String] == ["a", "b"])
        #expect(after["version"] as? Int == 2)
        let afterBlocks = try #require(after["blocks"] as? [[String: Any]])
        #expect(afterBlocks[2]["tokens"] as? Int == 42)
        #expect((afterBlocks[2]["meta"] as? [String: String]) == ["k": "v"])
        #expect(afterBlocks[2]["text"] as? String == "edited")
    }

    @Test func unreadableFilesAreCountedAndKept() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        try await store.save(record("fine"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).json"))
        try Data("{".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).json"))
        let reopened = ChatStore(directory: dir)
        #expect(await reopened.unreadableCount == 2)
        #expect(await reopened.list().count == 1)
        #expect(await store.unreadableCount == 0)
    }
}
