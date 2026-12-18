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

    @Test func sendButtonShownBesideStopWhileGenerating() async throws {
        try await withFixture(script: Self.slow) { f in
            let session = try await generating(f)
            let window = try window(session)
            #expect(present(window, "stop"))
            #expect(present(window, "send"))
            try window.typeText("x", into: window.element(identifier: "composer"))
            window.tick()
            #expect(present(window, "send") && present(window, "stop"))
            try window.click(window.element(identifier: "send"))
            #expect(await until(window) { present(window, "queue-row-q1") })
            #expect(present(window, "send"))
            session.stop()
        }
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
            #expect(present(window, "queue-delete-q1"))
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
    var thinking = false
    let ui = ChatUIState()
    func send(_ text: String) {}
    func send(_ text: String, images: [ImageAttachment]) -> String? { "No room." }
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}
