import Testing
import Foundation
@testable import BismuthCore

@Suite struct FileToolsTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let notes: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("filetools-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        notes = home.appendingPathComponent("notes")
        for d in [home, data, work, notes, home.appendingPathComponent(".ssh")] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(readable: [String]? = nil, budget: Int = 1_000) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: budget,
                    scopes: Scopes(readable: readable ?? [notes.path], writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data)
    }

    func read(_ args: [String: JSONValue], _ ctx: ToolContext) async throws -> ToolOutput {
        try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: args), context: ctx)
    }

    @Test func readsInsideReadable() async throws {
        defer { cleanup() }
        try "hello\nworld\n".write(to: notes.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let out = try await read(["path": .string(notes.path + "/a.txt")], context())
        #expect(!out.isError)
        #expect(out.text == "hello\nworld\n")
    }

    @Test func refusesOutsideReadable() async throws {
        defer { cleanup() }
        try "x".write(to: home.appendingPathComponent("o.txt"), atomically: true, encoding: .utf8)
        let out = try await read(["path": .string(home.path + "/o.txt")], context())
        #expect(out.isError)
        #expect(out.text.hasPrefix("Not allowed:"))
        // A sibling that merely shares a name prefix is outside too.
        try FileManager.default.createDirectory(at: home.appendingPathComponent("notes2"), withIntermediateDirectories: true)
        try "x".write(to: home.appendingPathComponent("notes2/o.txt"), atomically: true, encoding: .utf8)
        #expect(try await read(["path": .string(home.path + "/notes2/o.txt")], context()).isError)
    }

    @Test func refusesDenyListEvenUnderHome() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        try "d".write(to: data.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let ctx = context(readable: [home.path])
        let a = try await read(["path": .string(home.path + "/.ssh/id")], ctx)
        #expect(a.isError)
        #expect(a.text.contains("protected location"))
        #expect(try await read(["path": .string(data.path + "/settings.json")], ctx).isError)
    }

    @Test func workFolderIsReadable() async throws {
        defer { cleanup() }
        try "w".write(to: work.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let ctx = context(readable: [home.path])
        #expect(try await read(["path": .string("f.txt")], ctx).text == "w")
    }

    @Test func refusesSymlinkEscape() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: notes.appendingPathComponent("k"),
                                                   withDestinationURL: home.appendingPathComponent(".ssh/id"))
        #expect(try await read(["path": .string(notes.path + "/k")], context(readable: [home.path])).isError)
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "o".write(to: outside.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: notes.appendingPathComponent("d"), withDestinationURL: outside)
        #expect(try await read(["path": .string(notes.path + "/d/f")], context()).isError)
    }

    @Test func missingPathIsAnError() async throws {
        defer { cleanup() }
        #expect(try await read([:], context()).isError)
    }

    @Test func hugeOffsetIsErrorNotCrash() async throws {
        defer { cleanup() }
        try "a\nb\n".write(to: notes.appendingPathComponent("h.txt"), atomically: true, encoding: .utf8)
        let path = JSONValue.string(notes.path + "/h.txt")
        for bad: JSONValue in [.number(1e20), .string("1e20"), .number(.infinity), .number(2.5), .string("abc")] {
            let o = try await read(["path": path, "offset": bad], context())
            #expect(o.isError, "offset \(bad)")
            let l = try await read(["path": path, "limit": bad], context())
            #expect(l.isError, "limit \(bad)")
        }
        #expect(try await read(["path": path, "offset": .string("2")], context()).text.hasPrefix("b"))
    }

    @Test func offsetAndLimit() async throws {
        defer { cleanup() }
        let text = (1...10).map { "line\($0)" }.joined(separator: "\n") + "\n"
        try text.write(to: notes.appendingPathComponent("l.txt"), atomically: true, encoding: .utf8)
        let out = try await read(["path": .string(notes.path + "/l.txt"), "offset": .number(3), "limit": .number(2)],
                                 context())
        #expect(out.text.hasPrefix("line3\nline4\n"))
        #expect(out.text.contains("[… 6 more lines. Call read_file with offset 5.]"))
        #expect(!out.text.contains("line5\n"))
    }

    @Test func cutAtBudgetSaysHowToContinue() async throws {
        defer { cleanup() }
        let text = (1...1000).map { "line number \($0)" }.joined(separator: "\n") + "\n"
        try text.write(to: notes.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)
        let out = try await read(["path": .string(notes.path + "/big.txt")], context(budget: 100))
        #expect(out.text.count < 400 + 100)
        #expect(out.text.contains("more lines. Call read_file with offset "))
        #expect(out.text.hasPrefix("line number 1\n"))
    }

    @Test func binaryIsNotShown() async throws {
        defer { cleanup() }
        try Data([0x41, 0, 0x42]).write(to: notes.appendingPathComponent("b.bin"))
        let out = try await read(["path": .string(notes.path + "/b.bin")], context())
        #expect(out.text == "Binary file, 3 bytes. Not shown.")
    }

    @Test func listsDirectorySorted() async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: notes.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "".write(to: notes.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "".write(to: notes.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let out = try await ListDirectoryTool().run(
            ToolCall(id: "1", name: "list_directory", arguments: ["path": .string(notes.path)]), context: context())
        #expect(out.text == "a.txt\nb.txt\nsub/")
        let bad = try await ListDirectoryTool().run(
            ToolCall(id: "1", name: "list_directory", arguments: ["path": .string(home.path)]), context: context())
        #expect(bad.isError)
    }

    @Test func refusesCaseVariantOfDenyList() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        try "d".write(to: data.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let ctx = context(readable: [home.path])
        for p in [home.path + "/.SSH/id", home.path + "/.Ssh/id", data.path + "/SETTINGS.json",
                  home.path + "/LIBRARY/application support/bismuth/settings.json"] {
            let out = try await read(["path": .string(p)], ctx)
            #expect(out.isError, "\(p)")
            #expect(out.text.contains("protected location"), "\(p)")
        }
    }

    @Test func refusesCaseVariantNonexistent() async throws {
        defer { cleanup() }
        let out = try await read(["path": .string(home.path + "/.SSH/nope")], context(readable: [home.path]))
        #expect(out.isError)
        #expect(out.text == "Not allowed: \(home.path)/.SSH/nope is in a protected location.", "\(out.text)")
    }

    @Test func refusesWorkEscapes() async throws {
        defer { cleanup() }
        try "d".write(to: data.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: work.appendingPathComponent("link"),
                                                   withDestinationURL: data.appendingPathComponent("settings.json"))
        let ctx = context(readable: [home.path])
        #expect(try await read(["path": .string("link")], ctx).isError)
        #expect(try await read(["path": .string(work.path + "/../../settings.json")], ctx).isError)
        #expect(try await read(["path": .string("../../settings.json")], ctx).isError)
    }

    @Test func hugeFileReadsOnlyTheWindow() async throws {
        defer { cleanup() }
        let url = notes.appendingPathComponent("huge.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        let block = Data((1...1000).map { "log line \($0) padding padding padding\n" }.joined().utf8)
        for _ in 0..<40 { try h.write(contentsOf: block) }   // about 1.7 MB, over 100x the 400 character budget
        try h.close()
        let out = try await read(["path": .string(url.path)], context(budget: 100))
        #expect(out.text.hasPrefix("log line 1 padding"))
        #expect(out.text.contains("more lines. Call read_file with offset "))
        #expect(out.text.count < 600)
        // Continue where the note says.
        let m = out.text.range(of: "offset ", options: .backwards)!
        let next = Int(out.text[m.upperBound...].prefix { $0.isNumber })!
        let again = try await read(["path": .string(url.path), "offset": .number(Double(next))], context(budget: 100))
        #expect(again.text.hasPrefix("log line \((next - 1) % 1000 + 1) padding"))
    }

    @Test func uncountedContinuationNote() async throws {
        defer { cleanup() }
        let url = notes.appendingPathComponent("vast.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        let block = Data(String(repeating: "0123456789abcdef\n", count: 64 * 1024).utf8)   // 1.1 MB
        for _ in 0..<10 { try h.write(contentsOf: block) }
        try h.close()
        let out = try await read(["path": .string(url.path)], context(budget: 100))
        #expect(out.text.contains("[… more lines. Call read_file with offset "))
    }

    @Test func longLineIsMarkedCut() async throws {
        defer { cleanup() }
        try (String(repeating: "x", count: 5_000) + "\nnext\n")
            .write(to: notes.appendingPathComponent("long.txt"), atomically: true, encoding: .utf8)
        let out = try await read(["path": .string(notes.path + "/long.txt")], context(budget: 100))
        #expect(out.text.contains("[line cut at 400 characters]"))
        #expect(out.text.count < 500)
    }
}
