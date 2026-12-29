import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The message box's ring, through the whole window over a real `ChatSession` and the fake engine.
@MainActor
@Suite(.serialized) struct ContextRingTests {
    static func figures(_ prompt: Int = 4250) -> [String: Any] {
        ["replies": [["Hi"]], "delayMs": 1, "reportPromptTokens": [prompt], "reportTokensPerSecond": [38]]
    }

    private func rig(_ f: AppFixture, width: Float = 1100, columnOnly: Bool = false) async throws -> (TestWindow, ChatSession) {
        await f.app.refreshModels()
        let small = try f.model(AppFixture.small)
        var settings = f.app.modelSettings(for: small)
        settings.contextLength = 10_000
        f.app.updateByHand(settings, for: small)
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
    private func text(_ e: TestElement) -> String { e.label ?? e.value ?? "" }
    private func settle(_ w: TestWindow) { for _ in 0..<3 { w.tick() } }

    @Test(arguments: [(69, ContextLevel.normal), (70, .amber), (84, .amber), (85, .red)])
    func inkPerFill(percent: Int, level: ContextLevel) {
        #expect(ChatStatus.level(percent: percent) == level)
        let inks: [ContextLevel: Color] = [.normal: .mutedInk, .amber: .warningInk, .red: .errorInk]
        #expect(ContextRing.ink(ChatStatus.level(percent: percent)) == inks[level])
    }

    @Test func noRingWithoutAFigure() async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f)
            #expect(session.ring == nil)
            #expect(!has(w, "status-context"))
        }
    }

    @Test(arguments: [6900, 7000, 8400, 8500])
    func theSessionsRingTakesItsColourFromTheFill(prompt: Int) async throws {
        try await withFixture(script: Self.figures(prompt)) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            #expect(session.ring?.percent == prompt / 100)
            #expect(session.ring?.level == ChatStatus.level(percent: prompt / 100))
            #expect(text(try w.element(identifier: "status-context")) == "Context \(prompt / 100)%")
        }
    }

    @Test func detailsListContextSpeedAndMemory() async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            let rows = try #require(session.ring?.rows)
            #expect(rows.map(\.label) == ["Context", "Last reply", "Memory"])
            #expect(rows[0].value == "\(4250.formatted()) of \(10_000.formatted()) tokens")
            #expect(rows[1].value == "38 tokens a second")
            #expect(rows[2].value.hasPrefix("\(AppFixture.small), about ") && rows[2].value.hasSuffix(" GB"))
            // VoiceOver reads them on the ring itself.
            #expect(session.ring?.spoken.contains("38 tokens a second") == true)
        }
    }

    @Test(arguments: ["pointer", "click", "keyboard"])
    func detailsOpenBy(way: String) async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            #expect(!has(w, "context-details"))
            let ring = try w.element(identifier: "status-context")
            switch way {
            case "pointer": try w.hover(ring)
            case "click": try w.click(ring)
            default: try w.focus(ring)
            }
            settle(w)
            #expect(has(w, "context-details"), "\(way)")
            #expect(text(try w.element(identifier: "status-speed")) == "38 tokens a second")
            switch way {
            case "keyboard": try w.focus(w.element(identifier: "composer"))
            default: w.exitPointer()
            }
            settle(w)
            #expect(!has(w, "context-details"), "\(way) closes")
        }
    }

    /// After a compaction there is no percentage until the next reply, but the speed is still known.
    @Test func withOnlyASpeedTheRingIsAnEmptyTrack() async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            session.contextPercent = nil
            session.contextFigure = nil
            settle(w)
            let ringValues = session.ring
            #expect(ringValues != nil && ringValues?.percent == nil)
            #expect(ringValues?.rows.map(\.label) == ["Last reply", "Memory"])
            let ring = try w.element(identifier: "status-context")
            #expect(text(ring) == "Context")
            try w.hover(ring)
            settle(w)
            #expect(text(try w.element(identifier: "status-speed")) == "38 tokens a second")
            session.replySpeed = nil
            settle(w)
            #expect(session.ring == nil)
            #expect(!has(w, "status-context"))
        }
    }

    /// Settings changed since the load don't change what the loaded model takes.
    @Test func theMemoryLineIsWhatWasLoaded() async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f)
            await reply(session, w)
            @MainActor func memory() -> String? { session.ring?.rows.first { $0.id == "context-memory" }?.value }
            let loaded = try #require(memory())
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 2_000_000_000
            f.app.updateByHand(settings, for: small)
            // The settings' own estimate moves, so the line would show it.
            let now = try #require(f.app.estimate(for: small))
            #expect(!loaded.hasSuffix("about \(ModelSettingsView.gigabytes(now.totalBytes))"))
            #expect(memory() == loaded)
        }
    }

    /// The panel stays inside a narrow window.
    @Test func detailsStayInANarrowWindow() async throws {
        try await withFixture(script: Self.figures()) { f in
            let (w, session) = try await rig(f, width: 420, columnOnly: true)
            await reply(session, w)
            try w.hover(w.element(identifier: "status-context"))
            settle(w)
            let panel = try w.element(identifier: "context-details").frame
            #expect(panel.minX.value >= 0 && panel.maxX.value <= 420)
            for id in ["attach-image", "composer", "status-context", "send"] {
                let frame = try w.element(identifier: id).frame
                #expect(frame.minX.value >= 0 && frame.maxX.value <= 420, "\(id)")
            }
        }
    }
}
