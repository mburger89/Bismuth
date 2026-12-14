import Foundation
import Testing
@testable import BismuthCore

@Suite struct RepeatReadTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("repeatread-\(UUID().uuidString)")

    private func context(home: URL) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: [home.path], writable: [], network: false, shell: false),
                    home: home, workDirectory: home.appendingPathComponent("work"), dataDirectory: home.appendingPathComponent("data"))
    }

    private func call(_ args: [String: JSONValue], name: String = "read_file") -> ToolCall {
        ToolCall(id: "c", name: name, arguments: args)
    }

    @Test func noteTextIsExact() {
        #expect(RepeatRead.note(step: 7) == "[Bismuth: you already read this file at step 7, and it hasn't changed.]")
    }

    @Test func noteLengthIsFoundOnlyAtTheStart() {
        let note = RepeatRead.note(step: 12)
        #expect(RepeatRead.noteLength(in: note + "\nbody") == note.count + 1)
        #expect(RepeatRead.noteLength(in: "body " + note) == 0)
        #expect(RepeatRead.noteLength(in: "[Bismuth: you already read this file at step x, and it hasn't changed.]\nbody") == 0)
        #expect(RepeatRead.noteLength(in: "") == 0)
    }

    @Test func wholeFileIsAReadFromTheTopWithNoMoreLinesNote() {
        #expect(RepeatRead.isWholeFile(result: "one\ntwo\n", offset: 1))
        #expect(RepeatRead.isWholeFile(result: "Binary file, 12 bytes. Not shown.", offset: 1))
        #expect(!RepeatRead.isWholeFile(result: "one\ntwo\n", offset: 2))
        #expect(!RepeatRead.isWholeFile(result: "one\n[… 2 more lines. Call read_file with offset 2.]", offset: 1))
        #expect(!RepeatRead.isWholeFile(result: "a cut li[… more lines. Call read_file with offset 9.]", offset: 1))
        // A line cut at the result budget means part of the file wasn't returned.
        #expect(!RepeatRead.isWholeFile(result: "short\n" + String(repeating: "x", count: 40) + "[line cut at 4000 characters]\nend", offset: 1))
        // Text that merely mentions the note mid-file doesn't count.
        #expect(RepeatRead.isWholeFile(result: "[… 2 more lines. Call read_file with offset 2.]\nlast line", offset: 1))
    }

    @Test func factCharsLeaveTheNoteOut() {
        let body = String(repeating: "w", count: 5_000)
        let block = ChatBlock.tool(id: "k1", record: ToolBlockRecord(
            call: call(["path": .string("/n/a.txt")]), status: .done, result: RepeatRead.note(step: 1) + "\n" + body))
        #expect(TaskFacts.facts(from: [block], covering: nil).first?.chars == 5_000)
    }

    @Test func probeKeysOnPathAndRangeAndStampsTheFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("a.txt")
        try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        let ctx = context(home: root)
        let first = try #require(RepeatRead.probe(call(["path": .string(file.path)]), context: ctx))
        #expect(first.stamp.size == 8)
        // The same read spelled another way is the same key; another range is not.
        let again = try #require(RepeatRead.probe(call(["path": .string(file.path), "offset": .number(1)]), context: ctx))
        #expect(again.key == first.key && again.stamp == first.stamp)
        let paged = try #require(RepeatRead.probe(call(["path": .string(file.path), "offset": .string("2")]), context: ctx))
        #expect(paged.key != first.key)
        let limited = try #require(RepeatRead.probe(call(["path": .string(file.path), "limit": .number(1)]), context: ctx))
        #expect(limited.key != first.key)
        // A changed file has a new stamp.
        try "one\ntwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(RepeatRead.probe(call(["path": .string(file.path)]), context: ctx)?.stamp != first.stamp)
        // Other tools, a missing file and a path outside the scopes give nothing.
        #expect(RepeatRead.probe(call(["path": .string(file.path)], name: "list_directory"), context: ctx) == nil)
        #expect(RepeatRead.probe(call(["path": .string(root.appendingPathComponent("none.txt").path)]), context: ctx) == nil)
        #expect(RepeatRead.probe(call(["path": .string("/etc/hosts")]), context: ctx) == nil)
    }
}
