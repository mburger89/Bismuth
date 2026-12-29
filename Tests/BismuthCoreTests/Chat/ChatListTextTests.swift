import Foundation
import Testing
@testable import BismuthCore

/// What the chat store keeps and reports for the list: times in the file, previews and search matches.
@Suite struct ChatListTextTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-list-\(UUID().uuidString)")
    }

    private func withStore(_ blocks: [StoredBlock], title: String = "Title",
                           _ body: (ChatStore) async throws -> Void) async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        try await store.save(ChatRecord(title: title, blocks: blocks))
        try await body(store)
    }

    private func reply(_ text: String) -> StoredBlock { .assistant(id: "a2", text: text, modelName: "m") }

    private func preview(_ blocks: [StoredBlock]) async throws -> String {
        var found = ""
        try await withStore(blocks) { found = await $0.list()[0].preview }
        return found
    }

    private func match(_ query: String, in text: String) async throws -> (text: String, marked: String)? {
        var found: SearchMatch?
        try await withStore([reply(text)]) { found = await $0.search(query).first?.match }
        return found.map { match in
            (match.text, String(Array(match.text)[match.range]))
        }
    }

    // MARK: - Times

    @Test func timesAndDurationsSurviveSaveAndLoad() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var record = ChatRecord(blocks: [.user(id: "u1", text: "a"), .thinking(id: "t2", text: "b")])
        record.times = ["u1": Date(timeIntervalSince1970: 1_500.25)]
        record.thinkingSeconds = ["t2": 4.5]
        try await ChatStore(directory: dir).save(record)
        let loaded = try await ChatStore(directory: dir).load(record.id)
        #expect(loaded.times == record.times)
        #expect(loaded.thinkingSeconds == record.thinkingSeconds)
        #expect(loaded.extraFields.isEmpty)
        #expect(loaded.version == ChatRecord.currentVersion)
    }

    @Test func emptyTimesAreLeftOutOfTheFile() throws {
        var record = ChatRecord(blocks: [.user(id: "u1", text: "a")])
        let plain = try ChatDates.encoder().encode(record)
        record.times = [:]
        record.thinkingSeconds = [:]
        #expect(try ChatDates.encoder().encode(record) == plain)
    }

    @Test func anOldFileLoadsWithoutTimes() throws {
        let json = #"{"id":"\#(UUID().uuidString)","title":"t","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z","version":1,"blocks":[{"kind":"user","id":"u1","text":"a"}]}"#
        let record = try ChatDates.decoder().decode(ChatRecord.self, from: Data(json.utf8))
        #expect(record.times == nil && record.thinkingSeconds == nil)
    }

    // MARK: - Preview

    @Test func previewIsTheLastLineWithoutMarks() async throws {
        let text = "## Heading\nFirst part.\n\n- **They** meet at `14:24`, see [the _table_](http://x.y)\n"
        #expect(try await preview([.user(id: "u1", text: "q"), reply(text)]) == "They meet at 14:24, see the table")
    }

    @Test func previewKeepsMarksThatAreText() async throws {
        #expect(try await preview([reply("2 * 3 in my_file_name, *.swift and ~5")]) == "2 * 3 in my_file_name, *.swift and ~5")
        #expect(try await preview([reply("> call `__init__` now")]) == "call __init__ now")
    }

    @Test func previewIsAtMostOneLineOf120() async throws {
        let found = try await preview([.user(id: "u1", text: String(repeating: "word\t ", count: 100))])
        #expect(found.count == 120)
        #expect(found.hasSuffix("…"))
        #expect(!found.contains("  ") && !found.contains("\t"))
    }

    @Test(arguments: [("```swift\nlet a = 1\n```", "Code"), ("~~~\nx\n~~~\n", "Code"), ("```\nunclosed", "Code"),
                      ("![a cat](cat.png)", "Picture"), ("| a | b |\n|---|---|\n| 1 | 2 |", "Table")])
    func previewNamesAReplyWithoutProse(text: String, word: String) async throws {
        #expect(try await preview([.user(id: "u1", text: "q"), reply(text)]) == word)
    }

    @Test func previewSkipsCodeAfterProse() async throws {
        #expect(try await preview([reply("Run this:\n```\nls\n```")]) == "Run this:")
    }

    @Test func previewOfAPictureMessageAndOfAReplyInProgress() async throws {
        let picture = ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 1, pixelHeight: 1, byteCount: 1)
        #expect(try await preview([.user(id: "u1", text: "", images: [picture])]) == "Picture")
        #expect(try await preview([.user(id: "u1", text: "question"), reply("\n\n"),
                                   .thinking(id: "t3", text: "no"), .notice(id: "n4", kind: .info, text: "Stopped.")]) == "question")
        #expect(try await preview([]) == "")
    }

    // MARK: - Search

    @Test func matchInAShortTextIsTheWholeText() async throws {
        let found = try #require(try await match("LEASE", in: "The second Lease\nruns longer"))
        #expect(found.text == "The second Lease runs longer")
        #expect(found.marked == "Lease")
    }

    @Test func matchNearTheStartIsCutAtTheEnd() async throws {
        let found = try #require(try await match("needle", in: "A Needle " + String(repeating: "and hay ", count: 40)))
        #expect(found.text.hasPrefix("A Needle and"))
        #expect(found.text.hasSuffix("…") && found.text.count <= 90)
        #expect(found.marked == "Needle")
    }

    @Test func matchNearTheEndIsCutAtTheStart() async throws {
        let found = try #require(try await match("needle", in: String(repeating: "and hay ", count: 40) + "one NEEDLE."))
        #expect(found.text.hasPrefix("…"))
        #expect(found.text.hasSuffix("hay one NEEDLE."))
        #expect(found.marked == "NEEDLE")
    }

    @Test(arguments: [("über", "Über"), ("é", "é"), ("🙂 ok", "🙂 OK"), ("istanbul", "Istanbul"), ("zz", "ZZ")])
    func matchMarksExactlyTheMatch(query: String, shown: String) async throws {
        let filler = String(repeating: "İ👨‍👩‍👧à ", count: 20)
        let found = try #require(try await match(query, in: "\(filler)\(shown) \(filler)"))
        #expect(found.marked == shown)
        #expect(found.text.hasPrefix("…") && found.text.hasSuffix("…"))
    }

    @Test func matchInsideACharacterMarksTheWholeCharacter() async throws {
        #expect(try await match("e", in: "xx e\u{301} yy") == nil)
        #expect(try await match("\u{e9}", in: "a e\u{301} b")?.marked == "\u{e9}")
    }

    @Test(arguments: [("ß", "Die Straße ist lang", "ß"), ("ß", "Er isst Spaß", "ß"), ("groß", "Gross und groß", "groß"),
                      ("ﬁ", "fine ﬁle", "ﬁ"), ("über", "İİ ÜBER alles", "ÜBER"), ("i\u{307}s", "nach İstanbul", "İs"),
                      ("né", "İ ne\u{301}e", "né"), ("k", "300 \u{212A} warm", "\u{212A}"), ("cafe", "cafe\u{301} and Cafe", "Cafe"),
                      ("1", "1\u{FE0F}\u{20E3} then 1", "1")])
    func matchMarksTheLettersThatWereFound(query: String, text: String, marked: String) async throws {
        #expect(try await match(query, in: text)?.marked == marked)
    }

    /// Which messages a search finds is what a comparison of lowercased text finds.
    @Test(arguments: [("e", "e\u{301}"), ("cafe", "a cafe\u{301}"), ("cafe", "a café"), ("1", "1\u{FE0F}\u{20E3}"),
                      ("k", "\u{212A}"), ("ok", "O\u{212A}"), ("k", "né"), ("i", "İ"), ("istanbul", "İstanbul"),
                      ("ß", "STRASSE"), ("ss", "Straße"), ("fi", "ﬁle"), ("é", "e\u{301}"), ("a", "A"), ("👩", "👨‍👩‍👧")])
    func findsWhatLowercasedTextContains(query: String, text: String) {
        let expected = text.lowercased().contains(query.lowercased())
        #expect((TextNeedle(query).firstRange(in: text) != nil) == expected)
    }

    @Test(arguments: [("これは**重要**です。", "これは重要です。"), ("**重要**です", "重要です"), ("Use **H**ello", "Use Hello"),
                      ("a ~~gone~~text and *it*s", "a gonetext and its"), ("2 * 3 * 4, *.swift and *.txt, ~5 or ~10",
                                                                        "2 * 3 * 4, *.swift and *.txt, ~5 or ~10")])
    func previewDropsMarksThatTouchLetters(text: String, shown: String) async throws {
        #expect(try await preview([reply(text)]) == shown)
    }

    @Test func aFenceClosesOnlyOnOneAsLong() async throws {
        #expect(try await preview([reply("Like this:\n````md\n```\ncode\n```\n````")]) == "Like this:")
    }

    @Test func aMatchInTheTitleAloneHasNoWords() async throws {
        try await withStore([reply("other")], title: "Leases") { store in
            let found = await store.search("lease")
            #expect(found.count == 1 && found[0].match == nil)
            #expect(await store.search("")[0].match == nil)
            #expect(await store.list()[0].match == nil)
        }
    }

    @Test func theNewestMatchingMessageIsShown() async throws {
        try await withStore([.user(id: "u1", text: "old lease"), reply("new lease")]) { store in
            #expect(await store.search("lease")[0].match?.text == "new lease")
        }
    }
}
