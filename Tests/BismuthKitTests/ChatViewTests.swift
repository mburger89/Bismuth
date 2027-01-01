import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A scripted host: the log is driven by the test, actions are recorded.
@MainActor @Observable
final class StubHost: ChatHost {
    var day = 0
    var cardState = TaskCardState()
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    var sent: [String] = []
    var stops = 0
    var reruns = 0
    var edits: [(id: String, text: String)] = []

    func send(_ text: String) { sent.append(text) }
    func stop() { stops += 1 }
    func rerunLast() { reruns += 1 }
    func edit(_ userBlockID: String, newText: String) { edits.append((userBlockID, newText)) }
}

@MainActor
@Suite struct ChatViewTests {
    private func window(_ host: StubHost) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    private func present(_ window: TestWindow, label: String) throws -> Bool {
        (try? window.element(label: label)) != nil
    }

    @Test func showsUserAndAssistantText() async throws {
        let host = StubHost()
        host.log.appendUser("hello there")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Hi, how can I help?")
        let window = try window(host)
        try await window.runUntil { try present(window, label: "hello there") && present(window, label: "Hi, how can I help?") }
    }

    @Test func thinkingRowCollapsedByDefaultAfterAnswerStarts() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("<think>pondering deeply")
        let window = try window(host)
        // Expanded while it is the last block: its text shows.
        try await window.runUntil { try present(window, label: "pondering deeply") }
        host.log.applyPiece("</think>The answer")
        // Collapsed once an answer follows: the header stays, the text goes.
        try await window.runUntil { try present(window, label: "The answer") && !present(window, label: "pondering deeply") }
        _ = try window.element(identifier: "block-header-t2")
    }

    @Test func returnSendsAndClearsDraft() async throws {
        let host = StubHost()
        let window = try window(host)
        try window.typeText("hello", into: window.element(identifier: "composer"))
        window.typeKey(.return)
        try await window.runUntil { host.sent == ["hello"] }
        #expect(host.ui.composer.draft.isEmpty)
    }

    @Test func shiftReturnInsertsNewline() async throws {
        let host = StubHost()
        let window = try window(host)
        try window.typeText("a", into: window.element(identifier: "composer"))
        window.typeKey(.return, modifierFlags: .shift)
        window.typeText("b")
        try await window.runUntil { host.ui.composer.draft == "a\nb" }
        #expect(host.sent.isEmpty)
    }

    @Test func escapeStopsWhileGenerating() async throws {
        let host = StubHost()
        let window = try window(host)
        try window.typeText("x", into: window.element(identifier: "composer"))
        window.typeKey(.escape)
        window.tick()
        #expect(host.stops == 0, "nothing to stop while idle")
        host.isGenerating = true
        window.tick()
        window.typeKey(.escape)
        try await window.runUntil { host.stops == 1 }
    }

    @Test func streamingAppendRebuildsOnlyLastRow() async throws {
        let host = StubHost()
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("word ")
        let window = try window(host)
        let cache = host.ui.markdownCache
        for i in 0..<200 {
            host.log.applyPiece("w\(i) ")
            window.tick()
        }
        #expect(cache.parseCount == 1)
        #expect(cache.appendCount >= 100)
    }

    @Test func noticeRowShowsErrorText() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.failReply("Engine crashed badly")
        let window = try window(host)
        try await window.runUntil { try present(window, label: "Engine crashed badly") }
    }

    @Test func editResubmitsChangedText() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { (try? window.element(identifier: "edit-u1")) != nil }
        try window.click(window.element(identifier: "edit-u1"))
        try await window.runUntil { (try? window.element(identifier: "edit-field-u1")) != nil }
        host.ui.editDraft = "hello again"
        window.tick()
        try await window.runUntil { (try? window.element(identifier: "edit-save-u1")) != nil }
        try window.click(window.element(identifier: "edit-save-u1"))
        try await window.runUntil { !host.edits.isEmpty }
        #expect(host.edits.first?.id == "u1")
        #expect(host.edits.first?.text == "hello again")
    }

    @Test func editorClosesWhenGenerationStarts() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { (try? window.element(identifier: "edit-u1")) != nil }
        try window.click(window.element(identifier: "edit-u1"))
        try await window.runUntil { (try? window.element(identifier: "edit-field-u1")) != nil }
        host.isGenerating = true
        try await window.runUntil { (try? window.element(identifier: "edit-field-u1")) == nil }
        #expect(host.ui.editingID == "u1")
    }

    @Test func rerunCallsHost() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("An answer")
        let window = try window(host)
        try await window.runUntil { (try? window.element(identifier: "rerun")) != nil }
        try window.click(window.element(identifier: "rerun"))
        try await window.runUntil { host.reruns == 1 }
    }

    /// Thinking is one of the model's settings; the composer has no switch of its own.
    @Test func composerHasNoThinkingToggle() async throws {
        let window = try window(StubHost())
        _ = try window.element(identifier: "composer")
        #expect((try? window.element(identifier: "thinking-toggle")) == nil)
    }

    // MARK: Bubbles

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func width(_ window: TestWindow, _ id: String) throws -> Float {
        Float(try window.element(identifier: id).frame.size.width.value)
    }

    private func sized(_ host: StubHost, width: Float) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return window
    }

    @Test func aTimeRowArrivesWithItsTime() async throws {
        let host = StubHost()
        host.log = ChatLog(blocks: [.user(id: "u1", text: "hello")])
        host.log.restoreTimes([:], thinkingSeconds: [:])
        let window = try window(host)
        try await window.runUntil { has(window, "block-u1") }
        #expect(!has(window, "time-u1"))
        host.log.restoreTimes(["u1": Date()], thinkingSeconds: [:])
        try await window.runUntil { has(window, "time-u1") }
        #expect(try window.element(identifier: "time-u1").frame.maxY.value <= window.element(identifier: "block-u1").frame.minY.value)
    }

    @Test func theLastBubbleOfARunHasTheSmallCorner() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .user(id: "u2", text: "b"),
                                   .thinking(id: "t1", text: "x"), .assistantText(id: "a1", text: "one\n\ntwo", modelName: "m"),
                                   .user(id: "u3", text: "c"), .assistantText(id: "a2", text: "three", modelName: "m")]
        let rows = TranscriptRow.rows(blocks, cache: MarkdownCache(), rerunAfter: "a2")
        let places = TranscriptRow.places(rows)
        let tails = zip(rows, places).filter { $0.1.lastOfRun }.map(\.0.id)
        #expect(tails == ["u2", "a1-md1", "u3", "a2"])
    }

    @Test func rowsOfARunSitCloserThanRuns() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "a"), .assistantText(id: "a1", text: "one\n\ntwo", modelName: "m")]
        let rows = TranscriptRow.rows(blocks, cache: MarkdownCache(), times: ["u1": Date()])
        #expect(rows.map(\.id) == ["time-u1", "u1", "a1", "a1-md1"])
        #expect(TranscriptRow.places(rows).map(\.top) == [0, 10, 12, 0])
    }

    @Test func aStreamedWordRebuildsOneRow() async throws {
        let host = StubHost()
        longChat(host, count: 3)
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("first\n\nsecond ")
        let window = try window(host)
        for _ in 0..<3 { window.tick() }
        var before = (ReplyPiece.buildCount, UserBubble.buildCount)
        for i in 0..<20 {
            host.log.applyPiece("w\(i) ")
            window.tick()
        }
        #expect(ReplyPiece.buildCount - before.0 == 20)
        #expect(UserBubble.buildCount == before.1)
        before = (ReplyPiece.buildCount, UserBubble.buildCount)
        host.log.applyPiece("\n\nthird")
        window.tick()
        // The new bubble, and the one that was last: it loses the small corner.
        #expect(ReplyPiece.buildCount - before.0 == 2)
        #expect(UserBubble.buildCount == before.1)
    }

    /// Settled code bubbles stay retained: they add nothing to what a streamed word costs.
    @Test func codeBlocksAboveDoNotMakeAWordDearer() throws {
        func cost(codeBlocks: Int) throws -> Int {
            let host = StubHost()
            host.log.appendUser("q")
            host.log.beginReply(modelName: "m")
            for i in 0..<6 { host.log.applyPiece(i < codeBlocks ? "```\nlet a = \(i)\n```\n\n" : "paragraph \(i)\n\n") }
            host.isGenerating = true
            host.log.applyPiece("tail ")
            let window = try sized(host, width: 800)
            for i in 0..<3 {
                host.log.applyPiece("w\(i) ")
                window.tick()
            }
            return window.lastFrameWork.elementRequests
        }
        #expect(try cost(codeBlocks: 5) == cost(codeBlocks: 0))
    }

    /// The dearest frame while a reply gains lines, below `chips` chips and, open, a card of `steps` steps.
    private func dearest(chips: Int = 0, steps: Int? = nil) throws -> Int {
        let host = StubHost()
        host.log.appendUser("q")
        for i in 0..<chips {
            let id = host.log.appendToolCall(ToolCall(id: "c\(i)", name: "run_shell", arguments: ["command": .string("make \(i)")]))
            host.log.updateTool(id) { $0.status = .done; $0.result = "r" }
        }
        if let steps {
            host.cardState.record(TaskCard(goal: CardLine(text: "g", by: .model),
                                           plan: (0..<steps).map { PlanItem(text: "s\($0)", status: .todo) }), after: nil)
            host.ui.cardExpanded = true
        }
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("tail ")
        let window = try sized(host, width: 800)
        for _ in 0..<4 { window.tick() }
        var most = 0
        for i in 0..<33 {
            host.log.applyPiece("streamed\(i) ")
            window.tick()
            // The first words settle what the window's appearing left.
            if i >= 3 { most = max(most, window.lastFrameWork.elementRequests) }
        }
        return most
    }

    /// Chips in view above a streaming reply add nothing to what a word costs, also the word that starts a line.
    @Test func chipsAboveDoNotMakeAWordDearer() throws {
        let one = try dearest(chips: 1), many = try dearest(chips: 24)
        print("MEASURE dearest frame, chips 1 / 24:", one, many)
        #expect(many <= one)
    }

    /// Nor does an open card with no field in use.
    @Test func anOpenCardDoesNotMakeAWordDearer() throws {
        let none = try dearest(), goal = try dearest(steps: 0), four = try dearest(steps: 4), eight = try dearest(steps: 8)
        print("MEASURE dearest frame, no card / goal / 4 steps / 8 steps:", none, goal, four, eight)
        #expect(eight <= none + 3)
    }

    @Test func repliesTakeTheBubbleLimitAndNarrowWithTheWindow() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("short\n\n```\n" + String(repeating: "long ", count: 80) + "\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |")
        let wide = try sized(host, width: 900)
        try await wide.runUntil { has(wide, "block-a2") }
        // Three quarters of the 860 pt column.
        #expect(try width(wide, "block-a2") == 645)
        #expect(try width(wide, "block-a2-md1") == 645)
        #expect(try width(wide, "block-a2-md2") == 645)
        #expect(try width(wide, "bubble-u1") < 100, "a sent bubble hugs its text")
        let narrow = try sized(host, width: 420)
        try await narrow.runUntil { has(narrow, "block-a2") }
        #expect(try width(narrow, "block-a2") == 380)
        #expect(try width(narrow, "block-a2-md1") == 380)
    }

    @Test func aLongSentMessageStopsAtTheBubbleLimit() async throws {
        let host = StubHost()
        host.log.appendUser(String(repeating: "many words here ", count: 30))
        let window = try sized(host, width: 900)
        try await window.runUntil { has(window, "bubble-u1") }
        #expect(try width(window, "bubble-u1") <= 645)
        #expect(try width(window, "bubble-u1") > 600)
        let bubble = try window.element(identifier: "bubble-u1").frame
        #expect(abs(Float(bubble.maxX.value) - 880) < 1, "on the right, one margin in")
    }

    @Test func codeInABubbleCanBeCopied() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("```\nlet a = 1\n```")
        let window = try window(host)
        try await window.runUntil { has(window, "copy-code-a2-0-0") }
        #expect(try window.element(identifier: "copy-code-a2-0-0").label == "Copy code")
        try window.click(window.element(identifier: "copy-code-a2-0-0"))
        #expect(window.platformWindow.clipboard == "let a = 1")
        try await window.runUntil { (try? window.element(label: "Copied")) != nil }
    }

    /// How much of the Edit icon is drawn.
    private func editOpacity(_ window: TestWindow) throws -> Float {
        let frame = try window.element(identifier: "edit-u1").frame
        return window.allImages.filter {
            $0.bounds.origin.x >= frame.minX.value && $0.bounds.origin.x < frame.maxX.value
                && $0.bounds.origin.y >= frame.minY.value && $0.bounds.origin.y < frame.maxY.value
        }.map(\.opacity).max() ?? 0
    }

    @Test func editShowsWhilePointingAtTheMessage() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { has(window, "edit-u1") }
        #expect(try editOpacity(window) == 0)
        #expect(try window.element(identifier: "edit-u1").label == "Edit")
        try window.hover(window.element(identifier: "bubble-u1"))
        window.tick()
        #expect(try editOpacity(window) > 0)
        window.exitPointer()
        window.tick()
        #expect(try editOpacity(window) == 0)
    }

    @Test func editShowsWhileItHasTheKeyboard() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { has(window, "edit-u1") }
        try window.focus(window.element(identifier: "edit-u1"))
        window.tick()
        #expect(try window.element(identifier: "edit-u1").isFocused)
        #expect(try editOpacity(window) > 0)
    }

    @Test func editIsAnAccessibilityActionOfTheMessage() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { has(window, "bubble-u1") }
        let bubble = try window.element(identifier: "bubble-u1")
        #expect(window.platformWindow.simulateAccessibilityRequest(.customAction(bubble.id, 0)))
        try await window.runUntil { has(window, "edit-field-u1") }
        #expect(host.ui.editDraft == "hello")
    }

    @Test func noEditDuringAReply() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        host.isGenerating = true
        let window = try window(host)
        try await window.runUntil { has(window, "bubble-u1") }
        #expect(!has(window, "edit-u1"))
    }

    @Test func answerAgainStandsUnderTheLastReplyOnly() async throws {
        let host = StubHost()
        longChat(host, count: 2)
        let window = try window(host)
        try await window.runUntil { has(window, "rerun") }
        let rerun = try window.element(identifier: "rerun")
        #expect(rerun.label == "Answer again")
        let last = try window.element(label: "answer number 1").frame
        #expect(rerun.frame.minY.value >= last.maxY.value)
        host.log.appendUser("more")
        try await window.runUntil { !has(window, "rerun") }
    }

    @Test func aNewChatSaysWhatCanBeDoneInIt() async throws {
        let host = StubHost()
        let window = try window(host)
        try await window.runUntil { try present(window, label: "Write a message, or drop in a picture, a video or a file.") }
        host.log.appendUser("hi")
        try await window.runUntil { try !present(window, label: "Write a message, or drop in a picture, a video or a file.") }
    }

    // MARK: The chat island

    /// The chat inside an island one gutter in from the window's edges, as the window lays it out.
    private func islandWindow(_ host: StubHost, style: AppearanceStyle = .defaults, reduceTransparency: Bool = false) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) {
                ChatColumn(host: host, style: style).equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .island(style: style, identifier: "island.chat")
            }
            .padding(style.gutterInsets)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if reduceTransparency { window.setReduceTransparency(true) }
        window.tick()
        window.tick()
        return window
    }

    /// Edit keeps its place during a reply, so no sent message wraps anew when one starts or ends.
    @Test func aSentMessageKeepsItsRoomWhileAReplyRuns() async throws {
        let host = StubHost()
        host.log.appendUser(String(repeating: "a long message that has to wrap ", count: 8))
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("yes")
        let window = try sized(host, width: 420)
        try await window.runUntil { has(window, "edit-u1") }
        let idle = try window.element(identifier: "bubble-u1").frame
        host.isGenerating = true
        try await window.runUntil { !has(window, "edit-u1") }
        window.tick()
        #expect(try window.element(identifier: "bubble-u1").frame == idle)
    }

    private func picture(_ i: Int) -> ImageAttachment {
        ImageAttachment(name: "p\(i).png", file: "p\(i).png", pixelWidth: 800, pixelHeight: 600, byteCount: 1)
    }

    @Test(arguments: [Float(900), 420])
    func eightPicturesStayInsideTheirBubble(width: Float) async throws {
        let host = StubHost()
        let pictures = (0..<8).map(picture)
        host.log.appendUser("eight of them", images: pictures)
        let window = try sized(host, width: width)
        try await window.runUntil { has(window, "bubble-u1") }
        let bubble = try window.element(identifier: "bubble-u1").frame
        #expect(bubble.minX.value >= 0 && bubble.maxX.value <= width)
        for p in pictures {
            let frame = try window.element(identifier: "image-thumb-\(p.id.uuidString)").frame
            #expect(frame.minX.value >= bubble.minX.value - 0.5 && frame.maxX.value <= bubble.maxX.value + 0.5,
                    "picture \(p.name): \(frame) in \(bubble)")
        }
    }

    @Test func aFewPicturesStillHugThem() async throws {
        let host = StubHost()
        host.log.appendUser("", images: (0..<2).map(picture))
        let window = try sized(host, width: 900)
        try await window.runUntil { has(window, "bubble-u1") }
        // Two 120 pt placeholders, their gap and the padding around them.
        #expect(try width(window, "bubble-u1") < 280)
    }

    /// The day the host counts is an input of every time row, so "Today" is named again after midnight.
    @Test func aNewDayRedrawsTheTimes() async throws {
        let host = StubHost()
        host.log.appendUser("hello")
        let window = try window(host)
        try await window.runUntil { has(window, "time-u1") }
        let built = TimeRow.buildCount
        window.tick()
        #expect(TimeRow.buildCount == built)
        host.day += 1
        window.tick()
        #expect(TimeRow.buildCount > built)
    }

    @Test func aThematicBreakAloneHasNoBubble() async throws {
        let host = StubHost()
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("above\n\n---\n\nbelow")
        let rows = TranscriptRow.rows(host.log.blocks, cache: host.ui.markdownCache)
        let places = TranscriptRow.places(rows)
        #expect(rows.count == 3)
        #expect(places.map(\.lastOfRun) == [false, false, true])
        // Among text it is part of the bubble; alone it has none.
        #expect(places.map(\.joinedBelow) == [true, true, false])
        let alone = TranscriptRow.rows([.assistantText(id: "r", text: "---", modelName: "m")], cache: MarkdownCache())
        #expect(TranscriptRow.places(alone).map(\.lastOfRun) == [false])
        let window = try window(host)
        try await window.runUntil { (try? window.element(label: "below")) != nil }
        let above = try window.element(label: "above").frame, below = try window.element(label: "below").frame
        #expect(above.maxY.value < below.minY.value)
    }

    @Test func aReplyOfOnlyAPictureOrATableStandsInABubble() async throws {
        for text in ["![a cat](https://example.com/cat.png)", "| a | b |\n|---|---|\n| 1 | 2 |"] {
            let host = StubHost()
            host.log = ChatLog(blocks: [.assistantText(id: "a1", text: text, modelName: "m")])
            let window = try sized(host, width: 420)
            try await window.runUntil { has(window, "block-a1") }
            let frame = try window.element(identifier: "block-a1").frame
            #expect(frame.size.height.value > 20, "\(text)")
            #expect(frame.maxX.value <= 420 && frame.size.width.value > 100, "\(text): \(frame)")
            let rows = TranscriptRow.rows(host.log.blocks, cache: host.ui.markdownCache)
            #expect(TranscriptRow.places(rows).map(\.lastOfRun) == [true])
        }
    }

    @Test func anApprovalInARunTakesTheSmallCorner() {
        let call = ToolCall(id: "c", name: "shell", arguments: [:])
        let asked = ChatBlock.tool(id: "t", record: ToolBlockRecord(call: call, status: .awaitingApproval, result: ""))
        let done = ChatBlock.tool(id: "d", record: ToolBlockRecord(call: call, status: .done, result: ""))
        let cache = ChatUIState().markdownCache
        let text = ChatBlock.assistantText(id: "a", text: "first", modelName: "m")
        let user = ChatBlock.user(id: "u", text: "q")
        let waiting = TranscriptRow.places(TranscriptRow.rows([user, text, asked], cache: cache))
        #expect(waiting.map(\.lastOfRun) == [true, false, true])
        // A step chip is no bubble: the text above it keeps the corner.
        let ran = TranscriptRow.places(TranscriptRow.rows([user, text, done], cache: cache))
        #expect(ran.map(\.lastOfRun) == [true, true, false])
    }

    @Test func stepRowsAreChipsUntilOneAsksOrIsOpened() {
        let call = ToolCall(id: "c", name: "read_file", arguments: [:])
        func tool(_ id: String, _ status: ToolStatus = .done) -> ChatBlock {
            .tool(id: id, record: ToolBlockRecord(call: call, status: status, result: ""))
        }
        let cache = ChatUIState().markdownCache
        // More than a row holds: two rows of chips, a chip's distance apart, neither with the small corner.
        let many: [ChatBlock] = [.user(id: "u", text: "q")] + (0..<TranscriptRow.stepsPerRow + 1).map { tool("t\($0)") }
        let chips = TranscriptRow.places(TranscriptRow.rows(many, cache: cache))
        #expect(chips.map(\.top) == [0, 12, 6])
        #expect(chips.map(\.lastOfRun) == [true, false, false])
        let opened = TranscriptRow.places(TranscriptRow.rows(many, cache: cache)) { $0.id == "t0" }
        #expect(opened.map(\.top) == [0, 12, 3])
        #expect(opened.map(\.lastOfRun) == [true, true, false])
    }

    @Test func theTaskCardStandsAfterTheSentMessage() {
        let user = ChatBlock.user(id: "u", text: "q"), reply = ChatBlock.assistantText(id: "a", text: "b", modelName: "m")
        let record = CompactionRecord(summary: "s", summarySkipped: false, covered: [], clipped: [], coveredSteps: 1,
                                      trigger: .manual, modelName: "m", at: Date())
        let cut = ChatBlock.compaction(id: "c", record: record)
        let call = ToolCall(id: "c1", name: "read_file", arguments: [:])
        let steps = [ChatBlock.tool(id: "t", record: ToolBlockRecord(call: call, status: .done, result: "")),
                     .tool(id: "t2", record: ToolBlockRecord(call: call, status: .done, result: ""))]
        func ids(_ blocks: [ChatBlock], replying: Bool, working: WorkingState? = nil) -> [String] {
            TranscriptRow.rows(blocks, cache: MarkdownCache(), rerunAfter: replying ? nil : "a", replying: replying,
                               taskCard: true, working: working).map(\.id)
        }
        let wait = WorkingState(wait: .working, since: Date())
        #expect(ids([user], replying: true, working: wait) == ["u", "task-card", "working", "rerun"])
        #expect(ids([user, reply], replying: false) == ["u", "task-card", "a", "rerun"])
        #expect(ids([user, reply, cut], replying: false) == ["u", "task-card", "a", "rerun", "c"])
        #expect(ids([user, reply] + steps, replying: true) == ["u", "task-card", "a", "steps-t", "rerun"])
        // The next message takes the card with it.
        let next = ChatBlock.user(id: "v", text: "r")
        #expect(ids([user, reply, next], replying: true, working: wait) == ["u", "a", "v", "task-card", "working", "rerun"])
        // With no sent message in view, before the last reply's first block.
        #expect(ids([cut] + steps + [reply], replying: false) == ["c", "task-card", "steps-t", "a", "rerun"])
        #expect(ids(steps + [reply, cut], replying: false) == ["task-card", "steps-t", "a", "rerun", "c"])
        #expect(ids([cut], replying: false) == ["c", "task-card", "rerun"])
        let rows = TranscriptRow.rows([user, reply], cache: MarkdownCache(), rerunAfter: "a", taskCard: true)
        #expect(TranscriptRow.places(rows).map(\.top) == [0, 12, 3, 3])
    }

    @Test func aStepRowStandsAMessagesDistanceBelowItAndItsBubbleTakesTheCorner() async throws {
        let host = StubHost()
        host.log.appendUser("q")
        let id = host.log.appendToolCall(ToolCall(id: "c", name: "read_file", arguments: ["path": .string("/a")]))
        host.log.updateTool(id) { $0.status = .awaitingApproval }
        let other = host.log.appendToolCall(ToolCall(id: "d", name: "read_file", arguments: ["path": .string("/b")]))
        host.log.updateTool(other) { $0.status = .awaitingApproval }
        let window = try window(host)
        try await window.runUntil { (try? window.element(identifier: "tool-allow-\(other)")) != nil }
        let message = try window.element(identifier: "block-\(host.log.blocks[0].id)").frame
        let first = try window.element(identifier: "block-\(id)").frame
        #expect(abs(first.minY.value - message.maxY.value - 12) <= 0.5)
        #expect(ToolBlockView.tails[ToolBlockView.key(id, host.ui)] == false)
        #expect(ToolBlockView.tails[ToolBlockView.key(other, host.ui)] == true)
    }

    /// The row repeats the reply, so a compaction that follows it stands below the row, not between.
    @Test func answerAgainStandsBeforeATrailingCompaction() {
        let record = CompactionRecord(summary: "s", summarySkipped: false, covered: [], clipped: [], coveredSteps: 1,
                                      trigger: .manual, modelName: "m", at: Date())
        let user = ChatBlock.user(id: "u", text: "q"), reply = ChatBlock.assistantText(id: "a", text: "b", modelName: "m")
        let cut = ChatBlock.compaction(id: "c", record: record)
        let stopped = ChatBlock.notice(id: "n", kind: .info, text: "Stopped.")
        let tool = ChatBlock.tool(id: "t", record: ToolBlockRecord(call: ToolCall(id: "c1", name: "shell", arguments: [:]),
                                                                   status: .done, result: ""))
        func ids(_ blocks: [ChatBlock], replying: Bool = false, working: WorkingState? = nil) -> [String] {
            TranscriptRow.rows(blocks, cache: MarkdownCache(), rerunAfter: replying ? nil : "a", replying: replying,
                               working: working).map(\.id)
        }
        #expect(ids([user, reply, cut]) == ["u", "a", "rerun", "c"])
        #expect(ids([user, reply, cut], replying: true) == ["u", "a", "rerun", "c"])
        #expect(ids([user, reply, stopped, cut, stopped]) == ["u", "a", "n", "rerun", "c", "n"])
        // Before a step the reply goes on below, so its place stays at the end.
        #expect(ids([user, cut], replying: true) == ["u", "c", "rerun"])
        #expect(ids([user, reply, tool, cut], replying: true) == ["u", "a", "steps-t", "c", "rerun"])
        let wait = WorkingState(wait: .working, since: Date())
        #expect(ids([user, reply, cut], replying: true, working: wait) == ["u", "a", "c", "working", "rerun"])
    }

    @Test func answerAgainStandsAboveTheOpenedSummary() async throws {
        let host = StubHost()
        longChat(host, count: 1)
        let record = CompactionRecord(summary: "The summary.", summarySkipped: false, covered: [], clipped: [], coveredSteps: 1,
                                      trigger: .manual, modelName: "m", at: Date())
        let id = host.log.appendCompaction(record)
        host.ui.summariesShown = [id]
        let window = try window(host)
        try await window.runUntil { has(window, "rerun") && has(window, "summary-\(id)") }
        let rerun = try window.element(identifier: "rerun").frame
        #expect(rerun.maxY.value <= (try window.element(identifier: "compaction-\(id)")).frame.minY.value)
    }

    @Test(arguments: [false, true]) func theEndOfAReplyDoesNotMoveAScrolledUpReader(stopped: Bool) async throws {
        let host = StubHost()
        longChat(host)
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("the last words")
        host.isGenerating = true
        let window = try window(host)
        try await window.runUntil { (try? window.element(label: "the last words")) != nil }
        let last = try window.element(label: "the last words").frame
        try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 600)
        window.tick()
        let seen = { try window.element(label: "question number 24").frame }
        try await window.runUntil { (try? seen()) != nil }
        #expect(try window.element(label: "question number 24").visibleFrame.size.height.value > 0)
        #expect((try? window.element(label: "the last words").frame) != last)
        let before = try seen()
        if stopped { host.log.appendNotice(.info, "Stopped.") } else { host.log.finishReply(nil) }
        host.isGenerating = false
        window.tick()
        window.tick()
        #expect(try seen() == before)
    }

    /// The app's count of days (and time zone and locale changes) reaches the chat through its own session.
    @Test func aNewDayOfTheAppRedrawsTheTimesOfItsChat() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.send("hi")
            #expect(await waitUntil { !session.isGenerating && session.log.blocks.count >= 2 })
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            let sent = try #require(session.log.blocks.first).id
            try await window.runUntil { has(window, "time-\(sent)") }
            try await window.runUntilIdle()
            let built = TimeRow.buildCount
            f.app.refreshListTimes()
            window.tick()
            #expect(TimeRow.buildCount > built)
        }
    }

    private func longChat(_ host: StubHost, count: Int = 30) {
        for i in 0..<count {
            host.log.appendUser("question number \(i)")
            host.log.beginReply(modelName: "m")
            host.log.applyPiece("answer number \(i)")
        }
    }

    private func draws(_ w: TestWindow, _ c: Rgba, minWidth: Float = 1) -> Bool {
        w.allRects.contains { r in
            let h = r.background
            let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
            let near = abs(b.r - c.r) < 0.002 && abs(b.g - c.g) < 0.002 && abs(b.b - c.b) < 0.002 && abs(b.a - c.a) < 0.002
            return r.bounds.size.width >= minWidth && near
        }
    }

    /// Whether a rect of `c` has exactly the bar's place.
    private func covers(_ w: TestWindow, _ bar: Bounds<Pixels>, _ c: Rgba) -> Bool {
        return w.allRects.contains { r in
            let h = r.background
            let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
            return abs(b.r - c.r) < 0.002 && abs(b.g - c.g) < 0.002 && abs(b.b - c.b) < 0.002 && abs(b.a - c.a) < 0.002
                && abs(r.bounds.size.width - bar.size.width.value) < 1 && abs(r.bounds.size.height - bar.size.height.value) < 1
        }
    }

    @Test func composerIsAGlassBarOverTheTranscript() async throws {
        let host = StubHost()
        longChat(host)
        let window = try islandWindow(host)
        try await window.runUntil { try present(window, label: "answer number 29") }
        let island = try window.element(identifier: "island.chat").frame
        let bar = try window.element(identifier: "composer.bar").frame
        let gutter = Float(AppearanceStyle.defaults.gutter)
        #expect(abs(Float(bar.minX.value - island.minX.value) - gutter) < 1.5, "6 pt from the island's left")
        #expect(abs(Float(island.maxX.value - bar.maxX.value) - gutter) < 1.5, "6 pt from the island's right")
        #expect(abs(Float(island.maxY.value - bar.maxY.value) - gutter) < 1.5, "6 pt from the island's bottom")
        let last = try window.element(label: "answer number 29").frame
        #expect(last.maxY.value <= bar.minY.value + 0.5, "the last row ends above the bar")
        let barWidth = Float(bar.size.width.value) - 2
        #expect(!draws(window, Rgba(hex: 0xE3E6EC), minWidth: barWidth), "glass on: the bar is not a solid fill")

        var off = AppearanceStyle.defaults
        off.glass = false
        let solid = try islandWindow(host, style: off)
        let solidBar = try solid.element(identifier: "composer.bar").frame
        // Without glass the bar is the island's own colour, with no rim: only the field and the buttons show.
        #expect(covers(solid, solidBar, Rgba(hex: 0xFFFFFF)), "glass off: the bar draws the island's fill")
        let reduced = try islandWindow(host, reduceTransparency: true)
        #expect(covers(reduced, bar, Rgba(hex: 0xFFFFFF)), "Reduce Transparency: the bar draws the island's fill")
    }

    @Test func transcriptRowsStayInsideTheRoundedCorners() async throws {
        let host = StubHost()
        longChat(host)
        let window = try islandWindow(host)
        try await window.runUntil { try present(window, label: "answer number 29") }
        let island = try window.element(identifier: "island.chat").frame
        let radius = Float(AppearanceStyle.defaults.cornerRadius)
        // The scroll viewport itself starts and ends a corner radius inside the island.
        let transcript = try window.element(identifier: "transcript").frame
        #expect(Float(transcript.minY.value - island.minY.value) >= radius)
        #expect(Float(island.maxY.value - transcript.maxY.value) >= radius)
    }

    @Test func cardsUseTheCardFill() async throws {
        let host = StubHost()
        host.log.appendUser("do it")
        _ = host.log.appendToolCall(ToolCall(id: "c1", name: "list_directory", arguments: ["path": .string("/a")]))
        host.log.appendNotice(.info, "A quiet notice")
        let window = try islandWindow(host)
        try await window.runUntil { try present(window, label: "A quiet notice") }
        #expect(draws(window, Rgba(hex: 0xE6E8ED), minWidth: 100), "tool and notice blocks paint cardFill")
        #expect(!draws(window, Rgba(hex: 0xE3E6EC), minWidth: 100), "no block paints sidebarFill")
    }
}

extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct GlassMidStreamTests {
        private func barIsSolid(_ w: TestWindow) throws -> Bool {
            let bar = try w.element(identifier: "composer.bar").frame
            let c = Rgba(hex: 0xFFFFFF)
            return w.allRects.contains { r in
                let h = r.background
                let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
                return abs(r.bounds.size.width - bar.size.width.value) < 1 && abs(r.bounds.size.height - bar.size.height.value) < 1 && abs(b.r - c.r) < 0.002 && abs(b.g - c.g) < 0.002
                    && abs(b.b - c.b) < 0.002 && abs(b.a - c.a) < 0.002
            }
        }

        @Test(.enabled(if: AppearanceStyle.glassEnabledAtLaunch))   // BISMUTH_GLASS=0 pins the look off
        func togglingGlassMidStreamRepaintsAndKeepsStreaming() async throws {
            let tokens = (0..<120).map { "w\($0) " }
            try await withFixture(script: ["tokens": tokens, "delayMs": 15]) { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
                w.tick(); w.tick()
                try await w.runUntil { (try? w.element(identifier: "composer.bar")) != nil }
                let session = try #require(f.app.current)
                f.app.setGlass(true)
                w.tick(); w.tick()
                session.send("go")
                // `runUntil` settles to idle afterwards, which a streaming window never reaches: tick by hand.
                for _ in 0..<500 where !session.isGenerating { w.tick(); await Task.yield() }
                #expect(session.isGenerating)
                #expect(try !barIsSolid(w), "glass on: not a solid bar")
                for expectSolid in [true, false, true, false] {
                    f.app.setGlass(!expectSolid)
                    w.tick(); w.tick()
                    #expect(try barIsSolid(w) == expectSolid, "each flip repaints the bar on the next frame")
                    #expect(session.isGenerating, "still streaming after flip")
                }
                #expect(f.app.appearance.glass)
                _ = await waitUntil { !session.isGenerating }
                await f.app.flushSaves()
                let reply = session.log.blocks.compactMap { block -> String? in
                    if case .assistantText(_, let text, _) = block { text } else { nil }
                }.joined()
                #expect(reply == tokens.joined(), "all the reply's text arrived")
                #expect(!session.log.blocks.contains { if case .notice(_, .error, _) = $0 { true } else { false } }, "no error block")
            }
        }
    }
}
