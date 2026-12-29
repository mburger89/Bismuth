import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing
import UniformTypeIdentifiers

/// A host with a log and nothing else, for transcript views.
@MainActor @Observable
private final class StripHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    var hides: [(id: String, hidden: Bool)] = []
    func setPictureHidden(_ blockID: String, hidden: Bool) {
        hides.append((blockID, hidden))
        log.setPictureHidden(blockID, hidden)
    }
    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// Videos in the transcript: the step title and Hide for a `watch_video` step.
@MainActor
@Suite(.serialized) struct VideoViewTests {
    private func call(_ arguments: [String: JSONValue]) -> ToolCall {
        ToolCall(id: "c1", name: "watch_video", arguments: arguments)
    }

    @Test func titleNamesTheFile() {
        #expect(ToolBlockView.summary(call(["path": .string("/Users/a/Movies/demo.mp4")])) == "Watched demo.mp4")
        #expect(ToolBlockView.summary(call(["path": .string("demo.mp4")])) == "Watched demo.mp4")
    }

    @Test func titleShowsTheRangeWhenGiven() {
        let both = call(["path": .string("/x/demo.mp4"), "start": .number(60), "end": .string("1:30")])
        #expect(ToolBlockView.summary(both) == "Watched demo.mp4, 1:00 to 1:30")
        #expect(ToolBlockView.summary(call(["path": .string("demo.mp4"), "start": .number(60)])) == "Watched demo.mp4, from 1:00")
        #expect(ToolBlockView.summary(call(["path": .string("demo.mp4"), "end": .number(90)])) == "Watched demo.mp4, up to 1:30")
        #expect(ToolBlockView.summary(call(["path": .string("demo.mp4"), "start": .string("junk")])) == "Watched demo.mp4")
    }

