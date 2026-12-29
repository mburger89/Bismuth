import BismuthBrowse
import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

@MainActor @Observable
private final class GapsHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    var cardState = TaskCardState()

    func setPictureHidden(_ blockID: String, hidden: Bool) { log.setPictureHidden(blockID, hidden) }
    func send(_ text: String) { _ = log.appendUser(text, images: []) }
    func stop() {}
    /// Cuts the chat to its first message, as Answer again does to a long last reply.
    func rerunLast() {
        log.truncate(after: log.blocks[0].id)
    }
    func edit(_ userBlockID: String, newText: String) {}
    /// What the phone does: a cut made outside the transcript.
    func cut(to count: Int) { log.truncate(after: log.blocks[count - 1].id) }
}

/// The last places where the app differed from its drawings.
@MainActor
@Suite struct DrawingGapsTests {
    private func window(_ host: GapsHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func element(_ window: TestWindow, _ id: String) -> TestElement? { try? window.element(identifier: id) }
    private func present(_ window: TestWindow, _ id: String) -> Bool { element(window, id) != nil }
    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> { try window.element(identifier: id).frame }

    private func settle(_ window: TestWindow) async throws {
        for _ in 0..<6 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The element stands above the message box and inside the window.
    private func seen(_ window: TestWindow, _ label: String) throws -> Bool {
        let shown = try window.element(label: label)
        let bar = try frame(window, "composer.bar")
        return shown.visibleFrame.size.height.value > 0 && shown.frame.minY.value >= 0
            && shown.frame.maxY.value <= bar.minY.value + 0.5
    }

    // MARK: - Where a chat starts

    @Test func aShortChatStartsAtTheTopAndASentMessageIsSeen() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("first", images: [])
        let window = try window(host)
        try await settle(window)
        #expect(try window.element(label: "first").frame.minY.value < 80)
        _ = host.log.appendUser("second", images: [])
        try await settle(window)
        #expect(try seen(window, "second"))
    }

    @Test func aLongChatOpensAtItsEnd() async throws {
        let host = GapsHost()
        for i in 0..<60 { _ = host.log.appendUser("message \(i)", images: []) }
        let window = try window(host)
        try await settle(window)
        #expect(try seen(window, "message 59"))
    }

    @Test func aChatStaysAtItsEndAsItGrowsPastTheWindow() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("go", images: [])
        let window = try window(host)
        try await settle(window)
        for i in 0..<40 {
            _ = host.log.appendUser("line \(i)", images: [])
            window.tick()
            if i % 5 == 4 {
                try await settle(window)
                #expect(try seen(window, "line \(i)"), "line \(i)")
            }
        }
    }

    private func scroll(_ window: TestWindow, _ delta: Float) async throws {
        window.scroll(at: Point(x: Pixels(400), y: Pixels(200)), byDeltaX: 0, deltaY: delta)
        try await settle(window)
    }

    /// Up, away from the end, and back down to it: MetalUI lets go of the end on the way.
    private func scrollUpAndBack(_ window: TestWindow) async throws {
        try await scroll(window, 100)
        try await scroll(window, -20_000)
    }

    private func words(_ count: Int) -> String { (0..<count).map { "paragraph \($0)" }.joined(separator: "\n\n") }

    /// The chat grows past the window, and its end must stay in view.
    private func growsInSight(_ host: GapsHost, _ window: TestWindow) async throws {
        for i in 0..<30 {
            _ = host.log.appendUser("line \(i)", images: [])
            window.tick()
        }
        try await settle(window)
        #expect(try seen(window, "line 29"))
    }

    private func longReply(_ host: GapsHost) {
        _ = host.log.appendUser("go", images: [])
        host.log.beginReply(modelName: "m")
        host.log.applyPiece(words(40))
        host.log.finishReply(nil)
    }

