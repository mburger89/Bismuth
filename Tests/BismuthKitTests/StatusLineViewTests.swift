import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The line under the prompt box, through the whole window over a real `ChatSession` and the fake engine.
@MainActor
@Suite(.serialized) struct StatusLineViewTests {
    static let figures: [String: Any] = ["replies": [["Hi"]], "delayMs": 1, "reportPromptTokens": [4250], "reportTokensPerSecond": [38]]

    private func rig(_ f: AppFixture, width: Float = 1100, columnOnly: Bool = false, model name: String = AppFixture.small) async throws -> (TestWindow, ChatSession) {
        if name != AppFixture.small {
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("long.gguf"), name: name)
        }
        await f.app.refreshModels()
        let small = try f.model(name)
        var settings = f.app.modelSettings(for: small)
        settings.contextLength = 10_000
        f.app.updateSettings(settings, for: small)
        await f.app.select(model: small)
        let session = try #require(f.app.current)
        // The app's window cannot go under its sidebar plus the chat column's 420, so a narrow chat is the column alone.
        session.ui.composer.host = session
        let size = Size(width: Pixels(width), height: Pixels(750))
        let window = columnOnly
            ? try TestWindow(size: size) { VStack(spacing: 0) { ChatColumn(host: session).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity) }
            : try TestWindow(size: size) { rootView(app: f.app) }
        window.tick()
        window.tick()
        return (window, session)
    }

    private func reply(_ session: ChatSession, _ window: TestWindow) async {
        session.send("hi")
        _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
        window.tick()
        window.tick()
    }

    private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }
    private func frame(_ w: TestWindow, _ id: String) throws -> Bounds<Pixels> { try w.element(identifier: id).frame }
    private func text(_ e: TestElement) -> String { e.label ?? e.value ?? "" }

    @Test func lineSitsUnderPromptBox() async throws {
        try await withFixture(script: Self.figures) { f in
            let (w, _) = try await rig(f)
            let line = try frame(w, "status-line"), box = try frame(w, "composer-box"), toggle = try frame(w, "thinking-toggle")
            #expect(line.minY.value >= box.maxY.value - 0.5)
            #expect(line.maxY.value <= toggle.minY.value + 0.5)
        }
    }

    @Test func beforeAnyReplyOnlyModelShows() async throws {
        try await withFixture(script: Self.figures) { f in
            let (w, _) = try await rig(f)
            #expect(has(w, "status-model"))
            #expect(!has(w, "status-context"))
            #expect(!has(w, "status-speed"))
        }
    }

    @Test func afterReplyShowsContextAndSpeed() async throws {
        try await withFixture(script: Self.figures) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            #expect(text(try w.element(identifier: "status-context")) == "Context 42%")
            #expect(text(try w.element(identifier: "status-speed")) == "38 tok/s")
        }
    }

    @Test func clickingModelOpensPicker() async throws {
        try await withFixture(script: Self.figures) { f in
            let (w, _) = try await rig(f)
            f.app.pickerOpen = false
            try w.click(w.element(identifier: "status-model"))
            #expect(f.app.pickerOpen)
        }
    }

    @Test func inkPerLevel() {
        #expect(StatusLine<ChatSession>.ink(.normal) == .mutedInk)
        #expect(StatusLine<ChatSession>.ink(.amber) == .warningInk)
        #expect(StatusLine<ChatSession>.ink(.red) == .errorInk)
    }

    @Test func noModelShowsChooseAModel() async throws {
        try await withFixture(withModels: false) { f in
            let w = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            w.tick()
            w.tick()
            #expect(text(try w.element(identifier: "status-model")).contains("Choose a model"))
        }
    }

    @Test func narrowWindowTruncatesModelFirst() async throws {
        let long = "Long " + String(repeating: "m", count: 55)
        func widths(_ width: Float) async throws -> (model: Float, speed: Bounds<Pixels>, context: Bounds<Pixels>) {
            try await withFixture(script: Self.figures) { f in
                let (w, session) = try await rig(f, width: width, columnOnly: true, model: long)
                await reply(session, w)
                return (try frame(w, "status-model").size.width.value, try frame(w, "status-speed"), try frame(w, "status-context"))
            }
        }
        let wide = try await widths(1100)
        let narrow = try await widths(480)
        #expect(narrow.model < wide.model)
        #expect(narrow.speed.maxX.value <= 480 && narrow.context.maxX.value <= 480)
        #expect(abs(narrow.speed.size.width.value - wide.speed.size.width.value) < 1.5)
        #expect(abs(narrow.context.size.width.value - wide.context.size.width.value) < 1.5)
    }
}
