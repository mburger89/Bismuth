import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The queue above the composer, over a real `ChatSession` and the fake engine with a slow reply.
@MainActor
@Suite(.serialized) struct ComposerQueueTests {
    /// About 6 s of streaming: long enough for a test to act while the reply runs.
    static let slow: [String: Any] = ["tokens": (0..<120).map { "w\($0) " }, "delayMs": 50]

    private func window(_ session: ChatSession) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
            VStack(spacing: 0) { ChatColumn(host: session).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        try window.focus(window.element(identifier: "composer"))
        return window
    }

    /// A chat with its first reply running.
    private func generating(_ f: AppFixture) async throws -> ChatSession {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.ui.composer.host = session
        session.send("first")
        #expect(await waitUntil { session.isGenerating })
        return session
    }

    /// Ticks the window until `condition` holds (a streaming window never settles, so `runUntil` is not used).
    private func until(_ window: TestWindow, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<600 {
            window.tick()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private func present(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    @Test func returnWhileGeneratingQueues() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            try window.typeText("later", into: window.element(identifier: "composer"))
            window.typeKey(.return)
            #expect(await until(window) { present(window, "queue-row-q1") })
            #expect(session.ui.composer.draft.isEmpty)
            #expect(session.queue.items.map(\.text) == ["later"])
            session.stop()
        }
    }

    @Test func theRoundButtonIsStopWithoutTextAndSendWithIt() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            // Stop is clicked right after Send here; the double-click guard has its own tests.
            session.ui.composer.roundClicks.within = .zero
            let window = try window(session)
            #expect(present(window, "stop") && !present(window, "send"))
            try window.typeText("x", into: window.element(identifier: "composer"))
            window.tick()
            #expect(present(window, "send") && !present(window, "stop"))
            try window.click(window.element(identifier: "send"))
            #expect(await until(window) { present(window, "queue-row-q1") })
            #expect(await until(window) { present(window, "stop") && !present(window, "send") })
            // Sending leaves the keyboard in the box.
            #expect(try window.element(identifier: "composer").isFocused)
            // Stop with a message queued: the reply ends and the message goes, once.
            try window.click(window.element(identifier: "stop"))
            #expect(await until(window) { session.queue.isEmpty && !present(window, "queue") })
            let sent = session.log.blocks.filter { if case .user(_, "x", _) = $0 { true } else { false } }
            #expect(sent.count == 1)
            session.stop()
        }
    }

    @Test(arguments: [false, true])
    func theSecondClickOfADoubleClickDoesNotStopTheReply(duringAReply: Bool) async throws {
        try await withFixture(script: Self.slow) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            if duringAReply {
                session.send("first")
                #expect(await waitUntil { session.isGenerating })
            }
            let start = ContinuousClock.now
            var passed = Duration.zero
            session.ui.composer.roundClicks.now = { start + passed }
            let window = try window(session)
            try window.typeText("x", into: window.element(identifier: "composer"))
            window.tick()
            try window.click(window.element(identifier: "send"))
            #expect(await until(window) { present(window, "stop") && session.isGenerating })
            try window.click(window.element(identifier: "stop"))
            for _ in 0..<3 { window.tick() }
            #expect(session.isGenerating && !session.isStopping)
            #expect(session.queue.items.count == (duringAReply ? 1 : 0))
            // A click that comes later is a Stop.
            passed = .seconds(2)
            try window.click(window.element(identifier: "stop"))
            #expect(await until(window) { session.queue.isEmpty && (duringAReply || !session.isGenerating) })
            session.stop()
        }
    }

    /// Only clicks on the button wait; and after a Stop click the Send under the pointer waits too.
    @Test func escapeAndVoiceOverStayImmediate() async throws {
        let host = StoppingHost()
        host.isStopping = false
        let start = ContinuousClock.now
        var passed = Duration.zero
        host.ui.composer.roundClicks.now = { start + passed }
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        try window.focus(window.element(identifier: "composer"))
        func sendThenStop() throws {
            host.ui.composer.draft = "x"
            window.tick()
            try window.click(window.element(identifier: "send"))
            window.tick()
            #expect(host.ui.composer.draft.isEmpty)
        }
        try sendThenStop()
        try window.click(window.element(identifier: "stop"))
        #expect(host.stops == 0)
        try window.performAccessibilityAction(.press, on: window.element(identifier: "stop"))
        #expect(host.stops == 1)
        window.typeKey(.escape)
        #expect(host.stops == 2)
        passed = .seconds(2)
        try window.click(window.element(identifier: "stop"))
        #expect(host.stops == 3)
        // The reverse.
        host.ui.composer.draft = "y"
        window.tick()
        try window.click(window.element(identifier: "send"))
        window.tick()
        #expect(host.ui.composer.draft == "y")
        try window.performAccessibilityAction(.press, on: window.element(identifier: "send"))
        #expect(host.ui.composer.draft.isEmpty)
        host.ui.composer.draft = "z"
        window.tick()
        passed = .seconds(4)
        try window.click(window.element(identifier: "send"))
        window.tick()
        #expect(host.ui.composer.draft.isEmpty)
    }

    /// A button whose clock the test moves by hand, over a host whose Stop changes nothing.
    private func clickRig() throws -> (TestWindow, StoppingHost, (Double) -> Void) {
        let host = StoppingHost()
        host.isStopping = false
        let start = ContinuousClock.now
        var passed = Duration.zero
        host.ui.composer.roundClicks.now = { start + passed }
        host.ui.composer.roundClicks.within = .seconds(0.5)
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        return (window, host, { passed = .seconds($0) })
    }

    /// Each held-back click starts the time again, so a slow triple click never reaches Stop.
    @Test func aSlowTripleClickOnSendDoesNotStop() throws {
        let (window, host, at) = try clickRig()
        host.ui.composer.draft = "x"
        window.tick()
        try window.click(window.element(identifier: "send"))
        window.tick()
        for time in [0.3, 0.6, 0.9] {
            at(time)
            try window.click(window.element(identifier: "stop"))
        }
        #expect(host.stops == 0)
        at(1.5)
        try window.click(window.element(identifier: "stop"))
        #expect(host.stops == 1)
    }

    /// The second click of a double click on Stop would stop the queued reply that started in between.
    @Test func aDoubleClickOnStopStopsOnce() throws {
        let (window, host, at) = try clickRig()
        try window.click(window.element(identifier: "stop"))
        at(0.3)
        try window.click(window.element(identifier: "stop"))
        #expect(host.stops == 1)
        at(1.5)
        try window.click(window.element(identifier: "stop"))
        #expect(host.stops == 2)
    }

    /// A queue held after a model switch leaves "Answer again" in its place, and it works.
    @Test func anIdleChatWithAHeldQueueCanAnswerAgain() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            #expect(await waitUntil { session.log.blocks.contains { if case .assistantText = $0 { true } else { false } } })
            _ = session.submit("held", images: [])
            session.stop(origin: .modelSwitch)
            #expect(await waitUntil { !session.isGenerating })
            #expect(session.queue.items.count == 1)
            let window = try window(session)
            #expect(await until(window) { present(window, "rerun") && present(window, "queue-row-q1") })
            try window.click(window.element(identifier: "rerun"))
            #expect(session.isGenerating)
            session.stop()
        }
    }

    /// Between a reply's end and the queued message going there is no moment with the place in it.
    @Test func aReplyEndingWithAQueueShowsNoAnswerAgain() async throws {
        try await withFixture(script: ["tokens": (0..<6).map { "w\($0) " }, "delayMs": 30]) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("next", images: [])
            var frames = 0
            while !session.queue.isEmpty, frames < 3000 {
                window.tick()
                frames += 1
                #expect(session.isGenerating, "idle with the message still waiting: a frame could show the place")
                #expect(!present(window, "rerun"))
                try? await Task.sleep(for: .milliseconds(1))
            }
            window.tick()
            #expect(session.queue.isEmpty && session.isGenerating && !present(window, "rerun"))
            session.stop()
        }
    }

    /// With a message waiting, no place is kept for "Answer again" between the reply and the queue.
    @Test func aQueuedBubbleStandsRightUnderTheRunningReply() throws {
        let host = StoppingHost()
        host.isStopping = false
        host.isGenerating = true
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.log.applyPiece("answer")
        let window = try TestWindow(size: Size(width: Pixels(700), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        let id = "block-\(host.log.blocks.last!.id)"
        host.queue.add(text: "next", images: [], holder: .window)
        window.tick()
        window.tick()
        #expect(!present(window, "rerun"))
        // The transcript rests on its end, so the reply is read after the queue came in.
        let reply = try window.element(identifier: id).frame
        let row = try window.element(identifier: "queue-row-q1").frame
        #expect(row.minY.value - reply.maxY.value == 8, "gap \(row.minY.value - reply.maxY.value)")
    }

    @Test func stoppingIsTheSameButtonDimmed() async throws {
        let host = StoppingHost()
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        let button = try window.element(identifier: "stopping")
        #expect(button.label == "Stopping\u{2026}")
        #expect(!button.isEnabled)
        #expect(!present(window, "stop") && !present(window, "send"))
        // Text typed meanwhile can still be queued.
        host.ui.composer.draft = "next"
        window.tick()
        #expect(present(window, "send") && !present(window, "stopping"))
    }

    @Test(arguments: [(1, "Queued, not sent yet"), (2, "2 queued, not sent yet"), (12, "12 queued, not sent yet")])
    func labelCountsTheQueue(count: Int, words: String) {
        #expect(QueueWords.label(count: count) == words)
    }

    private func item(_ n: Int, _ text: String = "m") -> QueuedMessage {
        QueuedMessage(id: "q\(n)", text: text, images: [], state: .queued, holder: .window)
    }

    @Test func queuedRowsStandAfterTheWorkingRowAndTheReplysOwnPlace() {
        let user = ChatBlock.user(id: "u", text: "q"), reply = ChatBlock.assistantText(id: "a", text: "b", modelName: "m")
        let wait = WorkingState(wait: .working, since: Date())
        let queued = [item(1), item(2)]
        let during = TranscriptRow.rows([user, reply], cache: MarkdownCache(), replying: true, working: wait, queued: queued)
        #expect(during.map(\.id) == ["u", "a", "working", "queued-q1", "queued-q2", "queue-label"])
        let idle = TranscriptRow.rows([user, reply], cache: MarkdownCache(), rerunAfter: "a", queued: queued)
        #expect(idle.map(\.id) == ["u", "a", "rerun", "queued-q1", "queued-q2", "queue-label"])
        // With nothing waiting the place is there.
        #expect(TranscriptRow.rows([user, reply], cache: MarkdownCache(), rerunAfter: "a").map(\.id) == ["u", "a", "rerun"])
        #expect(TranscriptRow.rows([user, reply], cache: MarkdownCache(), replying: true).map(\.id) == ["u", "a", "rerun"])
        // Queued bubbles sit 3 apart, the label 6 under them; the reply keeps its corner.
        let places = TranscriptRow.places(idle)
        #expect(places.map(\.top).suffix(3) == [3, 3, 6])
        #expect(places[1].lastOfRun)
    }

    @Test func theTranscriptShowsThemInOrderUnderTheReply() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("one", images: [])
            _ = session.submit("two", images: [])
            #expect(await until(window) { present(window, "queue-row-q2") && session.log.blocks.count >= 2 })
            let reply = try window.element(identifier: "block-\(session.log.blocks.last!.id)").frame
            let one = try window.element(identifier: "queue-row-q1").frame, two = try window.element(identifier: "queue-row-q2").frame
            let label = try window.element(identifier: "queue")
            #expect(reply.maxY.value <= one.minY.value && one.maxY.value <= two.minY.value && two.maxY.value <= label.frame.minY.value)
            #expect(text(label) == "2 queued, not sent yet")
            session.stop()
        }
    }

    @Test func eachIconActsOnItsOwnMessage() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            for word in ["one", "two", "three"] { _ = session.submit(word, images: []) }
            #expect(await until(window) { present(window, "queue-edit-q2") && present(window, "queue-edit-q3") })
            try window.click(window.element(identifier: "queue-edit-q2"))
            #expect(await until(window) { !present(window, "queue-row-q2") })
            #expect(session.ui.composer.draft == "two")
            #expect(try window.element(identifier: "composer").isFocused)
            try window.click(window.element(identifier: "queue-delete-q3"))
            #expect(await until(window) { !present(window, "queue-row-q3") })
            #expect(session.queue.items.map(\.text) == ["one"])
            try window.click(window.element(identifier: "queue-steer-q1"))
            #expect(await until(window) { present(window, "queue-steering-q1") || session.queue.isEmpty })
            session.stop()
        }
    }

    @Test func anAgentThatCantSteerOffersNoSteer() throws {
        let host = StoppingHost()
        for offers in [true, false] {
            let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(200))) {
                VStack(spacing: 0) {
                    QueuedRow(item: item(1), generating: true, offersSteer: offers, host: host)
                }
            }
            window.tick()
            #expect(present(window, "queue-steer-q1") == offers)
            #expect(present(window, "queue-edit-q1") && present(window, "queue-delete-q1"))
        }
    }

    /// An icon's help is there all the time, so VoiceOver has the words without a pointer.
    @Test func anIconsHelpNeedsNoPointer() throws {
        let host = StoppingHost()
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(200))) {
            VStack(spacing: 0) { QueuedRow(item: item(1), generating: true, offersSteer: true, host: host) }
        }
        window.tick()
        for (id, words) in [("queue-edit-q1", "Edit"), ("queue-steer-q1", "Steer"), ("queue-delete-q1", "Remove")] {
            #expect(try window.element(identifier: id).label == words)
            #expect(try window.element(identifier: id).hint == words)
        }
    }

    /// The queued rows are on screen while the reply streams: three of them add nothing to what a streamed word costs.
    @Test func aStreamedWordCostsNothingMoreWithMessagesQueued() async throws {
        func cost(queued: Int) throws -> Int {
            let host = StoppingHost()
            host.isStopping = false
            host.queue = MessageQueue()
            for n in 0..<queued { host.queue.add(text: "queued \(n)", images: [], holder: .window) }
            host.log.appendUser("go")
            host.log.beginReply(modelName: "m")
            host.log.applyPiece("word ")
            let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
                VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            window.tick()
            window.tick()
            var costs: [Int] = []
            for i in 0..<12 {
                // Every other word starts a paragraph, so the rows below the reply move, help and all.
                host.log.applyPiece(i % 2 == 0 ? "w\(i) " : "\n\nnext \(i) ")
                window.tick()
                costs.append(window.lastFrameWork.elementRequests)
            }
            return costs.suffix(6).max()!
        }
        let none = try cost(queued: 0), three = try cost(queued: 3)
        print("STREAM-QUEUE none=\(none) three=\(three)")
        #expect(three <= none + Self.queuedRowsAllowance, "none \(none), three queued \(three)")
    }

    /// What three skipped rows and their label may add.
    static let queuedRowsAllowance = 4

    @Test func queueingKeepsTheChatAtTheBottomAndLeavesAScrolledUpReaderAlone() async throws {
        let host = StoppingHost()
        host.isStopping = false
        for i in 0..<30 {
            host.log.appendUser("question number \(i)")
            host.log.beginReply(modelName: "m")
            host.log.applyPiece("answer number \(i)")
        }
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(650))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        host.queue.add(text: "waiting", images: [], holder: .window)
        #expect(await until(window) { present(window, "queue") })
        let bar = try window.element(identifier: "composer.bar").frame
        #expect(try window.element(identifier: "queue").visibleFrame.size.height.value > 0)
        #expect(try window.element(identifier: "queue").frame.maxY.value <= bar.minY.value + 0.5)

        try window.scroll(window.element(identifier: "transcript"), byDeltaX: 0, deltaY: 600)
        window.tick()
        let seen = { try window.element(label: "question number 24").frame }
        #expect(await until(window) { (try? seen()) != nil })
        let before = try seen()
        host.queue.add(text: "another", images: [], holder: .window)
        window.tick()
        window.tick()
        #expect(try seen() == before)
    }

    @Test(arguments: [Float(420), 900])
    func twelveLongAndPictureMessagesStayInTheColumn(width: Float) async throws {
        let host = StoppingHost()
        host.isStopping = false
        host.log.appendUser("go")
        for n in 0..<11 { host.queue.add(text: "queued \(n)", images: [], holder: .window) }
        host.queue.add(text: String(repeating: "a very long queued message ", count: 80),
                       images: [ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 8, pixelHeight: 8, byteCount: 1)],
                       holder: .window)
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(750))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        window.tick()
        window.tick()
        #expect(await until(window) { present(window, "queue-row-q12") })
        #expect(text(try window.element(identifier: "queue")) == "12 queued, not sent yet")
        for id in ["queue-edit-q12", "queue-steer-q12", "queue-delete-q12", "queue-text-q12"] {
            let frame = try window.element(identifier: id).frame
            #expect(frame.minX.value >= 0 && frame.maxX.value <= width, "\(id): \(frame)")
        }
        // At most four lines of it.
        #expect(try window.element(identifier: "queue-text-q12").frame.size.height.value <= 37 + 3 * 22)
    }

    @Test func steerButtonCallsSteer() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("steer me", images: [])
            #expect(await until(window) { present(window, "queue-steer-q1") })
            try window.click(window.element(identifier: "queue-steer-q1"))
            #expect(await until(window) { present(window, "queue-steering-q1") })
            #expect(!present(window, "queue-steer-q1"))
            // "Steering…" stands in the icons' place.
            #expect(!present(window, "queue-delete-q1") && !present(window, "queue-edit-q1"))
            session.stop()
        }
    }

    @Test func steeringRowShowsLabel() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("steer me", images: [])
            #expect(session.steerQueued("q1") == .steering)
            #expect(await until(window) { present(window, "queue-steering-q1") })
            let label = try window.element(identifier: "queue-steering-q1")
            #expect(label.label == "Steering\u{2026}" || label.value == "Steering\u{2026}")
            session.stop()
        }
    }

    @Test func deleteRemovesRow() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("gone", images: [])
            #expect(await until(window) { present(window, "queue-delete-q1") })
            try window.click(window.element(identifier: "queue-delete-q1"))
            #expect(await until(window) { !present(window, "queue-row-q1") })
            #expect(session.queue.isEmpty)
            #expect(!present(window, "queue"))
            session.stop()
        }
    }

    @Test func clickTextPullsBackIntoBox() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            session.ui.composer.draft = "draft"
            _ = session.submit("queued text", images: [])
            #expect(await until(window) { present(window, "queue-text-q1") })
            try window.click(window.element(identifier: "queue-text-q1"))
            #expect(await until(window) { !present(window, "queue-row-q1") })
            #expect(session.ui.composer.draft == "draft\nqueued text")
            #expect(session.queue.isEmpty)
            session.stop()
        }
    }

    @Test func editButtonPullsBackIntoBox() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("queued text", images: [])
            #expect(await until(window) { present(window, "queue-edit-q1") })
            try window.click(window.element(identifier: "queue-edit-q1"))
            #expect(await until(window) { !present(window, "queue-row-q1") })
            #expect(session.ui.composer.draft == "queued text")
            #expect(session.ui.composer.hasFocus)  // ready to type
            #expect(session.queue.isEmpty)
            session.stop()
        }
    }

    @Test func idleLeftoversShowSend() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            _ = session.submit("left", images: [])
            // Taken by a phone, q1 is not sent when the run ends; released later, it is a leftover.
            _ = session.takeQueued("q1", by: .connection(7), label: "phone")
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
            session.releaseTaken(by: .connection(7))
            let window = try window(session)
            #expect(await until(window) { present(window, "queue-send-q1") })
            #expect(!present(window, "queue-steer-q1"))
            try window.click(window.element(identifier: "queue-send-q1"))
            #expect(await until(window) { session.queue.isEmpty })
            #expect(await waitUntil(timeout: .seconds(20)) { session.log.blocks.contains { if case .user(_, "left", _) = $0 { true } else { false } } })
            session.stop()
        }
    }

    private func text(_ e: TestElement) -> String { e.label ?? e.value ?? "" }

    @Test func takenRowShowsEditingLabelAndNoButtons() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("away", images: [])
            _ = session.submit("term", images: [])
            _ = session.takeQueued("q1", by: .connection(3), label: "iPhone")
            _ = session.takeQueued("q2", by: .connection(4), label: "Terminal")
            #expect(await until(window) { present(window, "queue-taken-q1") && present(window, "queue-taken-q2") })
            #expect(text(try window.element(identifier: "queue-taken-q1")) == "Editing on iPhone")
            #expect(text(try window.element(identifier: "queue-taken-q2")) == "Editing in Terminal")
            for id in ["q1", "q2"] {
                #expect(!present(window, "queue-steer-\(id)"))
                #expect(!present(window, "queue-delete-\(id)"))
                #expect(!present(window, "queue-text-\(id)"))
                #expect(!present(window, "queue-edit-\(id)"))
            }
            session.stop()
        }
    }

    private func images(_ f: AppFixture, _ session: ChatSession, count: Int) throws -> [ImageAttachment] {
        try (0..<count).map { i in
            let file = try f.app.attachmentStore.save(ComposerImageTests.png(), ext: "png", chatID: session.id)
            return ImageAttachment(name: "i\(i).png", file: file, pixelWidth: 8, pixelHeight: 8, byteCount: 3)
        }
    }

    @Test func imageBadgeShowsCount() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            _ = session.submit("pics", images: try images(f, session, count: 2))
            _ = session.submit("", images: try images(f, session, count: 1))
            #expect(await until(window) { present(window, "queue-text-q2") })
            #expect(try window.element(identifier: "queue-text-q1").label == "pics, \u{1F5BC} 2")
            #expect(try window.element(identifier: "queue-text-q2").label == "\u{1F5BC} 1")
            #expect(session.queue.items.map(\.images.count) == [2, 1])
            session.stop()
        }
    }

    @Test func pullBackWithImagesAddsChips() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            let model = session.ui.composer
            _ = session.submit("pics", images: try images(f, session, count: 2))
            #expect(await until(window) { present(window, "queue-text-q1") })
            try window.click(window.element(identifier: "queue-text-q1"))
            #expect(await until(window) { model.attachments.count == 2 && model.thumbnails.count == 2 })
            #expect(model.draft == "pics")
            #expect(session.queue.isEmpty)
            session.stop()
        }
    }

    @Test func pullBackOverEightImagesRefusesAndKeepsItem() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            let model = session.ui.composer
            model.attachments = try images(f, session, count: 7)
            _ = session.submit("pics", images: try images(f, session, count: 2))
            #expect(await until(window) { present(window, "queue-text-q1") })
            try window.click(window.element(identifier: "queue-text-q1"))
            #expect(await until(window) { model.error == ImageIntakeError.tooMany.userMessage })
            #expect(session.queue.items.map(\.id) == ["q1"])
            #expect(session.queue.items[0].state == .queued)
            #expect(model.attachments.count == 7)
            session.stop()
        }
    }

    @Test func refusedSubmitKeepsDraft() {
        let host = RefusingHost()
        let model = ComposerModel()
        model.host = host
        model.draft = "hello"
        model.send()
        #expect(model.error == "No room.")
        #expect(model.draft == "hello")
    }

    @Test func slashCommandWhileGeneratingStillRuns() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            session.ui.composer.draft = "/clear-task"
            window.typeKey(.return)
            #expect(await until(window) { session.ui.composer.draft.isEmpty })
            #expect(session.queue.isEmpty)
            #expect(session.isGenerating)
            session.stop()
        }
    }

    @Test func steeredMessageShowsCaption() async throws {
        try await withFixture(script: ["tokens": ["Hello"], "delayMs": 1]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            session.ui.composer.host = session
            session.log.appendUser("plain")
            session.log.appendUser("steered one", steered: true)
            let window = try window(session)
            #expect(await until(window) { present(window, "steered-caption") })
            let captions = try window.elements(where: { $0.identifier == "steered-caption" })
            #expect(captions.count == 1)
        }
    }
}

/// A host whose sends are always refused.
@MainActor @Observable
private final class RefusingHost: ChatHost {
    var log = ChatLog()
    var isGenerating = false
    let ui = ChatUIState()
    func send(_ text: String) {}
    func send(_ text: String, images: [ImageAttachment]) -> String? { "No room." }
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// A host whose reply runs and is being stopped, with a queue the test sets.
@MainActor @Observable
private final class StoppingHost: ChatHost {
    var log = ChatLog()
    var isGenerating = true
    var isStopping = true
    var queue = MessageQueue()
    let ui = ChatUIState()
    func send(_ text: String) {}
    func stop() { stops += 1 }
    var stops = 0
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}
