import Foundation
import Testing
@testable import BismuthCore

/// `watch_video`: the arguments it takes, the paths it may open, the frames it keeps, and what `read_file` says about a video.
@Suite struct WatchVideoToolTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let notes: URL
    let outside: URL
    let store: AttachmentStore
    let chat = UUID()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("watchvideo-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        notes = home.appendingPathComponent("notes")
        outside = home.appendingPathComponent("elsewhere")
        store = AttachmentStore(root: root.appendingPathComponent("Attachments"))
        for d in [home, data, work, notes, outside] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(attached: [AttachedVideo] = [], videos: Bool = true, canSee: Bool = true) -> ToolContext {
        ToolContext(chatID: chat, resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: [notes.path], writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data,
                    images: ToolImages(canSee: canSee) { _, _ in throw CocoaError(.fileWriteUnknown) },
                    videos: videos ? ToolVideos(attached: attached, store: store) : nil)
    }

    func call(_ arguments: [String: JSONValue]) -> ToolCall { ToolCall(id: "1", name: "watch_video", arguments: arguments) }

    func watch(_ arguments: [String: JSONValue], _ ctx: ToolContext) async throws -> ToolOutput {
        try await WatchVideoTool().run(call(arguments), context: ctx)
    }

    /// A 12 s clip of four 3 s scenes in `notes`.
    func makeVideo(_ name: String = "trip.mp4", in folder: URL? = nil, scenes: [TestClip.Scene] = TestClip.fourScenes) async throws -> URL {
        let url = (folder ?? notes).appendingPathComponent(name)
        try await TestClip.write(scenes, to: url)
        return url
    }

    func frameFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent(chat.uuidString).path)) ?? [])
            .filter { $0.hasPrefix("frame-") }
    }

    func attached(_ url: URL, name: String) async throws -> AttachedVideo {
        let info = try await VideoFrames.info(url)
        return AttachedVideo(name: name, seconds: info.seconds, width: info.width, height: info.height, sourcePath: url.path)
    }

    // MARK: spec

    @Test func specIsReadOnlyFilesAndNeedsVision() {
        let spec = WatchVideoTool().spec
        #expect(spec.name == "watch_video")
        #expect(spec.description == "Look at part of a video. Returns frames with their times.")
        #expect(spec.isReadOnly && spec.group == .files && spec.needsVision)
        #expect(spec.parameters["required"] == .array([.string("path")]))
        let properties = spec.parameters["properties"]
        #expect(properties?["path"]?["description"] == .string("File path, or the name of a video in this chat"))
        // Times are strings, so a clock time can be written as it is said; the text gives the unit and one example.
        #expect(properties?["start"]?["type"] == .string("string"))
        #expect(properties?["end"]?["type"] == .string("string"))
        #expect(properties?["start"]?["description"] == .string("Start, in seconds (2:17 is 137)"))
        #expect(properties?["end"]?["description"] == .string("End, in seconds (2:17 is 137)"))
    }

    // MARK: arguments

    @Test func timesComeAsNumbersStringsAndClockTimes() throws {
        func seconds(_ value: JSONValue?) throws -> Double? { try WatchVideoTool.seconds(value, name: "start") }
        #expect(try seconds(nil) == nil)
        #expect(try seconds(.null) == nil)
        #expect(try seconds(.string("")) == nil)
        #expect(try seconds(.number(90)) == 90)
        #expect(try seconds(.string("90")) == 90)
        #expect(try seconds(.string(" 12.5 ")) == 12.5)
        #expect(try seconds(.string("1:30")) == 90)
        #expect(try seconds(.string("0:01:30")) == 90)
        #expect(try seconds(.string("1:02:03")) == 3_723)
        #expect(try seconds(.string("0:07.5")) == 7.5)
        for bad in [JSONValue.string("soon"), .string("1:xx"), .string("1:2:3:4"), .string("-5"), .number(-1), .number(.infinity),
                    .bool(true), .array([])] {
            #expect(throws: WatchVideoTool.ArgumentProblem.self) { _ = try seconds(bad) }
        }
    }

    @Test func aBadTimeIsReportedByName() async throws {
        defer { cleanup() }
        let out = try await watch(["path": .string("x.mp4"), "end": .string("later")], context())
        #expect(out.isError)
        #expect(out.text == "The argument \"end\" must be a time in seconds, like 90, or like 1:30.")
        let missing = try await watch([:], context())
        #expect(missing.text == "Missing argument: path.")
    }

    // MARK: frames

    @Test func aPathInsideTheFoldersGivesFramesAndAResultLine() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let out = try await watch(["path": .string(url.path)], context())
        #expect(!out.isError)
        #expect(out.text == "Frames from 0:00 to 0:12 of \"trip.mp4\", 0:12.")
        let clip = try #require(out.clipForModel)
        #expect(clip.moments.count > 0 && clip.moments.count <= WatchVideoTool.maxMoments)
        #expect(clip.start == 0 && abs(clip.end - 12) < 0.5)
        #expect(clip.pixelWidth == 320 && clip.pixelHeight == 180)
        #expect(clip.sourcePath == nil)
        #expect(Set(frameFiles()) == Set(clip.frameFiles))
        for file in clip.frameFiles { #expect(FileManager.default.fileExists(atPath: store.url(chatID: chat, file: file).path)) }
    }

    @Test func aPartOfTheVideoGivesMomentsInsideIt() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let out = try await watch(["path": .string(url.path), "start": .string("0:03"), "end": .number(7)], context())
        let clip = try #require(out.clipForModel)
        #expect(out.text == "Frames from 0:03 to 0:07 of \"trip.mp4\", 0:12.")
        #expect(clip.start == 3 && clip.end == 7)
        #expect(clip.moments.allSatisfy { $0.seconds >= 3 && $0.seconds <= 7 })
    }

    @Test func startAloneGoesToTheEndAndEndAloneFromTheBeginning() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let from = try await watch(["path": .string(url.path), "start": .string("9")], context())
        #expect(from.text == "Frames from 0:09 to 0:12 of \"trip.mp4\", 0:12.")
        let to = try await watch(["path": .string(url.path), "end": .string("0:00:04")], context())
        #expect(to.text == "Frames from 0:00 to 0:04 of \"trip.mp4\", 0:12.")
        // An end past the video is cut to its length.
        let over = try await watch(["path": .string(url.path), "start": .number(6), "end": .number(500)], context())
        #expect(over.text == "Frames from 0:06 to 0:12 of \"trip.mp4\", 0:12.")
    }

    @Test func aBadRangeIsRefusedAndLeavesNoFiles() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let before = try await watch(["path": .string(url.path), "start": .number(8), "end": .number(4)], context())
        #expect(before.isError && before.text == VideoError.badRange.userMessage)
        let past = try await watch(["path": .string(url.path), "start": .number(60)], context())
        #expect(past.isError && past.text == VideoError.badRange.userMessage)
        #expect(frameFiles().isEmpty)
    }

    @Test func aFileThatIsNotAVideoOrIsMissingGivesTheMessage() async throws {
        defer { cleanup() }
        let text = notes.appendingPathComponent("a.mov")
        try Data(repeating: 0, count: 64).write(to: text)
        let bad = try await watch(["path": .string(text.path)], context())
        #expect(bad.isError && bad.text == VideoError.unreadable.userMessage)
        let missing = try await watch(["path": .string(notes.appendingPathComponent("none.mp4").path)], context())
        #expect(missing.isError && missing.text == "No such file: \(notes.appendingPathComponent("none.mp4").path)")
        let folder = try await watch(["path": .string(notes.path)], context())
        #expect(folder.isError && folder.text == "\(notes.path) is a folder. Use list_directory.")
        #expect(frameFiles().isEmpty)
    }

    @Test func aNamedPipeIsRefusedWithoutBeingOpened() async throws {
        defer { cleanup() }
        let pipe = notes.appendingPathComponent("pipe.mov")
        #expect(mkfifo(pipe.path, 0o644) == 0)
        let out = try await watch(["path": .string(pipe.path)], context())
        #expect(out.isError && out.text == "\(pipe.path) is not a regular file.")
        #expect(frameFiles().isEmpty)
    }

    @Test func aSoundOnlyFileSaysThereIsNoVideo() async throws {
        defer { cleanup() }
        let url = notes.appendingPathComponent("tone.m4a")
        try TestClip.writeSound(to: url)
        let out = try await watch(["path": .string(url.path)], context())
        #expect(out.isError && out.text == VideoError.noPicture.userMessage)
        #expect(frameFiles().isEmpty)
    }

    @Test func aCancelledCallLeavesNoFiles() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let ctx = context()
        let task = Task { try await WatchVideoTool().run(call(["path": .string(url.path)]), context: ctx) }
        task.cancel()
        _ = try? await task.value
        #expect(frameFiles().isEmpty)
    }

    // MARK: the gate

    @Test func aPathOutsideTheReadableFoldersIsRefusedLikeReadFile() async throws {
        defer { cleanup() }
        let url = try await makeVideo("secret.mp4", in: outside)
        let out = try await watch(["path": .string(url.path)], context())
        let read = try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(url.path)]), context: context())
        #expect(out.isError && out.text == read.text)
        #expect(out.text.hasPrefix("Not allowed: "))
        #expect(out.clipForModel == nil && frameFiles().isEmpty)
    }

    @Test func workPrefixMeansTheWorkFolderAsForReadFile() async throws {
        defer { cleanup() }
        _ = try await makeVideo("clip.mp4", in: work)
        let ctx = context()
        for path in ["work/clip.mp4", "WORK/clip.mp4", "clip.mp4"] {
            let out = try await watch(["path": .string(path), "start": .number(0), "end": .number(3)], ctx)
            #expect(!out.isError, "\(path): \(out.text)")
            #expect(out.clipForModel != nil)
        }
        // The same answer as read_file for a path with no such file.
        let missing = try await watch(["path": .string("work/none.mp4")], ctx)
        let read = try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string("work/none.mp4")]), context: ctx)
        #expect(missing.text == read.text && missing.isError)
    }

    @Test func aSymlinkInTheWorkFolderThatLeadsOutIsStillRefused() async throws {
        defer { cleanup() }
        _ = try await makeVideo("secret.mp4", in: outside)
        try FileManager.default.createSymbolicLink(at: work.appendingPathComponent("link"), withDestinationURL: outside)
        let ctx = context()
        let plain = try await watch(["path": .string("link/secret.mp4")], ctx)
        let aliased = try await watch(["path": .string("work/link/secret.mp4")], ctx)
        #expect(plain.isError && aliased.isError)
        #expect(aliased.text.hasPrefix("Not allowed:") || aliased.text.hasPrefix("No such file"))
        #expect(aliased.clipForModel == nil)
        #expect(frameFiles().isEmpty)
    }

    @Test func anAttachedNameStillWinsOverAWorkFile() async throws {
        defer { cleanup() }
        let mine = try await makeVideo("clip.mp4", in: notes, scenes: [TestClip.Scene(rgb: TestClip.red, seconds: 3)])
        _ = try await makeVideo("clip.mp4", in: work, scenes: [TestClip.Scene(rgb: TestClip.blue, seconds: 3)])
        let ctx = context(attached: [try await attached(mine, name: "clip.mp4")])
        let out = try await watch(["path": .string("clip.mp4")], ctx)
        let frame = try #require(out.clipForModel?.moments.first?.files.first)
        let jpeg = try Data(contentsOf: store.url(chatID: chat, file: frame))
        #expect(TestClip.sceneIndex(jpeg) == 0, "the attached (red) video, not the work folder's blue one")
    }

    @Test func theDenyListAndSymlinksAreRefusedLikeReadFile() async throws {
        defer { cleanup() }
        // A video in a protected folder, and a link to it from a readable one.
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        let hidden = try await makeVideo("key.mp4", in: ssh)
        let direct = try await watch(["path": .string(hidden.path)], context())
        #expect(direct.isError && direct.text == "Not allowed: \(hidden.path) is in a protected location.")
        let link = notes.appendingPathComponent("innocent.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hidden)
        let viaLink = try await watch(["path": .string(link.path)], context())
        #expect(viaLink.isError && viaLink.text.hasPrefix("Not allowed: "))
        // And a link out of the readable folders.
        let other = try await makeVideo("other.mp4", in: outside)
        let out = notes.appendingPathComponent("out.mp4")
        try FileManager.default.createSymbolicLink(at: out, withDestinationURL: other)
        let viaOut = try await watch(["path": .string(out.path)], context())
        #expect(viaOut.isError && viaOut.text.hasPrefix("Not allowed: "))
        #expect(frameFiles().isEmpty)
    }

    @Test func aRelativePathStartsInTheWorkFolder() async throws {
        defer { cleanup() }
        _ = try await makeVideo("made.mp4", in: work)
        let out = try await watch(["path": .string("made.mp4")], context())
        #expect(!out.isError)
        #expect(out.text.contains("\"made.mp4\""))
    }

    // MARK: attached names

    @Test func anAttachedNameOpensThatAttachmentsFileWithoutTheFolderCheck() async throws {
        defer { cleanup() }
        let url = try await makeVideo("dropped.mp4", in: outside)
        let ctx = context(attached: [try await attached(url, name: "dropped.mp4")])
        let out = try await watch(["path": .string("dropped.mp4")], ctx)
        #expect(!out.isError)
        #expect(out.text == "Frames from 0:00 to 0:12 of \"dropped.mp4\", 0:12.")
        #expect(out.clipForModel?.sourcePath == nil)
    }

    @Test func withTwoOfTheSameNameTheNewestIsUsed() async throws {
        defer { cleanup() }
        let old = try await makeVideo("v1.mp4", in: outside)
        let new = try await makeVideo("v2.mp4", in: outside, scenes: Array(TestClip.fourScenes.prefix(2)))
        let ctx = context(attached: [try await attached(old, name: "same.mp4"), try await attached(new, name: "same.mp4")])
        let out = try await watch(["path": .string("same.mp4")], ctx)
        #expect(out.text == "Frames from 0:00 to 0:06 of \"same.mp4\", 0:06.")
    }

    @Test func aNameThatLooksLikeAPathDoesNotGetAroundTheGate() async throws {
        defer { cleanup() }
        let url = try await makeVideo("secret.mp4", in: outside)
        // A hostile attachment name that is a path to the file, with the user's own source path pointing elsewhere.
        let decoy = try await makeVideo("decoy.mp4", in: outside)
        for name in [url.path, "../elsewhere/secret.mp4", "~/elsewhere/secret.mp4", "elsewhere/secret.mp4"] {
            var entry = try await attached(decoy, name: name)
            entry.sourcePath = decoy.path
            let out = try await watch(["path": .string(name)], context(attached: [entry]))
            #expect(out.isError, "\(name)")
            #expect(out.clipForModel == nil)
        }
        #expect(frameFiles().isEmpty)
    }

    @Test func anAttachmentsSourcePathIsOnlyReachableByItsName() async throws {
        defer { cleanup() }
        let url = try await makeVideo("mine.mp4", in: outside)
        let ctx = context(attached: [try await attached(url, name: "mine.mp4")])
        // The stored path itself is just a path: outside the folders, so refused.
        let byPath = try await watch(["path": .string(url.path)], ctx)
        #expect(byPath.isError && byPath.text.hasPrefix("Not allowed: "))
        // A name that is not attached is read as a relative path, never matched to some attachment's source.
        let other = try await watch(["path": .string("mine")], ctx)
        #expect(other.isError && other.text == "No such file: mine")
        let wrongCase = try await watch(["path": .string("MINE.mp4")], ctx)
        #expect(wrongCase.isError)
    }

    @Test func aMovedOrChangedAttachmentIsGone() async throws {
        defer { cleanup() }
        let url = try await makeVideo("a.mp4", in: outside)
        let entry = try await attached(url, name: "a.mp4")
        let gone = "The original file of \"a.mp4\" is gone."
        // Same file: fine.
        #expect(try await watch(["path": .string("a.mp4")], context(attached: [entry])).isError == false)
        let kept = frameFiles()
        // No path stored.
        var noPath = entry
        noPath.sourcePath = nil
        let none = try await watch(["path": .string("a.mp4")], context(attached: [noPath]))
        #expect(none.isError && none.text == gone)
        // Another length at the same place.
        try FileManager.default.removeItem(at: url)
        try await TestClip.write(Array(TestClip.fourScenes.prefix(2)), to: url)
        let longer = try await watch(["path": .string("a.mp4")], context(attached: [entry]))
        #expect(longer.isError && longer.text == gone)
        // Another size, same length.
        try FileManager.default.removeItem(at: url)
        try await TestClip.write(TestClip.fourScenes, width: 640, height: 360, to: url)
        let bigger = try await watch(["path": .string("a.mp4")], context(attached: [entry]))
        #expect(bigger.isError && bigger.text == gone)
        // Not a video any more, then missing.
        try Data(repeating: 1, count: 50).write(to: url)
        #expect(try await watch(["path": .string("a.mp4")], context(attached: [entry])).text == gone)
        try FileManager.default.removeItem(at: url)
        #expect(try await watch(["path": .string("a.mp4")], context(attached: [entry])).text == gone)
        #expect(frameFiles() == kept)   // only the one good call left frames
    }

    @Test func withoutAStoreVideosCannotBeOpened() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let out = try await watch(["path": .string(url.path)], context(videos: false))
        #expect(out.isError && out.text == "Videos can't be opened here.")
    }

    // MARK: the approval question

    @Test func onlyAnAttachedNameRunsWithoutAsking() {
        let list = [AttachedVideo(name: "a.mp4", seconds: 1, width: 1, height: 1, sourcePath: "/x/a.mp4")]
        #expect(WatchVideoTool.attachedVideo(for: call(["path": .string("a.mp4")]), in: list)?.name == "a.mp4")
        #expect(WatchVideoTool.attachedVideo(for: call(["path": .string(" a.mp4 ")]), in: list)?.name == "a.mp4")
        for path in ["/x/a.mp4", "x/a.mp4", "~/a.mp4", "./a.mp4", "b.mp4", "A.mp4", ""] {
            #expect(WatchVideoTool.attachedVideo(for: call(["path": .string(path)]), in: list) == nil, "\(path)")
        }
        #expect(WatchVideoTool.attachedVideo(for: call([:]), in: list) == nil)
        #expect(WatchVideoTool.attachedVideo(for: ToolCall(id: "1", name: "read_file", arguments: ["path": .string("a.mp4")]), in: list) == nil)
    }

    // MARK: read_file on a video

    @Test func readFileSaysWhatAVideoIs() async throws {
        defer { cleanup() }
        let url = try await makeVideo()
        let read = ToolCall(id: "1", name: "read_file", arguments: ["path": .string(url.path)])
        let seeing = try await ReadFileTool().run(read, context: context(canSee: true))
        #expect(seeing.text == "Video, 0:12, 320x180. Use watch_video to see it.")
        let blind = try await ReadFileTool().run(read, context: context(canSee: false))
        #expect(blind.text == "Video, 0:12, 320x180.")
        let noImages = ToolContext(chatID: chat, resultBudgetTokens: 1_000,
                                   scopes: Scopes(readable: [notes.path], writable: [], network: true, shell: true),
                                   home: home, workDirectory: work, dataDirectory: data)
        #expect(try await ReadFileTool().run(read, context: noImages).text == "Video, 0:12, 320x180.")
        #expect(frameFiles().isEmpty)
    }

    @Test func readFileOnAFakeVideoReadsAsBefore() async throws {
        defer { cleanup() }
        let url = notes.appendingPathComponent("notes.mp4")
        try "line one\nline two\n".write(to: url, atomically: true, encoding: .utf8)
        let read = ToolCall(id: "1", name: "read_file", arguments: ["path": .string(url.path)])
        #expect(try await ReadFileTool().run(read, context: context()).text == "line one\nline two\n")
        let bytes = notes.appendingPathComponent("junk.mov")
        try Data([1, 0, 2, 0, 3]).write(to: bytes)
        let junk = ToolCall(id: "1", name: "read_file", arguments: ["path": .string(bytes.path)])
        #expect(try await ReadFileTool().run(junk, context: context()).text == "Binary file, 5 bytes. Not shown.")
    }
}
