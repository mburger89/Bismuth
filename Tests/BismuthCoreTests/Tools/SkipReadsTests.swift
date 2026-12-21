import Foundation
import Testing
@testable import BismuthCore

/// `ReadCheck.skipText`: when a read-only file call is certain to fail, the text the tool itself would return (so no
/// question is asked); otherwise nil. A skip is only ever given for a definite "not there" or a refusal that holds
/// whether or not the file exists.
@Suite struct SkipReadsTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let notes: URL
    let outside: URL
    let store: AttachmentStore

    init() throws {
        // A real path: /var is a symlink to /private/var.
        root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("skipreads-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        notes = home.appendingPathComponent("notes")
        outside = home.appendingPathComponent("elsewhere")
        store = AttachmentStore(root: root.appendingPathComponent("Attachments"))
        for d in [home, data, work, notes, outside, home.appendingPathComponent(".ssh")] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(readable: [String]? = nil) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: readable ?? [notes.path], writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data,
                    images: ToolImages(canSee: true) { _, _ in throw CocoaError(.fileWriteUnknown) },
                    videos: ToolVideos(attached: [], store: store))
    }

    static let tools: [(name: String, missing: String)] = [
        ("read_file", "No such file: "), ("list_directory", "No such folder: "), ("watch_video", "No such file: "),
    ]

    func call(_ name: String, _ path: String) -> ToolCall {
        ToolCall(id: "1", name: name, arguments: ["path": .string(path)])
    }

    /// What the tool itself says for the same call.
    func said(_ name: String, _ path: String, _ ctx: ToolContext) async throws -> String {
        let tool: any BismuthTool = switch name {
        case "read_file": ReadFileTool()
        case "list_directory": ListDirectoryTool()
        default: WatchVideoTool()
        }
        return try await tool.run(call(name, path), context: ctx).text
    }

    func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: missing

    @Test(arguments: tools) func missingInTheWorkFolderIsSkipped(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let ctx = context()
        for path in ["image.png", "./image.png", work.appendingPathComponent("image.png").path, "sub/dir/image.png"] {
            let text = try #require(ReadCheck.skipText(call(tool.name, path), context: ctx), "\(path)")
            #expect(text == tool.missing + path)
            #expect(text == (try await said(tool.name, path, ctx)))
        }
    }

    @Test(arguments: tools) func missingInAReadableFolderIsSkipped(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let ctx = context()
        let path = notes.appendingPathComponent("nope.txt").path
        let text = try #require(ReadCheck.skipText(call(tool.name, path), context: ctx))
        #expect(text == tool.missing + path)
        #expect(text == (try await said(tool.name, path, ctx)))
        // With ~ too.
        let tilde = "~/notes/nope.txt"
        #expect(ReadCheck.skipText(call(tool.name, tilde), context: ctx) == tool.missing + tilde)
    }

    @Test(arguments: tools) func workAliasOfAMissingFileIsSkipped(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let ctx = context()
        let text = try #require(ReadCheck.skipText(call(tool.name, "work/x"), context: ctx))
        #expect(text == tool.missing + "work/x")
        #expect(text == (try await said(tool.name, "work/x", ctx)))
    }

    @Test(arguments: tools) func existingThingsAreNotSkipped(tool: (name: String, missing: String)) throws {
        defer { cleanup() }
        try write("hi", work.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(at: work.appendingPathComponent("folder"), withIntermediateDirectories: true)
        let ctx = context()
        #expect(ReadCheck.skipText(call(tool.name, "a.txt"), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, "work/a.txt"), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, "folder"), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, "."), context: ctx) == nil)
    }

    @Test(arguments: tools) func brokenSymlinkAsks(tool: (name: String, missing: String)) throws {
        defer { cleanup() }
        try FileManager.default.createSymbolicLink(at: work.appendingPathComponent("dangling"),
                                                   withDestinationURL: URL(fileURLWithPath: "/nonexistent-target-xyz"))
        #expect(ReadCheck.skipText(call(tool.name, "dangling"), context: context()) == nil)
    }

    @Test(arguments: tools) func unreadableParentAsksAndToolSaysCannotRead(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let locked = notes.appendingPathComponent("locked")
        try write("secret", locked.appendingPathComponent("f.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let ctx = context()
        for name in ["f.txt", "nope.txt", "deeper/nope.txt"] {
            let path = locked.appendingPathComponent(name).path
            #expect(ReadCheck.skipText(call(tool.name, path), context: ctx) == nil, "\(path)")
            let said = try await self.said(tool.name, path, ctx)
            #expect(!said.hasPrefix("No such"), "\(said)")
            #expect(said == (tool.name == "list_directory" ? "Cannot list \(path)." : "Cannot read \(path)."))
        }
    }

    @Test(arguments: tools) func pathUnderARegularFileIsMissing(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        try write("hi", work.appendingPathComponent("a.txt"))
        let ctx = context()
        let text = try #require(ReadCheck.skipText(call(tool.name, "a.txt/inner"), context: ctx))
        #expect(text == tool.missing + "a.txt/inner")
        #expect(text == (try await said(tool.name, "a.txt/inner", ctx)))
    }

    @Test func nulInAPathIsNeverMissing() throws {
        defer { cleanup() }
        try write("hi", work.appendingPathComponent("a"))
        #expect(ReadCheck.skipText(call("read_file", "a\u{0}b"), context: context()) == nil)
    }

    // MARK: refused

    @Test(arguments: tools) func refusedOutsideIsSkipped(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let ctx = context()
        for path in [outside.appendingPathComponent("x.txt").path, "/etc/hosts", "/nonexistent-zz/q"] {
            let text = try #require(ReadCheck.skipText(call(tool.name, path), context: ctx), "\(path)")
            #expect(text.hasPrefix("Not allowed: "))
            #expect(text == (try await said(tool.name, path, ctx)))
        }
    }

    @Test func aRefusedPathThatStartsInTheWorkFolderAsks() {
        defer { cleanup() }
        // Reached through `..` from the work folder: a link on the way could be what makes it refused, so it asks.
        #expect(ReadCheck.skipText(call("read_file", "../../../../../../etc/hosts"), context: context()) == nil)
    }

    @Test(arguments: tools) func refusedDenyListIsSkipped(tool: (name: String, missing: String)) async throws {
        defer { cleanup() }
        let ctx = context()
        let path = home.appendingPathComponent(".ssh/id_rsa").path
        let text = try #require(ReadCheck.skipText(call(tool.name, path), context: ctx))
        #expect(text == "Not allowed: \(path) is in a protected location.")
        #expect(text == (try await said(tool.name, path, ctx)))
    }

    @Test(arguments: tools) func symlinkInAReadableFolderPointingOutsideAsks(tool: (name: String, missing: String)) throws {
        defer { cleanup() }
        try write("x", outside.appendingPathComponent("real.txt"))
        try FileManager.default.createSymbolicLink(at: notes.appendingPathComponent("link"), withDestinationURL: outside)
        let ctx = context()
        // Whether or not the target exists, the answer must not say anything about it.
        #expect(ReadCheck.skipText(call(tool.name, notes.appendingPathComponent("link/real.txt").path), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, notes.appendingPathComponent("link/missing.txt").path), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, "~/notes/link/missing.txt"), context: ctx) == nil)
        // `..` after a symlink: the checked path and the one the disk follows differ, and the file is there on the disk's.
        try write("x", home.appendingPathComponent("dd"))
        #expect(ReadCheck.skipText(call(tool.name, notes.appendingPathComponent("link/../dd").path), context: ctx) == nil)
    }

    @Test(arguments: tools) func aSymlinkInTheWorkFolderPointingOutsideAsks(tool: (name: String, missing: String)) throws {
        defer { cleanup() }
        try FileManager.default.createSymbolicLink(at: work.appendingPathComponent("link"), withDestinationURL: outside)
        let ctx = context()
        #expect(ReadCheck.skipText(call(tool.name, "link/missing.txt"), context: ctx) == nil)
        #expect(ReadCheck.skipText(call(tool.name, "link/../../x"), context: ctx) == nil)
    }

    @Test(arguments: tools) func sameFolderThroughAnAliasAsks(tool: (name: String, missing: String)) throws {
        defer { cleanup() }
        // /tmp is /private/tmp: a readable folder given by one name and reached by the other.
        let name = "skipreads-alias-\(UUID().uuidString)"
        let real = URL(fileURLWithPath: "/private/tmp/\(name)")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: real) }
        let ctx = context(readable: [real.path])
        // The file is missing inside a folder that is readable: this is the missing case, not a refusal.
        #expect(ReadCheck.skipText(call(tool.name, "/tmp/\(name)/nope.txt"), context: ctx) == tool.missing + "/tmp/\(name)/nope.txt")
        // And the folder given as /tmp/... while the scope is the /tmp alias, reached by the real name: still not refused.
        let ctx2 = context(readable: ["/tmp/\(name)"])
        #expect(ReadCheck.skipText(call(tool.name, "/private/tmp/\(name)/nope.txt"), context: ctx2) == tool.missing + "/private/tmp/\(name)/nope.txt")
        // A refusal beside it (not under the readable folder) is certain.
        #expect(ReadCheck.skipText(call(tool.name, "/tmp/\(name)-other/x"), context: ctx)?.hasPrefix("Not allowed") == true)
    }

    // MARK: arguments

    @Test func otherCallsAndBadArgumentsAreNeverSkipped() {
        defer { cleanup() }
        let ctx = context()
        #expect(ReadCheck.skipText(call("run_shell", "nope"), context: ctx) == nil)
        #expect(ReadCheck.skipText(ToolCall(id: "1", name: "read_file", arguments: [:]), context: ctx) == nil)
        #expect(ReadCheck.skipText(ToolCall(id: "1", name: "read_file", arguments: ["path": .number(3)]), context: ctx) == nil)
        // The tool answers a bad offset or time before it looks at the path.
        #expect(ReadCheck.skipText(ToolCall(id: "1", name: "read_file",
                                            arguments: ["path": .string("nope"), "offset": .string("abc")]), context: ctx) == nil)
        #expect(ReadCheck.skipText(ToolCall(id: "1", name: "watch_video",
                                            arguments: ["path": .string("nope.mov"), "start": .string("x")]), context: ctx) == nil)
        #expect(ReadCheck.skipText(ToolCall(id: "1", name: "watch_video", arguments: ["path": .string("  ")]), context: ctx) == nil)
    }

    @Test func watchVideoWithoutVideosOrWithAnAttachedNameIsNotSkipped() {
        defer { cleanup() }
        var ctx = context()
        let attached = AttachedVideo(name: "clip.mov", seconds: 3, width: 10, height: 10, sourcePath: nil)
        ctx.videos = ToolVideos(attached: [attached], store: store)
        #expect(ReadCheck.skipText(call("watch_video", "clip.mov"), context: ctx) == nil)
        ctx.videos = nil
        #expect(ReadCheck.skipText(call("watch_video", "nope.mov"), context: ctx) == nil)
    }
}
