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
    var log = ChatLog()
    var isGenerating = false
    var thinking = false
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

    @Test func thinkingToggleBindsToHost() async throws {
        let host = StubHost()
        let window = try window(host)
        try window.click(window.element(identifier: "thinking-toggle"))
        try await window.runUntil { host.thinking }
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
        #expect(!draws(window, Rgba(hex: 0xE0E3EA), minWidth: barWidth), "glass on: the bar is not a solid controlFill")

        var off = AppearanceStyle.defaults
        off.glass = false
        let solid = try islandWindow(host, style: off)
        let solidBar = try solid.element(identifier: "composer.bar").frame
        #expect(draws(solid, Rgba(hex: 0xE0E3EA), minWidth: Float(solidBar.size.width.value) - 2), "glass off: the bar draws controlFill")
        let reduced = try islandWindow(host, reduceTransparency: true)
        #expect(draws(reduced, Rgba(hex: 0xE0E3EA), minWidth: barWidth), "Reduce Transparency: the bar draws controlFill")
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
        #expect(draws(window, Rgba(hex: 0xEEF0F4), minWidth: 100), "tool and notice blocks paint cardFill")
        #expect(!draws(window, Rgba(hex: 0xEFF0F3)), "nothing paints sidebarFill")
        #expect(!draws(window, Rgba(hex: 0xFAFAFB)), "nothing paints chatFill")
    }
}

extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct GlassMidStreamTests {
        private func barIsSolid(_ w: TestWindow) throws -> Bool {
            let bar = try w.element(identifier: "composer.bar").frame
            let width = Float(bar.size.width.value) - 2
            let c = Rgba(hex: 0xE0E3EA)
            return w.allRects.contains { r in
                let h = r.background
                let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
                return r.bounds.size.width >= width && abs(b.r - c.r) < 0.002 && abs(b.g - c.g) < 0.002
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