    @Test func closingAStepSoTheChatFitsStillFollows() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("go", images: [])
        host.log.beginReply(modelName: "m")
        let id = tool(host, "run_shell", ["command": .string("ls")], call: "c") {
            $0.result = (0..<80).map { "row \($0)" }.joined(separator: "\n")
        }
        host.ui.overrides[id] = false
        _ = host.log.appendUser("thanks", images: [])
        let window = try window(host)
        try await settle(window)
        try await scrollUpAndBack(window)
        // The header is above the view by now.
        host.ui.overrides[id] = true
        try await settle(window)
        #expect(try window.element(label: "go").frame.minY.value < 80, "the chat fits")
        try await growsInSight(host, window)
    }

    @Test func thinkingThatFoldsByItselfStillFollows() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("go", images: [])
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("<think>" + words(40))
        let window = try window(host)
        try await settle(window)
        try await scrollUpAndBack(window)
        host.log.applyPiece("</think>Done.")
        try await settle(window)
        #expect(try window.element(label: "go").frame.minY.value < 80, "the chat fits")
        try await growsInSight(host, window)
    }

    @Test func aLargerWindowStillFollows() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("go", images: [])
        for i in 0..<10 { _ = host.log.appendUser("message \(i)", images: []) }
        let window = try window(host)
        window.resize(to: Size(width: Pixels(800), height: Pixels(300)))
        try await settle(window)
        try await scrollUpAndBack(window)
        window.resize(to: Size(width: Pixels(800), height: Pixels(900)))
        try await settle(window)
        #expect(try window.element(label: "go").frame.minY.value < 80, "the chat fits")
        try await growsInSight(host, window)
    }

    @Test func sendingALongDraftStillFollows() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("go", images: [])
        for i in 0..<5 { _ = host.log.appendUser("message \(i)", images: []) }
        host.ui.composer.host = host
        let window = try window(host)
        try await settle(window)
        // Past the box's eight lines, and short enough that the chat with the sent message still fits.
        host.ui.composer.replaceDraft(lines(9), caret: 0)
        try await settle(window)
        try await scrollUpAndBack(window)
        host.ui.composer.send()
        try await settle(window)
        #expect(try window.element(label: "go").frame.minY.value < 80, "the chat fits")
        try await growsInSight(host, window)
    }

    @Test func aCutFromOutsideStillFollows() async throws {
        let host = GapsHost()
        longReply(host)
        let window = try window(host)
        try await settle(window)
        try await scrollUpAndBack(window)
        host.cut(to: 1)
        try await settle(window)
        try await growsInSight(host, window)
    }

    @Test func answeringAgainStillFollows() async throws {
        let host = GapsHost()
        longReply(host)
        let window = try window(host)
        try await settle(window)
        try await scrollUpAndBack(window)
        try window.click(window.element(identifier: "rerun"))
        try await settle(window)
        try await growsInSight(host, window)
    }

    @Test func aReaderWhoScrolledUpKeepsTheirPlace() async throws {
        let host = GapsHost()
        for i in 0..<60 { _ = host.log.appendUser("message \(i)", images: []) }
        let window = try window(host)
        try await settle(window)
        try await scroll(window, 300)
        let before = try window.element(label: "message 50").frame.minY
        _ = host.log.appendUser("news", images: [])
        try await settle(window)
        #expect(try window.element(label: "message 50").frame.minY == before)
    }

    @Test func aChatExactlyAsHighAsTheViewDoesNotScroll() async throws {
        let host = GapsHost()
        _ = host.log.appendUser("only", images: [])
        let window = try window(host)
        try await settle(window)
        let before = try window.element(label: "only").frame.minY
        for delta: Float in [200, -200] {
            try await scroll(window, delta)
            #expect(try window.element(label: "only").frame.minY == before)
        }
    }

    @Test func theFirstFrameOfAShortChatIsAlreadyAtTheTop() throws {
        let host = GapsHost()
        _ = host.log.appendUser("first", images: [])
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #expect(try window.element(label: "first").frame.minY.value < 80)
    }

    // MARK: - The message box changing height

    private func lines(_ count: Int) -> String { (0..<count).map { "row \($0)" }.joined(separator: "\n") }

    private func shortChat() -> GapsHost {
        let host = GapsHost()
        _ = host.log.appendUser("first", images: [])
        host.ui.composer.host = host
        return host
    }

    private func firstTop(_ window: TestWindow) throws -> Float { try window.element(label: "first").frame.minY.value }

    @Test func aNewLineInTheBoxDoesNotMoveAShortChat() async throws {
        let host = shortChat()
        let window = try window(host)
        try await settle(window)
        let before = try firstTop(window)
        host.ui.composer.replaceDraft(lines(2), caret: 0)
        window.tick()
        #expect(try firstTop(window) == before)
    }

    @Test func sendingALongDraftDoesNotPushAShortChatDown() async throws {
        let host = shortChat()
        let window = try window(host)
        host.ui.composer.replaceDraft(lines(10), caret: 0)
        try await settle(window)
        let before = try firstTop(window)
        host.ui.composer.send()
        window.tick()
        #expect(try firstTop(window) == before)
    }

    @Test func aShortChatWithASavedDraftOpensInPlace() async throws {
        let host = shortChat()
        host.ui.composer.replaceDraft(lines(10), caret: 0)
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        let shown = try firstTop(window)
        try await settle(window)
        #expect(try firstTop(window) == shown)
    }

    @Test func aLongChatStaysLazy() async throws {
        let host = GapsHost()
        for i in 0..<400 { _ = host.log.appendUser("message \(i)", images: []) }
        let window = try window(host)
        try await settle(window)
        #expect((try? window.element(label: "message 0")) == nil)
        #expect(try seen(window, "message 399"))
    }

    // MARK: - Steps with pictures

    private func tool(_ host: GapsHost, _ name: String, _ arguments: [String: JSONValue] = [:], call: String,
                      _ change: (inout ToolBlockRecord) -> Void = { _ in }) -> String {
        let id = host.log.appendToolCall(ToolCall(id: call, name: name, arguments: arguments))
        host.log.updateTool(id) { $0.status = .done; change(&$0) }
        return id
    }

    private var clip: VideoClip {
        VideoClip(seconds: 80, start: 0, end: 80, moments: (0..<8).map {
            VideoMoment(seconds: Double($0) * 10, files: ["f\($0).png"], startsScene: true)
        })
    }

    @Test func framesStandUnderTheirRowAtTheColumnsEdge() async throws {
        let host = GapsHost()
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("<think>hm</think>")
        let watch = tool(host, "watch_video", ["path": .string("/a.mov")], call: "c1") { $0.clip = clip }
        let shell = tool(host, "run_shell", ["command": .string("ls")], call: "c2")
        let thinking = host.log.blocks[0].id
        let window = try window(host)
        try await window.runUntil { present(window, "clip-strip-c-c1") }
        try await settle(window)
        let first = try frame(window, "block-\(thinking)"), chip = try frame(window, "block-\(watch)")
        let after = try frame(window, "block-\(shell)"), strip = try frame(window, "clip-strip-c-c1")
        #expect(chip.minY == first.minY && after.minY == first.minY, "the chips share their line")
        #expect(abs(strip.minX.value - first.minX.value - 8) < 0.5, "\(strip.minX) \(first.minX)")
        #expect(strip.minY.value >= chip.maxY.value)
        #expect(strip.maxX.value + 8 <= first.minX.value + BubbleMetrics.limit(column: 760) + 0.5)
        // Hide stands on the line with the times, not under it.
        let hide = try window.element(identifier: "clip-hide-\(watch)")
        #expect(hide.label == "Hide")
        #expect(hide.frame.maxY.value <= strip.maxY.value + 0.5 && hide.frame.minY.value >= strip.maxY.value - 20)
        #expect(hide.frame.maxX.value <= strip.maxX.value + 0.5)
        try window.focus(hide)
        #expect(try window.element(identifier: "clip-hide-\(watch)").isFocused)
    }

    @Test func aStepPictureStandsUnderItsRowAtTheColumnsEdge() async throws {
        let host = GapsHost()
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("<think>hm</think>")
        let read = tool(host, "read_file", ["path": .string("/a.png")], call: "c1") { $0.snapshotFile = "k.png" }
        let window = try window(host)
        try await window.runUntil { present(window, "snapshot-\(read)") }
        try await settle(window)
        let first = try frame(window, "block-\(host.log.blocks[0].id)"), chip = try frame(window, "block-\(read)")
        let picture = try frame(window, "snapshot-\(read)")
        #expect(chip.minY == first.minY)
        #expect(abs(picture.minX.value - first.minX.value) < 0.5)
        #expect(picture.minY.value >= chip.maxY.value)
    }

    // MARK: - Pages as one chip

    private func page(_ host: GapsHost, _ n: Int, status: ToolStatus = .done,
                      _ change: (inout ToolBlockRecord) -> Void = { _ in }) -> String {
        tool(host, "web_open", ["url": .string("https://mill.example/\(n)")], call: "p\(n)") {
            $0.status = status
            $0.url = "https://mill.example/\(n)"
            change(&$0)
        }
    }

    @Test func finishedPagesBecomeOneChip() async throws {
        let host = GapsHost()
        let failed = page(host, 0, status: .failed)
        let pages = (1...4).map { page(host, $0) }
        let window = try window(host)
        let group = "pages-\(pages[0])"
        try await window.runUntil { present(window, group) }
        #expect(try window.element(identifier: group).label == "4 pages, closed")
        #expect(pages.allSatisfy { !present(window, "block-header-\($0)") })
        #expect(present(window, "block-header-\(failed)"))
        #expect(try frame(window, group).minY == frame(window, "block-\(failed)").minY)
        #expect(pages.allSatisfy { !present(window, "open-in-safari-\($0)") })
        #expect(!present(window, "open-in-safari-\(failed)"))

        try window.click(window.element(identifier: group))
        try await window.runUntil { present(window, "block-header-\(pages[3])") }
        #expect(try window.element(identifier: group).label == "4 pages, open")
        #expect(!present(window, "open-in-safari-\(pages[1])"))
        try window.click(window.element(identifier: "block-header-\(pages[1])"))
        try await window.runUntil { present(window, "open-in-safari-\(pages[1])") }

        try window.click(window.element(identifier: group))
        try await window.runUntil { !present(window, "block-header-\(pages[1])") }
        #expect(try window.element(identifier: group).label == "4 pages, closed")
        #expect(!present(window, "open-in-safari-\(pages[1])"))
    }

    @Test func aSinglePageKeepsItsName() async throws {
        let host = GapsHost()
        let id = page(host, 1)
        let window = try window(host)
        try await window.runUntil { present(window, "block-header-\(id)") }
        #expect(!present(window, "pages-\(id)"))
        #expect(!present(window, "open-in-safari-\(id)"))
        try window.click(window.element(identifier: "block-header-\(id)"))
        try await window.runUntil { present(window, "open-in-safari-\(id)") }
    }

    private func items(_ host: GapsHost, open: Set<String> = [], group: Set<String> = []) -> [StepItem] {
        StepItem.items(host.log.blocks, groupOpen: { group.contains($0) }, stepOpen: { open.contains($0) })
    }

    @Test(arguments: [ToolStatus.running, .awaitingApproval, .waitingForBrowser, .failed, .stopped])
    func anUnfinishedPageIsNotFoldedIn(status: ToolStatus) {
        let host = GapsHost()
        _ = page(host, 1)
        _ = page(host, 2, status: status)
        _ = page(host, 3)
        #expect(items(host).allSatisfy { !$0.isGroup })
    }

    @Test func pagesFoldWithTheirPicturesAndSearchesStay() {
        let host = GapsHost()
        _ = tool(host, "web_search", ["query": .string("a")], call: "s1")
        _ = tool(host, "web_search", ["query": .string("b")], call: "s2")
        let ids = [page(host, 1) { $0.snapshotFile = "k.png" }, page(host, 2) { $0.snapshotFile = "k.png" }]
        #expect(items(host).map(\.id).suffix(1) == ["pages-\(ids[0])"])
        #expect(items(host).count == 3)
        // Opened, each shows its picture again.
        #expect(items(host, group: [ids[0]]).map(\.id).suffix(4)
            == ["chip-\(ids[0])", "pictures-\(ids[0])", "chip-\(ids[1])", "pictures-\(ids[1])"])
    }

    @Test func aSinglePageKeepsItsPicture() {
        let host = GapsHost()
        let id = page(host, 1) { $0.snapshotFile = "k.png" }
        #expect(items(host).map(\.id) == ["chip-\(id)", "pictures-\(id)"])
    }

    @Test func aPageThePersonOpenedStaysOutByItself() {
        let host = GapsHost()
        let ids = [page(host, 1), page(host, 2), page(host, 3)]
        #expect(items(host, open: [ids[1]]).map(\.id) == ["pages-\(ids[0])", "chip-\(ids[1])"])
        #expect(items(host, open: [ids[1]], group: [ids[0]]).count == 4)
    }

    /// The first page's picture goes into the chip as the second page finishes.
    @Test func aReaderWhoScrolledUpKeepsTheirPlaceAsPagesFold() async throws {
        let host = GapsHost()
        for i in 0..<40 { _ = host.log.appendUser("message \(i)", images: []) }
        host.log.beginReply(modelName: "m")
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-gaps-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = UUID(), store = SnapshotStore(root: folder)
        _ = try store.save(ComposerImageTests.png(width: 40, height: 30), chatID: chat, blockID: "k", fileExtension: "png")
        host.ui.snapshots.configure(store: store, chatID: chat)
        let first = page(host, 1) { $0.snapshotFile = "k.png" }
        let window = try window(host)
        try await window.runUntil { host.ui.snapshots.bitmaps[first] != nil }
        try await settle(window)
        try await scroll(window, 400)
        let before = try window.element(label: "message 30").frame.minY
        let second = page(host, 2)
        try await settle(window)
        #expect(items(host).contains { $0.id == "pages-\(first)" }, "\(second)")
        #expect(try window.element(label: "message 30").frame.minY == before)
    }

    // MARK: - Popovers

    /// The drawings' panel: 378 wide with 6 around the rows, corners of 12.
    @Test func theModelsPopoverHasTheDrawingsPaddingAndCorners() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(778))) { rootView(app: f.app) }
            window.tick()
            try window.click(window.element(identifier: "model-picker"))
            try await window.runUntil { present(window, "model-picker-list") }
            try await settle(window)
            let list = try frame(window, "model-picker-list")
            #expect(list.size.width.value == 366)
            #expect(window.allRects.contains {
                $0.cornerRadii.topLeft == 12 && $0.bounds.size.width == list.size.width.value + 12
                    && $0.bounds.origin.x == list.minX.value - 6
            })
        }
    }

    // MARK: - Trash cans

    @Test func takingOffAListIsATrashCanThatSaysWhatItDid() {
        #expect(HelpIcon.takeOff.symbol == "trash")
        #expect(HelpIcon.takeOff.words == "Take off this list")
    }
}
