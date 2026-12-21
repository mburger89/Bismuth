import Testing
import Foundation
@testable import BismuthCore

/// A model told "in the work folder" often asks for `work/<name>`. The read-only file tools take that as `<name>` in the
/// work folder when nothing is at `work/<name>` and `<name>` is there.
@Suite struct WorkAliasTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workalias-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        for d in [home, data, work, home.appendingPathComponent(".ssh")] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(readable: [String] = []) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: readable, writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data)
    }

    func read(_ path: String, _ ctx: ToolContext) async throws -> ToolOutput {
        try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(path)]), context: ctx)
    }

    func list(_ path: String, _ ctx: ToolContext) async throws -> ToolOutput {
        try await ListDirectoryTool().run(ToolCall(id: "1", name: "list_directory", arguments: ["path": .string(path)]), context: ctx)
    }

    func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func workPrefixReadsTheFileInTheWorkFolder() async throws {
        defer { cleanup() }
        try write("hello", work.appendingPathComponent("a.txt"))
        let ctx = context()
        #expect(try await read("work/a.txt", ctx).text == "hello")
        #expect(try await read("WORK/a.txt", ctx).text == "hello")
        #expect(try await read("Work/./a.txt", ctx).text == "hello")
        #expect(try await read("work//a.txt", ctx).text == "hello")
        #expect(try await read("a.txt", ctx).text == "hello")
    }

    @Test func nestedRestIsUsed() async throws {
        defer { cleanup() }
        try write("deep", work.appendingPathComponent("sub/b.txt"))
        #expect(try await read("work/sub/b.txt", context()).text == "deep")
        #expect(try await list("work/sub", context()).text == "b.txt")
    }

    @Test func workAloneListsTheWorkFolder() async throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("a.txt"))
        for path in ["work", "work/", "Work", "WORK/"] {
            let out = try await list(path, context())
            #expect(!out.isError, "\(path)")
            #expect(out.text == "a.txt", "\(path)")
        }
    }

    @Test func missingRestStaysAnError() async throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("a.txt"))
        let out = try await read("work/nope.txt", context())
        #expect(out.isError)
        #expect(out.text == "No such file: work/nope.txt")
        #expect(try await list("work/nope", context()).text == "No such folder: work/nope")
    }

    @Test func aRealWorkFolderWins() async throws {
        defer { cleanup() }
        try write("outer", work.appendingPathComponent("a.txt"))
        try write("inner", work.appendingPathComponent("work/a.txt"))
        #expect(try await read("work/a.txt", context()).text == "inner")
        // A real work folder without the file: nothing is rewritten, the read fails as it always did.
        try write("only outer", work.appendingPathComponent("b.txt"))
        #expect(try await read("work/b.txt", context()).isError)
        #expect(try await list("work", context()).text == "a.txt")
    }

    @Test func aRealFileNamedWorkIsNotListedAsTheWorkFolder() async throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("work"))
        try write("y", work.appendingPathComponent("a.txt"))
        let out = try await list("work", context())
        #expect(out.isError)
        #expect(out.text == "No such folder: work")
    }

    @Test func dotDotNeverRewrites() async throws {
        defer { cleanup() }
        try write("secret", data.appendingPathComponent("settings.json"))
        try write("here", work.appendingPathComponent("a.txt"))
        let ctx = context(readable: [home.path])
        // `work/../../x` would be `../../x`; the rest must not climb, so the read fails as before.
        let up = try await read("work/../../settings.json", ctx)
        #expect(up.isError)
        #expect(up.text.hasPrefix("Not allowed:"))
        #expect(try await list("work/../..", ctx).isError)
    }

    @Test func symlinkOutOfTheWorkFolderIsNotFollowedByTheRewrite() async throws {
        defer { cleanup() }
        let outside = home.appendingPathComponent(".ssh")
        try write("key", outside.appendingPathComponent("id"))
        try FileManager.default.createSymbolicLink(at: work.appendingPathComponent("link"), withDestinationURL: outside)
        let ctx = context()
        // Without `work/` the link is refused (deny-list); with it the answer must be the same refusal, not a read.
        let plain = try await read("link/id", ctx)
        #expect(plain.isError)
        let aliased = try await read("work/link/id", ctx)
        #expect(aliased.isError)
        #expect(!aliased.text.contains("key"))
        let dir = try await list("work/link", ctx)
        #expect(dir.isError)
    }

    @Test func aliasedHomeAndAbsolutePathsAreLeftAlone() async throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("a.txt"))
        let ctx = context()
        // Only a relative path starting with `work` is touched.
        #expect(try await read("/work/a.txt", ctx).isError)
        #expect(try await read("~/work/a.txt", ctx).isError)
        #expect(try await read("workshop/a.txt", ctx).isError)
        // A `~` after `work/` is a file name, not the home folder.
        try write("tilde", work.appendingPathComponent("~/c.txt"))
        #expect(try await read("work/~/c.txt", ctx).text == "tilde")
    }

    @Test func repeatReadSeesOneFileForBothSpellings() throws {
        defer { cleanup() }
        try write("hello", work.appendingPathComponent("a.txt"))
        let ctx = context()
        func probe(_ path: String) -> RepeatRead.Key? {
            RepeatRead.probe(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(path)]), context: ctx)?.key
        }
        let plain = try #require(probe("a.txt"))
        #expect(probe("work/a.txt") == plain)
        #expect(probe("WORK/a.txt") == plain)
        #expect(probe("work/nope.txt") == nil)
    }
}
