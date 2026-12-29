import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// A host whose log and wait the test sets.
@MainActor @Observable
private final class WorkingStubHost: ChatHost {
    var log = ChatLog()
    var isGenerating = true
    var working: WorkingState?
    let ui = ChatUIState()
    var cardState = TaskCardState()

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// The row at the end of the transcript.
@MainActor
@Suite struct WorkingRowTests {
    private func host(_ wait: WorkingState.Wait? = .reading) -> WorkingStubHost {
        let host = WorkingStubHost()
        host.log.appendUser("hello there")
        host.working = wait.map { WorkingState(wait: $0, since: Date()) }
        return host
    }

    private func window(_ host: WorkingStubHost, reduceMotion: Bool = false) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if reduceMotion { window.setReduceMotion(true) }
        window.tick()
        window.tick()
        return window
    }

    private func row(_ window: TestWindow) -> TestElement? { try? window.element(identifier: "working") }

    /// The seconds the row draws after `words`; nil while it draws none. A busy machine may skip a count, so tests take any from
    /// the first one on.
    private func shownSeconds(_ window: TestWindow, after words: String) throws -> Int? {
        let text = try window.drawnText(in: #require(row(window)))
        guard text.count == 2, text[0] == words, text[1].hasSuffix(" s") else { return nil }
        return Int(text[1].dropLast(2))
    }

    /// How many frames the window draws over `seconds` of real time, ticked as the display would.
    private func frames(_ window: TestWindow, over seconds: Double) async -> Int {
        let before = window.framesDrawn
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            window.tick()
            try? await Task.sleep(for: .milliseconds(16))
        }
        return window.framesDrawn - before
    }

    @Test func showsTheWordsForVoiceOver() throws {
        let host = host(.loading("Small Model"))
        host.working?.since = Date(timeIntervalSinceNow: -5)
        let window = try window(host)
        let row = try #require(row(window))
        // One element whose words VoiceOver reads; the seconds it shows are no part of them.
        #expect(row.label == "Loading Small Model\u{2026}")
        #expect(row.children.isEmpty)
    }

    @Test func showsSecondsFromThreeOn() async throws {
        let host = host()
        host.working?.since = Date(timeIntervalSinceNow: -1.5)
        let window = try window(host)
        window.recordsDrawnText = true
        #expect(try window.drawnText(in: #require(row(window))) == ["Reading your message\u{2026}"])
        try await window.waitWhilePulsing { try shownSeconds(window, after: "Reading your message\u{2026}") != nil }
        #expect(try #require(try shownSeconds(window, after: "Reading your message\u{2026}")) >= 3)
        // A new wait, such as after the model has loaded, counts from its own start.
        host.working = WorkingState(wait: .working, since: Date(timeIntervalSinceNow: -7.1))
        try await window.waitWhilePulsing { try shownSeconds(window, after: "Working\u{2026}") != nil }
        #expect(try #require(try shownSeconds(window, after: "Working\u{2026}")) >= 7)
    }

    @Test func redrawsAFewTimesASecondAndNotOnceItIsGone() async throws {
        let host = host()
        let window = try window(host)
        _ = await frames(window, over: 0.5)
        let pulsing = await frames(window, over: 2)
        print("WORKING-FRAMES pulsing over 2 s: \(pulsing)")
        // 8 on a free machine. The upper limit is the cost this guards; a busy machine draws fewer, or none in that time.
        #expect(pulsing <= 9)
        let drawn = window.framesDrawn
        try await window.waitWhilePulsing { window.framesDrawn > drawn }
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Hi")
        host.working = nil
        try await window.runUntil { row(window) == nil }
        _ = await frames(window, over: 0.5)
        #expect(await frames(window, over: 1) == 0)
    }

    @Test func reduceMotionRedrawsOnlyForTheSeconds() async throws {
        let window = try window(host())
        _ = await frames(window, over: 0.3)
        // Switched on during a wait, it takes effect for that wait.
        window.setReduceMotion(true)
        _ = await frames(window, over: 0.3)
        let still = await frames(window, over: 3)
        print("WORKING-FRAMES reduce motion over 3 s: \(still)")
        // 3 on a free machine. As above, the upper limit is what this guards.
        #expect(still <= 4)
        let drawn = window.framesDrawn
        try await window.waitWhilePulsing { window.framesDrawn > drawn }
    }

    /// The pulse and the seconds rebuild the row alone: a tick costs no more with a long transcript.
    @Test func aTickDoesNotRebuildTheOtherRows() async throws {
        func cost(messages: Int) async throws -> Int {
            let host = WorkingStubHost()
            for i in 0..<messages { host.log.appendUser("message \(i)") }
            host.working = WorkingState(wait: .reading, since: Date())
            let window = try window(host)
            _ = await frames(window, over: 0.6)
            // The chat's first builds are dearer and no part of a tick. A loaded machine may not have drawn them yet, so
            // wait for frames of the pulse, not for time.
            let settled = window.framesDrawn + 3
            try await window.waitWhilePulsing { window.framesDrawn >= settled }
            window.resetFrameWork()
            _ = await frames(window, over: 0.6)
            // A busy machine may draw nothing in that time.
            try await window.waitWhilePulsing { !window.frameWork.isEmpty }
            return window.frameWork.map(\.elementRequests).max() ?? -1
        }
        let short = try await cost(messages: 2)
        let long = try await cost(messages: 12)
        print("WORKING-COST 2 messages \(short), 12 messages \(long)")
        #expect(short > 0)
        #expect(long - short <= 10 * 8, "ten more rows: \(short) -> \(long)")
    }

