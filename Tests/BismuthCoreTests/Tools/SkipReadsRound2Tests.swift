import Foundation
import Testing
@testable import BismuthCore

/// Two cases where "not there" would not be true: the readable folder itself is gone (an unplugged drive), and the name
/// differs from a real file only in the kind of space (macOS writes U+202F before AM/PM).
@Suite struct SkipReadsRound2Tests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let notes: URL
    let outside: URL
    let store: AttachmentStore
    static let narrow = "\u{202F}"

    init() throws {
        root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("skipreads2-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        notes = home.appendingPathComponent("notes")
        outside = home.appendingPathComponent("elsewhere")
        store = AttachmentStore(root: root.appendingPathComponent("Attachments"))
        for d in [home, data, work, notes, outside] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(readable: [String]? = nil) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: readable ?? [notes.path], writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data,
                    images: ToolImages(canSee: false) { _, _ in throw CocoaError(.fileWriteUnknown) },
                    videos: ToolVideos(attached: [], store: store))
    }

    static let tools: [(name: String, missing: String, unreadable: String)] = [
        ("read_file", "No such file: ", "Cannot read "), ("list_directory", "No such folder: ", "Cannot list "),
        ("watch_video", "No such file: ", "Cannot read "),
    ]

    func call(_ name: String, _ path: String) -> ToolCall { ToolCall(id: "1", name: name, arguments: ["path": .string(path)]) }

    /// The real file a call's name is corrected to; nil when the name is used as typed or nothing matches.
    func corrected(_ call: ToolCall, context: ToolContext) -> String? {
        guard case .string(let path)? = call.arguments["path"],
              case .corrected(let url) = ReadCheck.verdict(path, subject: call.name == "list_directory" ? .folder : .file, context: context)
        else { return nil }
        return url.path
    }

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

    // MARK: the folder itself is gone

    @Test(arguments: tools) func anUnpluggedReadableFolderIsUnreadableNotMissing(tool: (name: String, missing: String, unreadable: String)) async throws {
        defer { cleanup() }
        let drive = root.appendingPathComponent("Volumes/Drive")   // never created
        let ctx = context(readable: [drive.path])
        for path in [drive.appendingPathComponent("a.txt").path, drive.appendingPathComponent("sub/b.txt").path, drive.path] {
            #expect(ReadCheck.skipText(call(tool.name, path), context: ctx) == nil, "\(path)")
            let said = try await self.said(tool.name, path, ctx)
            #expect(said == tool.unreadable + path + ".", "\(said)")
        }
    }

    @Test func nestedReadableFolders() throws {
        defer { cleanup() }
        let gone = notes.appendingPathComponent("gone")
        // Both there: missing is true.
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        let both = context(readable: [notes.path, gone.path])
        #expect(ReadCheck.skipText(call("read_file", gone.appendingPathComponent("x").path), context: both) != nil)
        // The inner one is gone (it was a mount point): the outer one does not make "missing" true for a path inside the inner.
        try FileManager.default.removeItem(at: gone)
        #expect(ReadCheck.skipText(call("read_file", gone.appendingPathComponent("x").path), context: both) == nil)
        // A path beside the inner one, in the outer one only, is still missing.
        #expect(ReadCheck.skipText(call("read_file", notes.appendingPathComponent("y").path), context: both) != nil)
        // Outer gone, inner gone: unreadable.
        let none = context(readable: [root.appendingPathComponent("v1").path, root.appendingPathComponent("v1/v2").path])
        #expect(ReadCheck.skipText(call("read_file", root.appendingPathComponent("v1/v2/z").path), context: none) == nil)
    }

    @Test func aWorkFolderThatWasNeverCreatedStillCountsAsMissing() throws {
        defer { cleanup() }
        try FileManager.default.removeItem(at: work)
        #expect(ReadCheck.skipText(call("read_file", "image.png"), context: context()) == "No such file: image.png")
    }

    // MARK: names with a special space

    func screenshot() -> String { "Screenshot 2026-11-20 at 9.53.46\(Self.narrow)PM.png" }

    @Test(arguments: tools) func aPlainSpaceFindsTheRealFile(tool: (name: String, missing: String, unreadable: String)) throws {
        defer { cleanup() }
        let real = work.appendingPathComponent(screenshot())
        try write("pic", real)
        try write("x", work.appendingPathComponent("other.txt"))
        let typed = "Screenshot 2026-11-20 at 9.53.46 PM.png"
        let ctx = context()
        // A question is asked (the file is there), never a "No such file".
        #expect(ReadCheck.skipText(call(tool.name, typed), context: ctx) == nil)
        #expect(ReadCheck.verdict(typed, subject: .file, context: ctx) == .corrected(real))
        #expect(corrected(call(tool.name, typed), context: ctx) == real.path)
        // And the other ways of typing it.
        #expect(corrected(call(tool.name, "work/" + typed), context: ctx) == real.path)
        #expect(corrected(call(tool.name, "./" + typed), context: ctx) == real.path)
        #expect(corrected(call(tool.name, real.path), context: ctx) == nil)   // exact: nothing to correct
    }

    @Test func theToolsOpenTheRealFile() async throws {
        defer { cleanup() }
        try write("pic text", work.appendingPathComponent(screenshot()))
        let typed = "Screenshot 2026-11-20 at 9.53.46 PM.png"
        #expect(try await said("read_file", typed, context()) == "pic text")
        try FileManager.default.createDirectory(at: work.appendingPathComponent("my\(Self.narrow)folder"), withIntermediateDirectories: true)
        try write("in", work.appendingPathComponent("my\(Self.narrow)folder/f.txt"))
        #expect(try await said("list_directory", "my folder", context()) == "f.txt")
    }

    @Test func otherSpaceKindsAndFormsMatch() throws {
        defer { cleanup() }
        let ctx = context()
        // No-break space, thin space, ideographic space; and a decomposed é against a composed one.
        for (index, space) in ["\u{00A0}", "\u{2009}", "\u{3000}"].enumerated() {
            let real = work.appendingPathComponent("t\(index) a\(space)b.txt")
            try write("x", real)
            #expect(ReadCheck.verdict("t\(index) a b.txt", subject: .file, context: ctx) == .corrected(real))
        }
        let decomposed = work.appendingPathComponent("caf\u{0065}\u{0301}\(Self.narrow)au lait.txt")
        try write("x", decomposed)
        let typed = "caf\u{00E9} au lait.txt"
        guard case .corrected(let url) = ReadCheck.verdict(typed, subject: .file, context: ctx) else {
            Issue.record("not corrected"); return
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: tools) func twoNamesThatDifferOnlyInSpaceAreNotGuessed(tool: (name: String, missing: String, unreadable: String)) throws {
        defer { cleanup() }
        try write("a", work.appendingPathComponent("at 9\(Self.narrow)PM.png"))
        try write("b", work.appendingPathComponent("at 9\u{00A0}PM.png"))
        let ctx = context()
        // Several matches: as before, nothing there under that name.
        #expect(ReadCheck.skipText(call(tool.name, "at 9 PM.png"), context: ctx) == tool.missing + "at 9 PM.png")
        #expect(corrected(call(tool.name, "at 9 PM.png"), context: ctx) == nil)
    }

    @Test func anExistingExactNameIsNeverReplacedByANearOne() throws {
        defer { cleanup() }
        let exact = work.appendingPathComponent("a b.txt")
        try write("exact", exact)
        try write("near", work.appendingPathComponent("a\(Self.narrow)b.txt"))
        let ctx = context()
        #expect(ReadCheck.verdict("a b.txt", subject: .file, context: ctx) == .go(exact))
        #expect(corrected(call("read_file", "a b.txt"), context: ctx) == nil)
    }

    @Test func onlyTheLastPartIsMatched() throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("my\(Self.narrow)dir/f.txt"))
        #expect(ReadCheck.skipText(call("read_file", "my dir/f.txt"), context: context()) == "No such file: my dir/f.txt")
    }

    @Test func nothingNearIsStillMissing() throws {
        defer { cleanup() }
        try write("x", work.appendingPathComponent("other.png"))
        #expect(ReadCheck.skipText(call("read_file", "image.png"), context: context()) == "No such file: image.png")
    }

    @Test func aNearNameInAReadableFolderIsFound() throws {
        defer { cleanup() }
        let real = notes.appendingPathComponent(screenshot())
        try write("x", real)
        let typed = notes.appendingPathComponent("Screenshot 2026-11-20 at 9.53.46 PM.png").path
        #expect(ReadCheck.verdict(typed, subject: .file, context: context()) == .corrected(real))
    }

    @Test(arguments: tools) func aSpecialSpaceLinkPointingOutsideIsNotFollowed(tool: (name: String, missing: String, unreadable: String)) throws {
        defer { cleanup() }
        try write("secret", outside.appendingPathComponent("real.txt"))
        let link = work.appendingPathComponent("x\(Self.narrow)y")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent("real.txt"))
        let ctx = context()
        // Neither said to be missing (a thing is there) nor used: asked, and the tool says it cannot read.
        #expect(ReadCheck.skipText(call(tool.name, "x y"), context: ctx) == nil)
        let verdict = ReadCheck.verdict("x y", subject: .file, context: ctx)
        #expect(verdict.url == nil)
        #expect(verdict.failure == "Cannot read x y.")
        #expect(corrected(call(tool.name, "x y"), context: ctx) == nil)
    }

    @Test func aFolderThatCannotBeListedIsUnreadable() throws {
        defer { cleanup() }
        let dir = notes.appendingPathComponent("noread")
        try write("x", dir.appendingPathComponent("f.txt"))
        // Search but no read permission: the lookup of a missing name says "not there", the listing fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let path = dir.appendingPathComponent("nope.txt").path
        #expect(ReadCheck.skipText(call("read_file", path), context: context()) == nil)
        #expect(ReadCheck.verdict(path, subject: .file, context: context()) == .unreadable("Cannot read \(path)."))
    }

    // MARK: watch_video names

    @Test func anAttachedVideoNameMatchesAcrossSpaceKinds() {
        defer { cleanup() }
        let real = "Screen Recording 2026-11-20 at 9.53.46\(Self.narrow)PM.mov"
        let one = AttachedVideo(name: real, seconds: 3, width: 10, height: 10, sourcePath: nil)
        let typed = call("watch_video", "Screen Recording 2026-11-20 at 9.53.46 PM.mov")
        #expect(WatchVideoTool.attachedVideo(for: typed, in: [one]) == one)
        // Exact first.
        let exact = AttachedVideo(name: "Screen Recording 2026-11-20 at 9.53.46 PM.mov", seconds: 4, width: 10, height: 10, sourcePath: nil)
        #expect(WatchVideoTool.attachedVideo(for: typed, in: [one, exact]) == exact)
        // Two different near names: none.
        let other = AttachedVideo(name: "Screen Recording 2026-11-20 at 9.53.46\u{00A0}PM.mov", seconds: 5, width: 10, height: 10, sourcePath: nil)
        #expect(WatchVideoTool.attachedVideo(for: typed, in: [one, other]) == nil)
        // The newest of one name still wins.
        let newer = AttachedVideo(name: real, seconds: 9, width: 10, height: 10, sourcePath: nil)
        #expect(WatchVideoTool.attachedVideo(for: typed, in: [one, newer]) == newer)
        // A path is never a name.
        #expect(WatchVideoTool.attachedVideo(for: call("watch_video", "sub/Screen Recording 2026-11-20 at 9.53.46 PM.mov"), in: [one]) == nil)
    }
}