    @Test func aClipStepCanBeHidden() {
        var log = ChatLog()
        let id = log.appendToolCall(call(["path": .string("demo.mp4")]))
        log.updateTool(id) {
            $0.status = .done
            $0.clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["a.jpg"], startsScene: true)])
        }
        let first = log.setPictureHidden(id, true)
        #expect(first)
        guard case .tool(_, let hidden) = log.blocks[0] else { Issue.record("no tool block"); return }
        #expect(hidden.pictureHidden == true)
        let second = log.setPictureHidden(id, false)
        #expect(second)
        guard case .tool(_, let shown) = log.blocks[0] else { return }
        #expect(shown.pictureHidden == nil)
    }

    // MARK: - Strips

    @MainActor private struct Fixture {
        let root: URL
        let store: AttachmentStore
        let chat = UUID()
        let host = StripHost()
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-strip-\(UUID().uuidString)")
        let f = Fixture(root: root, store: AttachmentStore(root: root))
        f.host.ui.clips.configure(store: f.store, chatID: f.chat)
        f.host.ui.clips.resolver = { [store = f.store, chat = f.chat] key in
            // As a send would answer: the first frame of each stored moment, as files of the chat.
            guard case .attachment(let id) = key, let clip = VideoViewTests.clipTable[id] else { return [] }
            return clip.moments.map { WireMoment(seconds: $0.seconds, paths: [store.url(chatID: chat, file: $0.files[0]).path]) }
        }
        return f
    }

    /// The clips the resolver of `fixture()` knows, by attachment id.
    nonisolated(unsafe) fileprivate static var clipTable: [UUID: VideoClip] = [:]

    private func video(_ f: Fixture, name: String = "demo.mp4", moments: Int, step: Double = 2) throws -> ImageAttachment {
        let png = ComposerImageTests.png(width: 320, height: 180)
        var list: [VideoMoment] = []
        for i in 0..<moments {
            let a = try f.store.save(png, ext: "png", chatID: f.chat), b = try f.store.save(png, ext: "png", chatID: f.chat)
            list.append(VideoMoment(seconds: Double(i) * step, files: [a, b], startsScene: i == 0))
        }
        let clip = VideoClip(seconds: Double(moments) * step, start: 0, end: Double(moments) * step, moments: list)
        let attachment = ImageAttachment(name: name, file: list[0].files[0], pixelWidth: 320, pixelHeight: 180, byteCount: 1,
                                         sentAsImage: true, clip: clip)
        Self.clipTable[attachment.id] = clip
        return attachment
    }

    private func window(_ host: StripHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    @Test func aSentVideoShowsItsFramesWithTheirTimes() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 4)
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-3") }
        let strip = try window.element(identifier: "clip-strip-\(key)")
        #expect(strip.label == "demo.mp4, 4 frames of a video, 0:08")
        for (i, time) in ["0:00", "0:02", "0:04", "0:06"].enumerated() {
            #expect(try window.element(identifier: "clip-frame-\(key)-\(i)").label == "demo.mp4 at \(time)")
        }
        #expect(try window.element(identifier: "image-badge-\(video.id.uuidString)").value == "seen")
        #expect(try window.element(identifier: "video-name-\(video.id.uuidString)").value?.hasSuffix("demo.mp4 \u{00B7} 0:08") == true)
        // One strip, in the same slot pictures use: no picture thumbnail for it.
        #expect(!present(window, "image-thumb-\(video.id.uuidString)"))
    }

    /// The strip first shows the stored frames; when the send's answer swaps in other files, every shown frame is asked for again.
    @Test func framesSwappedInAfterASendAreDecodedToo() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 3)
        let clip = try #require(video.clip)
        let png = ComposerImageTests.png(width: 320, height: 180)
        var sentPaths: [String] = []
        for _ in clip.moments { sentPaths.append(f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat)).path) }
        let paths = sentPaths
        f.host.ui.clips.resolver = { _ in
            try? await Task.sleep(for: .milliseconds(300))
            return clip.moments.indices.map { WireMoment(seconds: clip.moments[$0].seconds, paths: [paths[$0]]) }
        }
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id)
        // The stored frames are decoded first, as they are shown first.
        try await window.runUntil { clip.moments.allSatisfy { f.host.ui.clips.bitmaps[f.store.url(chatID: f.chat, file: $0.files[0]).path] != nil } }
        try await window.runUntil { f.host.ui.clips.strips[key]?.sent == true }
        try await window.runUntil { paths.allSatisfy { f.host.ui.clips.bitmaps[$0] != nil } }
        #expect(paths.allSatisfy { f.host.ui.clips.bitmaps[$0] != nil })
    }

    @Test func aFrameThatFailedToDecodeIsAskedForAgainWhileInView() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let url = f.root.appendingPathComponent("late.png")
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        let frame = StripFrame(seconds: 0, url: url)
        f.host.ui.clips.loadFrame(frame, scale: 1)
        _ = await waitUntil { f.host.ui.clips.decodesStarted == 1 }
        try await Task.sleep(for: .milliseconds(60))
        try ComposerImageTests.png(width: 32, height: 18).write(to: url)
        let decoded = await waitUntil(timeout: .seconds(3)) { f.host.ui.clips.bitmaps[url.path] != nil }
        #expect(decoded)
    }

    @Test func aVideoNoLongerSentKeepsItsPictures() async throws {
        let f = fixture()
        defer { f.cleanup() }
        var video = try video(f, moments: 3)
        video.sentAsImage = false
        f.host.ui.clips.resolver = { _ in [] }
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-2") }
        #expect(f.host.ui.clips.strips[.attachment(video.id)]?.sent == false)
        #expect(try window.element(identifier: "image-badge-\(video.id.uuidString)").value == "text only")
    }

    @Test func aClickOpensTheFrameAndTheArrowsMoveBetweenFrames() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 4)
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-1") }
        try window.click(window.element(identifier: "clip-frame-\(key)-1"))
        try await window.runUntil { present(window, "clip-title-\(key)") }
        #expect(try window.element(identifier: "clip-title-\(key)").value == "demo.mp4 \u{00B7} 0:02")
        try await window.runUntil { present(window, "clip-full-\(key)") }
        window.typeKey(.rightArrow)
        window.tick()
        #expect(try window.element(identifier: "clip-title-\(key)").value == "demo.mp4 \u{00B7} 0:04")
        window.typeKey(.leftArrow)
        window.typeKey(.leftArrow)
        window.tick()
        #expect(try window.element(identifier: "clip-title-\(key)").value == "demo.mp4 \u{00B7} 0:00", "stops at the first frame")
        #expect(try window.element(identifier: "clip-previous").hint == "Previous")
        #expect(try window.element(identifier: "clip-next").hint == "Next")
        try window.click(window.element(identifier: "clip-next"))
        window.tick()
        #expect(try window.element(identifier: "clip-title-\(key)").value == "demo.mp4 \u{00B7} 0:02")
        try window.click(window.element(identifier: "clip-sheet-close"))
        try await window.runUntil { !present(window, "clip-title-\(key)") }
        // Escape closes it too.
        try window.click(window.element(identifier: "clip-frame-\(key)-1"))
        try await window.runUntil { present(window, "clip-title-\(key)") }
        window.typeKey(.escape)
        try await window.runUntil { !present(window, "clip-title-\(key)") }
        #expect(f.host.ui.clipSheet == nil)
    }

    @Test func openingAChatWithManyFramesDecodesOnlyWhatIsInView() async throws {
        let f = fixture()
        defer { f.cleanup() }
        for n in 0..<4 {
            let v = try video(f, name: "v\(n).mp4", moments: 32)
            _ = f.host.log.appendUser("m\(n)", images: [v])
        }
        let window = try window(f.host)
        try await window.runUntil { !f.host.ui.clips.bitmaps.isEmpty }
        for _ in 0..<20 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
        let started = f.host.ui.clips.decodesStarted
        #expect(started > 0)
        // 4 videos of 32 frames in an 800 pt window: each strip shows about eight frames, not 32.
        #expect(started <= 4 * 12, "decoded \(started) of 128 frames")
        #expect(f.host.ui.clips.bitmaps.count <= ClipFrames.capacity)
    }

    @Test func everyFrameOfALongStripCanBeReachedBySideScrolling() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 32)
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-0") }
        #expect(!present(window, "clip-frame-\(key)-31"), "only the frames in view are built")
        #expect(!present(window, "clip-more-\(key)"), "no Show all button any more")
        let strip = try window.element(identifier: "clip-strip-\(key)")
        let before = try window.element(identifier: "clip-frame-\(key)-0").frame
        // Wheel events over the strip move it sideways until the last frame is all the way in.
        let box = try window.element(identifier: "clip-strip-\(key)").frame
        func lastFits() -> Bool {
            guard let last = try? window.element(identifier: "clip-frame-\(key)-31").frame else { return false }
            return last.origin.x.value + last.size.width.value <= box.origin.x.value + box.size.width.value + 0.5
        }
        var steps = 0
        while !lastFits(), steps < 80 {
            try window.scroll(strip, byDeltaX: -400, deltaY: 0)
            window.tick()
            steps += 1
        }
        #expect(present(window, "clip-frame-\(key)-31"), "the last frame was reached in \(steps) wheel steps")
        #expect(lastFits(), "the last frame ends inside the strip after \(steps) wheel steps")
        let last = try window.element(identifier: "clip-frame-\(key)-31").frame
        #expect(last.origin.y.value == before.origin.y.value, "scrolling sideways keeps the frames at their height")
    }

    /// Wheel events with an up-and-down delta over a strip go on to the chat's scroller; the strip itself stays where it is.
    @Test func scrollingUpAndDownOverAStripScrollsTheChat() async throws {
        let f = fixture()
        defer { f.cleanup() }
        for n in 0..<30 { _ = f.host.log.appendUser("earlier message \(n) with some words in it", images: []) }
        let video = try video(f, moments: 32)
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-0") }
        for _ in 0..<10 { window.tick() }
        let strip = try window.element(identifier: "clip-strip-\(key)")
        let before = strip.frame.origin
        let firstBefore = try window.element(identifier: "clip-frame-\(key)-0").frame.origin.x.value
        try window.scroll(strip, byDeltaX: 0, deltaY: 200)
        for _ in 0..<10 { window.tick() }
        let after = try window.element(identifier: "clip-strip-\(key)").frame.origin
        print("STRIPWHEEL vertical: strip y \(before.y.value) -> \(after.y.value)")
        #expect(after.y.value != before.y.value, "the chat moved under a vertical wheel over the strip")
        #expect(try window.element(identifier: "clip-frame-\(key)-0").frame.origin.x.value == firstBefore, "the strip itself did not move sideways")
    }

    /// Every frame drawn in the window, by id, with whether it has a picture.
    private func shownFrames(_ window: TestWindow, in size: Size<Pixels>) throws -> [(id: String, frame: Bounds<Pixels>)] {
        try window.elements(where: { $0.identifier?.hasPrefix("clip-frame-") == true }).compactMap { element in
            let b = element.frame
            let onScreen = b.origin.x.value + b.size.width.value > 0 && b.origin.x.value < size.width.value
                && b.origin.y.value + b.size.height.value > 0 && b.origin.y.value < size.height.value
            return onScreen ? (element.identifier ?? "", b) : nil
        }
    }

    /// Strips far apart in a transcript: open at the bottom, one big scroll up, small scrolls, and back. Every frame on screen
    /// has its picture once the window settles, whatever order the cells' callbacks came in.
    @Test func everyFrameInViewHasItsPictureAfterBigAndSmallScrolls() async throws {
        let f = fixture()
        defer { f.cleanup() }
        var steps: [String] = []
        for n in 0..<3 {
            for m in 0..<8 { _ = f.host.log.appendUser("message \(n)-\(m) with some words in it to fill a line", images: []) }
            steps.append(try addWatchStep(f, moments: 9))
        }
        for m in 0..<4 { _ = f.host.log.appendUser("last \(m)", images: []) }
        let window = try window(f.host)
        let size = Size(width: Pixels(800), height: Pixels(600))
        func settle() async throws {
            for _ in 0..<40 { window.tick(); try await Task.sleep(for: .milliseconds(15)) }
        }
        func everyShownFrameHasAPicture(_ note: String) throws {
            let shown = try shownFrames(window, in: size)
            #expect(!shown.isEmpty, "\(note): frames are on screen")
            for item in shown {
                let rest = item.id.dropFirst("clip-frame-".count)
                let index = Int(rest.split(separator: "-").last ?? "") ?? -1
                let keyText = String(rest.dropLast(String(index).count + 1))
                let strip = f.host.ui.clips.strips.first { $0.key.text == keyText }?.value
                let path = strip.flatMap { $0.frames.indices.contains(index) ? $0.frames[index].url.path : nil }
                #expect(path.map { f.host.ui.clips.bitmaps[$0] != nil } == true, "\(note): \(item.id) is blank")
            }
        }
        func aStrip() throws -> TestElement {
            // One that is in view: a realised strip beyond the edge can't be scrolled over.
            try #require(try window.elements(where: { $0.identifier?.hasPrefix("clip-strip-") == true })
                .first { $0.visibleFrame.size.height.value > 0 })
        }
        try await settle()
        // One big, fast scroll up, then a few small ones.
        try window.scroll(try aStrip(), byDeltaX: 0, deltaY: 5000)
        window.tick()
        try await settle()
        try everyShownFrameHasAPicture("after the big scroll")
        for delta: Float in [40, -60, 80, -300, 300] {
            try window.scroll(try aStrip(), byDeltaX: 0, deltaY: delta)
            try await settle()
            try everyShownFrameHasAPicture("after a scroll of \(delta)")
        }
    }

    /// MetalUI runs a build's `onAppear`s before its `onDisappear`s, so a cell that replaces another showing the same file appears
    /// first and the old one disappears after it. The file is still in view and must be decoded.
    @Test func aCellThatReplacesAnotherOfTheSameFileStillGetsItsPicture() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let url = f.store.url(chatID: f.chat, file: try f.store.save(ComposerImageTests.png(width: 64, height: 36), ext: "png", chatID: f.chat))
        let frame = StripFrame(seconds: 0, url: url)
        let clips = f.host.ui.clips
        clips.loadFrame(frame, scale: 1)     // the old cell
        clips.loadFrame(frame, scale: 1)     // the new cell, in the same pass
        clips.unloadFrame(frame)             // the old cell goes
        let decoded = await waitUntil(timeout: .seconds(3)) { clips.bitmaps[url.path] != nil }
        #expect(decoded)
    }

    /// The same file in two strips: one leaves, the other still shows it, so it is decoded and never evicted.
    @Test func aFileShownByTwoStripsIsKeptUntilTheLastLeaves() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let png = ComposerImageTests.png(width: 64, height: 36)
        let shared = StripFrame(seconds: 0, url: f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat)))
        let clips = f.host.ui.clips
        clips.loadFrame(shared, scale: 1)
        clips.loadFrame(shared, scale: 1)
        clips.unloadFrame(shared)
        _ = await waitUntil(timeout: .seconds(3)) { clips.bitmaps[shared.url.path] != nil }
        #expect(clips.bitmaps[shared.url.path] != nil)
        // Other frames come and go in view until the cache has had to evict (60 more, in four rounds): the one still shown stays.
        var others: [StripFrame] = []
        for _ in 0..<60 {
            others.append(StripFrame(seconds: 1, url: f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat))))
        }
        for round in 0..<4 {
            let batch = Array(others[(round * 15)..<(round * 15 + 15)])
            for x in batch { clips.loadFrame(x, scale: 1) }
            _ = await waitUntil(timeout: .seconds(5)) { batch.allSatisfy { clips.bitmaps[$0.url.path] != nil } }
            for x in batch { clips.unloadFrame(x) }
        }
        #expect(clips.bitmaps.count <= ClipFrames.capacity)
        #expect(clips.bitmaps[shared.url.path] != nil, "still shown by one strip")
        // The last one leaving makes it evictable and not asked for again.
        clips.unloadFrame(shared)
        let before = clips.decodesStarted
        try await Task.sleep(for: .milliseconds(200))
        #expect(clips.decodesStarted == before)
    }

    /// Frames that fly past (in view for less than the settle) are never decoded, and a replacing cell does not change that.
    @Test func framesThatFlyPastAreNotDecoded() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let png = ComposerImageTests.png(width: 64, height: 36)
        var list: [StripFrame] = []
        for _ in 0..<10 { list.append(StripFrame(seconds: 0, url: f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat)))) }
        let clips = f.host.ui.clips
        for x in list { clips.loadFrame(x, scale: 1) }
        for x in list { clips.loadFrame(x, scale: 1) }   // replaced in the same pass
        for x in list { clips.unloadFrame(x) }
        for x in list { clips.unloadFrame(x) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(clips.decodesStarted == 0)
    }

    /// A chat with several videos keeps more frames in or near the view than the cache holds. The ones in view used to be thrown out, and
    /// nothing asked for them again.
    @Test func moreFramesInViewThanTheCacheHoldsAllKeepTheirPictures() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let png = ComposerImageTests.png(width: 64, height: 36)
        var list: [StripFrame] = []
        for _ in 0..<(ClipFrames.capacity + 20) {
            list.append(StripFrame(seconds: 0, url: f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat))))
        }
        let clips = f.host.ui.clips
        let early = list.prefix(ClipFrames.capacity), late = list.suffix(20)
        for x in early { clips.loadFrame(x, scale: 1) }
        #expect(await waitUntil { clips.bitmaps.count == early.count })
        for x in late { clips.loadFrame(x, scale: 1) }
        #expect(await waitUntil { late.allSatisfy { clips.bitmaps[$0.url.path] != nil } })
        #expect(list.allSatisfy { clips.bitmaps[$0.url.path] != nil })
        #expect(clips.decodesStarted == list.count)
        // Once frames leave the view the cache is back at its size, and the ones still in view stay.
        for x in early { clips.unloadFrame(x) }
        #expect(clips.bitmaps.count == ClipFrames.capacity)
        #expect(late.allSatisfy { clips.bitmaps[$0.url.path] != nil })
    }

    @Test func theSheetWalksEveryFrameWhetherOrNotTheyShow() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 32)
        _ = f.host.log.appendUser("look", images: [video])
        let window = try window(f.host)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-0") }
        try window.click(window.element(identifier: "clip-frame-\(key)-0"))
        try await window.runUntil { present(window, "clip-title-\(key)") }
        for _ in 0..<31 { window.typeKey(.rightArrow) }
        window.tick()
        #expect(try window.element(identifier: "clip-title-\(key)").value == "demo.mp4 \u{00B7} 1:02")
    }

    @Test func aStripThatDoesNotFitShowsPartOfTheNextFrame() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 32)
        _ = f.host.log.appendUser("look", images: [video])
        let key = ClipKey.attachment(video.id).text
        // The next frame shows unless the strip ends inside the gap after a frame: a window of `gap` points in every
        // `frameWidth + gap`. Outside it, a frame must be cut by the strip's right edge.
        var covered = 0, blank = 0
        for width in stride(from: 420.0, through: 640.0, by: 11.0) {
            let window = try sizedWindow(f.host, width: width)
            try await window.runUntil { present(window, "clip-frame-\(key)-0") }
            for _ in 0..<3 { window.tick() }
            let box = try window.element(identifier: "clip-strip-\(key)").frame
            let right = box.origin.x.value + box.size.width.value
            let frames = try window.elements(where: { $0.identifier?.hasPrefix("clip-frame-\(key)-") ?? false })
            let reachesOut = frames.contains { $0.frame.origin.x.value < right && $0.frame.origin.x.value + $0.frame.size.width.value > right }
            let period = VideoStrip.frameWidth + VideoStrip.gap
            let inGap = (box.size.width.value + VideoStrip.gap).truncatingRemainder(dividingBy: period) < VideoStrip.gap
            if reachesOut { covered += 1 } else { blank += 1 }
            #expect(reachesOut || inGap, "no frame is cut by the strip's edge at window width \(width), strip \(box.size.width.value)")
        }
        #expect(covered > blank, "\(covered) widths show part of the next frame, \(blank) end inside the gap")
    }

    @Test func streamingTextDoesNotRebuildTheStrips() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let video = try video(f, moments: 6)
        _ = f.host.log.appendUser("look", images: [video])
        f.host.log.beginReply(modelName: "m")
        f.host.isGenerating = true
        f.host.log.applyPiece("start ")
        let window = try window(f.host)
        try await window.runUntil { present(window, "clip-frame-\(ClipKey.attachment(video.id).text)-0") }
        for _ in 0..<10 { window.tick() }
        let before = VideoStrip.buildCount
        #expect(before > 0)
        for i in 0..<50 {
            f.host.log.applyPiece("t\(i) ")
            window.tick()
        }
        #expect(VideoStrip.buildCount == before)
    }

    @Test func aFrameCacheKeepsAtMost48() async throws {
        #expect(ClipFrames.capacity == 48)
    }

    /// A frame that is in view must keep its picture however many frames land after it (a long chat shows many strips, and the
    /// cache keeps 48): it once went blank and stayed blank, because only an `onAppear` ever asked for a picture.
    @Test func aFrameStillInViewIsNeverEvicted() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let png = ComposerImageTests.png(width: 320, height: 180)
        func frames(_ n: Int, at start: Double) throws -> [StripFrame] {
            try (0..<n).map { StripFrame(seconds: start + Double($0), url: f.store.url(chatID: f.chat, file: try f.store.save(png, ext: "png", chatID: f.chat))) }
        }
        let clips = f.host.ui.clips
        func landed(_ list: [StripFrame]) async throws {
            for _ in 0..<200 where !list.allSatisfy({ clips.bitmaps[$0.url.path] != nil }) { try await Task.sleep(for: .milliseconds(10)) }
        }
        let shown = try frames(10, at: 0)
        for x in shown { clips.loadFrame(x, scale: 1) }
        try await landed(shown)
        // 45 more frames come into view and leave again: 55 landed in all, and the cache keeps 48.
        for start in [100.0, 200.0, 300.0] {
            let more = try frames(15, at: start)
            for x in more { clips.loadFrame(x, scale: 1) }
            try await landed(more)
            for x in more { clips.unloadFrame(x) }
        }
        #expect(clips.bitmaps.count <= ClipFrames.capacity)
        for x in shown { #expect(clips.bitmaps[x.url.path] != nil, "frame at \(x.seconds) s is in view and has lost its picture") }
    }

    // MARK: - Composer

    private func sessionWindow(_ session: ChatSession) throws -> TestWindow {
        session.ui.composer.host = session
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
            VStack(spacing: 0) { ChatColumn(host: session).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    @Test func aVideoChipShowsItsLengthAndSaysItIsAVideo() async throws {
        let r = try await WatchVideoTurnTests.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        let window = try sessionWindow(r.session)
        composer.attach(files: [r.folder.appendingPathComponent("a.mp4")])
        try await window.runUntil { composer.attachments.count == 1 && composer.thumbnails.count == 1 }
        let id = composer.attachments[0].id.uuidString
        try await window.runUntil { present(window, "attachment-chip-\(id)") }
        #expect(try window.element(identifier: "attachment-chip-\(id)").label == "Video, a.mp4, 0:06 long")
        #expect(present(window, "attachment-play-\(id)"))
        #expect(try window.element(identifier: "attachment-length-\(id)").value == "0:06")
        #expect(try window.element(identifier: "attachment-remove-\(id)").label == "Remove a.mp4")
    }

    @Test func eightChipsKeepTheirLengthAndNameReadable() async throws {
        let r = try await WatchVideoTurnTests.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        let window = try sessionWindow(r.session)
        var items: [ImageAttachment] = []
        for i in 0..<8 {
            let clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["f\(i).png"], startsScene: true)])
            items.append(ImageAttachment(name: "second-short-\(i).mp4", file: "f\(i).png", pixelWidth: 1, pixelHeight: 1, byteCount: 1, clip: clip))
        }
        composer.attachments = items
        try await window.runUntil { present(window, "attachment-chip-\(items[0].id.uuidString)") }
        window.tick()
        for item in items {
            let id = item.id.uuidString
            guard let length = try? window.element(identifier: "attachment-length-\(id)") else { continue }   // scrolled out of the row
            #expect(length.frame.size.height < Pixels(20), "the length stays on one line")
            #expect(length.frame.size.width >= Pixels(24), "the length keeps its width")
        }
        let chip = try window.element(identifier: "attachment-chip-\(items[0].id.uuidString)")
        #expect(chip.frame.size.width >= Pixels(150), "the name keeps room")
        // Every remove button can be reached: the row scrolls sideways.
        #expect(present(window, "attachment-row"))
    }

    @Test func aPendingChipNamesTheFileAndItsButtonStopsTheWork() async throws {
        let r = try await WatchVideoTurnTests.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        let window = try sessionWindow(r.session)
        let video = PendingAttachment(id: UUID(), name: "big.mov", isVideo: true)
        let picture = PendingAttachment(id: UUID(), name: nil, isVideo: false)
        composer.pendingAttachments = [video, picture]
        try await window.runUntil { present(window, "attachment-pending-\(video.id.uuidString)") }
        let names = try window.elements(where: { $0.identifier == "attachment-pending" }).compactMap(\.value)
        #expect(names == ["Adding big.mov\u{2026}", "Adding image\u{2026}"])
        #expect(try window.element(identifier: "attachment-pending-remove-\(video.id.uuidString)").label == "Stop adding big.mov")
        try window.click(window.element(identifier: "attachment-pending-remove-\(video.id.uuidString)"))
        try await window.runUntil { !present(window, "attachment-pending-\(video.id.uuidString)") }
        #expect(composer.pendingAttachments == [picture])
        try window.click(window.element(identifier: "attachment-pending-remove-\(picture.id.uuidString)"))
        try await window.runUntil { composer.pendingAttachments.isEmpty }
    }

    /// The picker asks for `ContentType.movie`; the system's panel then lists every file whose type conforms to it, so every extension
    /// the frame reader opens has to be a movie type to the system.
    @Test(arguments: VideoFrames.extensions.sorted())
    func theMovieTypeCoversEveryExtensionTheFrameReaderOpens(ext: String) throws {
        let movie = try #require(UTType(ContentType.movie.identifier))
        let type = try #require(UTType(filenameExtension: ext), "the system knows .\(ext)")
        #expect(type.conforms(to: movie), ".\(ext) is \(type.identifier), which does not conform to public.movie")
    }

    @Test func theFilePickerOffersVideosToo() {
        #expect(ContentType.movie.identifier == "public.movie")
        for name in ["a.mp4", "b.MOV", "c.m4v"] { #expect(ComposerModel.isAttachableFile(URL(fileURLWithPath: "/x/\(name)"))) }
    }

    // MARK: - A watch_video step

    /// A clip step's frames are as many as the drawing's eight, all in view in its bubble.
    @Test func eightFramesOfAStepFitWithoutScrolling() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let clip = try #require(try video(f, moments: 8).clip)
        let id = f.host.log.appendToolCall(call(["path": .string("demo.mp4")]))
        f.host.log.updateTool(id) { $0.status = .done; $0.clip = clip }
        for open in [false, true] {
            f.host.ui.overrides[id] = !open
            let window = try window(f.host)
            try await window.runUntil { present(window, "clip-frame-c-c1-7") }
            let strip = try window.element(identifier: "clip-strip-c-c1").frame
            let last = try window.element(identifier: "clip-frame-c-c1-7").frame
            #expect(last.maxX.value <= strip.maxX.value + 0.5, "open: \(open)")
            #expect(strip.size.width.value <= 504, "open: \(open)")
        }
    }

    /// A video has 16 moments as a rule; a send may carry fewer. The bubble stays a bubble, and nothing empty follows the frames.
    @Test(arguments: [16, 8, 4])
    func manyFramesStayInTheBubble(sent: Int) async throws {
        let f = fixture()
        defer { f.cleanup() }
        let clip = try #require(try video(f, moments: 16).clip)
        let paths = clip.moments.map { f.store.url(chatID: f.chat, file: $0.files[0]).path }
        f.host.ui.clips.resolver = { _ in (0..<sent).map { WireMoment(seconds: clip.moments[$0].seconds, paths: [paths[$0]]) } }
        let id = f.host.log.appendToolCall(call(["path": .string("demo.mp4")]))
        f.host.log.updateTool(id) { $0.status = .done; $0.clip = clip }
        for open in [false, true] {
            f.host.ui.overrides[id] = !open
            let window = try window(f.host)
            try await window.runUntil { f.host.ui.clips.strips[.call("c1")]?.sent == true && present(window, "clip-frame-c-c1-0") }
            window.tick()
            window.tick()
            let strip = try window.element(identifier: "clip-strip-c-c1").frame
            #expect(strip.size.width.value <= BubbleMetrics.limit(column: 760) - 16, "open: \(open)")
            if sent <= 8 {
                let last = try window.element(identifier: "clip-frame-c-c1-\(sent - 1)").frame
                #expect(abs(strip.maxX.value - last.maxX.value) < 1.5, "no empty end, open: \(open)")
            }
        }
    }

    @Test func aWatchStepShowsItsFramesTitleAndHides() async throws {
        let r = try await WatchVideoTurnTests.rig { [["path": $0.appendingPathComponent("a.mp4").path, "start": 1, "end": 5]] }
        defer { await r.finish() }
        await r.f.send("look")
        let id = try #require(r.toolIDs.first)
        let callID = try #require(r.records.first?.call.id)
        let window = try sessionWindow(r.session)
        let key = ClipKey.call(callID).text
        try await window.runUntil { present(window, "clip-strip-\(key)") && present(window, "clip-frame-\(key)-0") }
        #expect(ToolBlockView.title(try #require(r.records.first)) == "Watched a.mp4, 0:01 to 0:05")
        #expect((try? window.element(label: "Watched a.mp4, 0:01 to 0:05")) != nil, "the header shows it")
        // Hide works as for a picture, and is saved with the chat.
        try window.click(window.element(identifier: "clip-hide-\(id)"))
        try await window.runUntil { present(window, "clip-hidden-\(id)") }
        #expect(!present(window, "clip-strip-\(key)"))
        #expect(r.session.ui.clips.strips[.call(callID)] == nil, "a hidden strip is let go")
        await r.f.app.flushSaves()
        let saved = try await r.f.chats.load(r.session.id)
        let record = try #require(saved.blocks.compactMap { $0.chatBlock }.compactMap { b -> ToolBlockRecord? in if case .tool(_, let rec) = b { rec } else { nil } }.first)
        #expect(record.pictureHidden == true && record.clip != nil)
        try window.click(window.element(identifier: "clip-show-\(id)"))
        try await window.runUntil { present(window, "clip-strip-\(key)") }
    }

    @Test func theStartHiddenSettingHidesClipSteps() async throws {
        let r = try await WatchVideoTurnTests.rig { [["path": $0.appendingPathComponent("a.mp4").path]] }
        defer { await r.finish() }
        r.f.app.setHideToolPicturesInNewChats(true)
        await r.f.send("look")
        #expect(r.records.first?.clip != nil)
        #expect(r.records.first?.pictureHidden == true)
        let window = try sessionWindow(r.session)
        let id = try #require(r.toolIDs.first)
        try await window.runUntil { present(window, "clip-hidden-\(id)") }
        #expect(r.session.ui.clips.decodesStarted == 0, "hidden frames are never decoded")
    }

    @Test func aSentVideoShowsTheFramesTheSendCarried() async throws {
        let r = try await WatchVideoTurnTests.rig { _ in [] }
        defer { await r.finish() }
        let video = try await WatchVideoTurnTests.attach(r, "a.mp4")
        #expect(r.session.send("look", images: [video]) == nil)
        _ = await waitUntil { !r.session.isGenerating && r.session.log.blocks.count >= 2 }
        let window = try sessionWindow(r.session)
        let key = ClipKey.attachment(video.id).text
        try await window.runUntil { present(window, "clip-frame-\(key)-0") }
        // The frames really sent (the engine can see): one per moment, in time order.
        let strip = try #require(r.session.ui.clips.strips[.attachment(video.id)])
        try await window.runUntil { r.session.ui.clips.strips[.attachment(video.id)]?.sent == true }
        #expect(strip.frames.count >= 1)
        #expect(strip.frames.map(\.seconds) == strip.frames.map(\.seconds).sorted())
        #expect(try window.element(identifier: "image-badge-\(video.id.uuidString)").value == "seen")
    }

    // MARK: - Layout

    private func sizedWindow(_ host: StripHost, width: Double) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(Float(width)), height: Pixels(1400))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    /// Nothing of a message's videos or pictures may reach past the row it is in.
    private func expectInside(_ window: TestWindow, blockID: String, width: Double, _ note: String) throws {
        let row = try window.element(identifier: "block-\(blockID)").frame
        let right = row.origin.x.value + row.size.width.value
        #expect(right <= Float(width) + 0.5, "\(note): row \(right) wider than window \(width)")
        let parts = try window.elements(where: {
            // Frames are cut by their strip, so only the strip, not the frames inside it, has to end inside the row.
            ($0.identifier?.hasPrefix("clip-strip-") ?? false)
                || ($0.identifier?.hasPrefix("image-thumb-") ?? false) || ($0.identifier?.hasPrefix("video-") ?? false)
        })
        #expect(!parts.isEmpty)
        for part in parts {
            let f = part.frame
            #expect(f.origin.x.value + f.size.width.value <= right + 0.5, "\(note): \(part.identifier ?? "") reaches \(f.origin.x.value + f.size.width.value) past \(right)")
        }
    }

    @Test(arguments: [(2, 420.0), (2, 900.0), (8, 420.0), (8, 900.0)])
    func severalVideosAndPicturesFitTheRow(videos: Int, width: Double) async throws {
        let f = fixture()
        defer { f.cleanup() }
        var attachments: [ImageAttachment] = []
        for n in 0..<videos { attachments.append(try video(f, name: "v\(n).mp4", moments: 6)) }
        let png = ComposerImageTests.png(width: 200, height: 150)
        for n in 0..<2 {
            let file = try f.store.save(png, ext: "png", chatID: f.chat)
            attachments.insert(ImageAttachment(name: "p\(n).png", file: file, pixelWidth: 200, pixelHeight: 150, byteCount: 1), at: n)
        }
        let blockID = f.host.log.appendUser("look", images: attachments)
        let window = try sizedWindow(f.host, width: width)
        try await window.runUntil { present(window, "clip-frame-\(ClipKey.attachment(attachments.last!.id).text)-0") }
        for _ in 0..<5 { window.tick() }
        try expectInside(window, blockID: blockID, width: width, "\(videos) videos at \(width)")
        // Videos stack one under the other.
        let tops = try attachments.filter { $0.clip != nil }.map { try window.element(identifier: "video-\($0.id.uuidString)").frame.origin.y.value }
        #expect(tops == tops.sorted() && Set(tops).count == tops.count, "one video under the other")
    }

    /// A step of `watch_video` with stored frames, as a finished call.
    private func addWatchStep(_ f: Fixture, moments: Int) throws -> String {
        let png = ComposerImageTests.png(width: 320, height: 180)
        var list: [VideoMoment] = []
        for i in 0..<moments {
            let a = try f.store.save(png, ext: "png", chatID: f.chat)
            list.append(VideoMoment(seconds: Double(i) * 2, files: [a], startsScene: i == 0))
        }
        let id = f.host.log.appendToolCall(call(["path": .string("demo.mp4")]))
        f.host.log.updateTool(id) {
            $0.status = .done
            $0.clip = VideoClip(seconds: Double(moments) * 2, start: 0, end: Double(moments) * 2, moments: list)
        }
        return id
    }

    /// A composer that is several lines tall puts a large bottom margin on the transcript's scroller; it must not push the frames of a
    /// strip out of its row (it once drew them over the step's title).
    @Test(arguments: [(420.0, true), (420.0, false), (900.0, true), (900.0, false)])
    func framesStayInsideTheStripWithATallComposer(width: Double, userMessage: Bool) async throws {
        let f = fixture()
        defer { f.cleanup() }
        let key: String
        if userMessage {
            let v = try video(f, moments: 12)
            _ = f.host.log.appendUser("look", images: [v])
            key = ClipKey.attachment(v.id).text
        } else {
            let id = try addWatchStep(f, moments: 12)
            key = ClipKey.call(try #require(f.host.log.blocks.compactMap { b -> String? in
                if case .tool(let blockID, let r) = b, blockID == id { r.call.id } else { nil } }.first)).text
        }
        let tall = (1...9).map { "line \($0)" }.joined(separator: "\n")
        f.host.ui.composer.replaceDraft(tall, caret: tall.count)
        let window = try sizedWindow(f.host, width: width)
        try await window.runUntil { present(window, "clip-frame-\(key)-0") }
        for _ in 0..<60 { window.tick(); try await Task.sleep(for: .milliseconds(5)) }
        let bar = try window.element(identifier: "composer.bar").frame
        #expect(bar.size.height.value > 120, "the composer is tall: \(bar.size.height.value)")
        let box = try window.element(identifier: "clip-strip-\(key)").frame
        let frames = try window.elements(where: { $0.identifier?.hasPrefix("clip-frame-\(key)-") ?? false })
        #expect(frames.count >= 2)
        for frame in frames {
            let g = frame.frame
            #expect(g.origin.y.value >= box.origin.y.value - 0.5, "\(frame.identifier ?? "") starts at \(g.origin.y.value), above its strip at \(box.origin.y.value)")
            #expect(g.origin.y.value + g.size.height.value <= box.origin.y.value + box.size.height.value + 0.5,
                    "\(frame.identifier ?? "") ends below its strip")
        }
    }

    @Test func picturesAloneStaySideBySide() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let png = ComposerImageTests.png(width: 200, height: 150)
        var list: [ImageAttachment] = []
        for n in 0..<3 {
            let file = try f.store.save(png, ext: "png", chatID: f.chat)
            list.append(ImageAttachment(name: "p\(n).png", file: file, pixelWidth: 200, pixelHeight: 150, byteCount: 1))
        }
        _ = f.host.log.appendUser("look", images: list)
        let window = try sizedWindow(f.host, width: 900)
        try await window.runUntil { present(window, "image-thumb-\(list[2].id.uuidString)") }
        let ys = try list.map { try window.element(identifier: "image-thumb-\($0.id.uuidString)").frame.origin.y.value }
        let xs = try list.map { try window.element(identifier: "image-thumb-\($0.id.uuidString)").frame.origin.x.value }
        #expect(Set(ys).count == 1 && xs == xs.sorted())
    }

    // MARK: - Opening a chat

    @Test func openingAChatWithVideosMakesNoScaledCopies() async throws {
        let r = try await WatchVideoTurnTests.rig { _ in [] }
        defer { await r.finish() }
        let store = r.f.app.attachmentStore
        let png = ComposerImageTests.png(width: 640, height: 360)
        var keys: [ClipKey] = []
        for n in 0..<4 {
            var list: [VideoMoment] = []
            for i in 0..<32 {
                let a = try store.save(png, ext: "png", chatID: r.session.id), b = try store.save(png, ext: "png", chatID: r.session.id)
                list.append(VideoMoment(seconds: Double(i) * 2, files: [a, b], startsScene: i == 0))
            }
            let clip = VideoClip(seconds: 64, start: 0, end: 64, moments: list)
            let video = ImageAttachment(name: "v\(n).mp4", file: list[0].files[0], pixelWidth: 640, pixelHeight: 360, byteCount: 1, clip: clip)
            _ = r.session.log.appendUser("m\(n)", images: [video])
            keys.append(.attachment(video.id))
        }
        let before = r.session.imageContextPasses
        let clock = ContinuousClock()
        // A heartbeat on the main actor: the longest gap between beats is the longest the main actor was kept busy.
        var worstGap = Duration.zero
        let beat = Task { @MainActor in
            var last = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
                worstGap = max(worstGap, clock.now - last)
                last = clock.now
            }
        }
        let start = clock.now
        let window = try sessionWindow(r.session)
        try await window.runUntil { keys.allSatisfy { r.session.ui.clips.strips[$0] != nil } && r.session.ui.clips.isSettled }
        let total = clock.now - start
        beat.cancel()
        let passes = r.session.imageContextPasses - before
        print("OPEN-CHAT passes=\(passes) total=\(total) worstMainGap=\(worstGap)")
        #expect(passes <= 1, "opening planned \(passes) times")
        for key in keys { #expect(r.session.ui.clips.strips[key]?.frames.count == 32) }
    }
}