    /// The first words replace the row where it stood: nothing above moves.
    @Test func theFirstWordsDoNotMoveTheTranscript() async throws {
        let host = host()
        let window = try window(host)
        let above = try window.element(label: "hello there").frame
        let was = try #require(row(window)).frame
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Hi there")
        host.working = nil
        try await window.runUntil { row(window) == nil && (try? window.element(label: "Hi there")) != nil }
        let after = try window.element(label: "hello there").frame
        let words = try window.element(label: "Hi there").frame
        print("WORKING-FRAME row \(was) words \(words); message \(above) -> \(after)")
        #expect(abs(after.origin.y.value - above.origin.y.value) <= 0.5)
        #expect(abs(words.origin.y.value - was.origin.y.value) <= 1)
    }

    enum End: CaseIterable { case done, stopped, failed }

    /// Answer again has its place from the working row on, so the end of a reply moves nothing.
    @Test(arguments: End.allCases) func theEndOfAReplyDoesNotMoveTheTranscript(end: End) async throws {
        let host = host()
        let window = try window(host)
        let sent = { try window.element(label: "hello there").frame }
        let atStart = try sent()
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Hi there")
        host.working = nil
        try await window.runUntil { row(window) == nil && (try? window.element(label: "Hi there")) != nil }
        let before = try sent()
        let words = try window.element(label: "Hi there").frame
        #expect((try? window.element(identifier: "rerun")) == nil)
        #expect(atStart == before)
        switch end {
        case .done: host.log.finishReply(nil)
        case .stopped: host.log.appendNotice(.info, "Stopped.")
        case .failed: host.log.failReply("Something went wrong.")
        }
        window.tick()
        window.tick()
        // A notice is a new line, which moves the chat by itself; the end of the reply then moves nothing more.
        let noticed = (try sent(), try window.element(label: "Hi there").frame)
        if end == .done { #expect(noticed == (before, words)) }
        host.isGenerating = false
        try await window.runUntil { (try? window.element(identifier: "rerun")) != nil }
        window.tick()
        #expect(try sent() == noticed.0)
        #expect(try window.element(label: "Hi there").frame == noticed.1)
    }

    /// The card stands directly after the sent message from the wait to the end of the reply: the words take the
    /// working row's place and tool calls stand below it.
    @Test(arguments: [false, true]) func theCardNeverMovesDuringAReply(open: Bool) async throws {
        let host = host()
        host.cardState.record(TaskCard(goal: CardLine(text: "G", by: .model)), after: nil)
        host.ui.cardExpanded = open
        let window = try window(host)
        let id = open ? "task-panel" : "task-strip-toggle"
        /// The card's distance from the sent message: the chat is pinned to its bottom, so both scroll together.
        func gap() async throws -> Float {
            for _ in 0..<4 { window.tick(); try await Task.sleep(for: .milliseconds(10)) }
            let card = try window.element(identifier: open ? "task-strip-toggle" : id).frame
            return try card.minY.value - window.element(identifier: "block-\(host.log.blocks[0].id)").frame.maxY.value
        }
        let first = try await gap()
        #expect(abs(first - 12) <= 0.5)
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("Hi there")
        host.working = nil
        #expect(try await gap() == first)
        #expect(try window.element(label: "Hi there").frame.minY.value > window.element(identifier: id).frame.maxY.value)
        let call = host.log.appendToolCall(ToolCall(id: "c", name: "run_shell", arguments: ["command": .string("ls")]))
        #expect(try await gap() == first)
        host.log.updateTool(call) { $0.status = .done; $0.result = "x" }
        host.working = WorkingState(wait: .working, since: Date())
        #expect(try await gap() == first)
        host.log.applyPiece("Done.")
        host.working = nil
        #expect(try await gap() == first)
        host.log.finishReply(nil)
        host.isGenerating = false
        #expect(try await gap() == first)
    }

    @Test func staysPinnedToTheBottomInALongChat() async throws {
        let host = WorkingStubHost()
        for i in 0..<60 { host.log.appendUser("message \(i)") }
        let window = try window(host)
        #expect(row(window) == nil)
        host.working = WorkingState(wait: .working, since: Date())
        try await window.waitWhilePulsing { row(window) != nil }
        let bar = try window.element(identifier: "composer.bar").frame
        let shown = try #require(row(window))
        #expect(shown.visibleFrame.size.height.value > 0)
        #expect(shown.frame.origin.y.value + shown.frame.size.height.value <= bar.origin.y.value)
    }

    /// The whole app: there with Send, gone with the first words.
    @Test func thereAfterSendAndGoneAfterTheFirstWords() async throws {
        // Long enough that the reply is still running when the first words are seen, however late.
        try await withFixture(script: ["tokens": ["Hello"] + Array(repeating: " world", count: 60), "delayMs": 1_500]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            #expect(row(window) == nil)
            session.send("hi")
            window.tick()
            #expect(row(window)?.label == "Reading your message\u{2026}")
            try await window.waitWhilePulsing { row(window) == nil }
            #expect(row(window) == nil)
            #expect(session.isGenerating)
            session.stop()
        }
    }
}
