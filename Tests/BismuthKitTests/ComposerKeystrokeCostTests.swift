import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// What one typed character in the composer costs (MetalUI element requests of the frame), through the whole window.
/// The composer re-runs on a keystroke; the button row and the glass bar around it must not.
@MainActor
@Suite struct ComposerKeystrokeCostTests {
    /// The first key (it also settles focus and the field's caret) and the later keys' element requests.
    @Test func typingACharacterCostsAboutWhatMasterDid() async throws {
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            try window.typeText("a", into: window.element(identifier: "composer"))
            let first = window.lastFrameWork.elementRequests
            var later: [Int] = []
            for ch in ["b", "c", "d"] {
                window.typeText(ch)
                later.append(window.lastFrameWork.elementRequests)
            }
            print("KEYSTROKE first=\(first) later=\(later)")
            #expect(first <= Self.firstKeyBudget, "first key: \(first)")
            #expect(later.allSatisfy { $0 <= Self.laterKeyBudget }, "later keys: \(later)")
        }
    }

    /// The same with an updater present (banner in the sidebar, notes closed): the budget does not move.
    @Test func typingACharacterCostsTheSameWithAnUpdater() async throws {
        try await withFixture(withModels: false) { f in
            f.app.updates = UpdateModel()
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            try window.typeText("a", into: window.element(identifier: "composer"))
            let first = window.lastFrameWork.elementRequests
            var later: [Int] = []
            for ch in ["b", "c", "d"] {
                window.typeText(ch)
                later.append(window.lastFrameWork.elementRequests)
            }
            print("KEYSTROKE-UPDATER first=\(first) later=\(later)")
            #expect(first <= Self.firstKeyBudget, "first key: \(first)")
            #expect(later.allSatisfy { $0 <= Self.laterKeyBudget }, "later keys: \(later)")
        }
    }

    /// Two queued messages above the box: a keystroke costs the same, since the queue list does not read the draft.
    @Test func typingWithQueueStaysInBudget() async throws {
        try await withFixture(script: ["tokens": (0..<400).map { "w\($0) " }, "delayMs": 50], withModels: true) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            let session = try #require(f.app.current)
            session.send("go")
            #expect(await waitUntil { session.isGenerating })
            _ = session.submit("one", images: [])
            _ = session.submit("two", images: [])
            // The first word and the queue rows each leave about 8 dearer drawn frames (an idle tick draws nothing). Warm-up keys use
            // those up, with no await from here to the last key, so no word of the running reply lands in a measured frame.
            #expect(await waitUntil { session.log.blocks.count >= 2 })
            for _ in 0..<20 { try window.typeText("x", into: window.element(identifier: "composer")) }
            try window.typeText("a", into: window.element(identifier: "composer"))
            let first = window.lastFrameWork.elementRequests
            var later: [Int] = []
            for ch in ["b", "c", "d"] {
                window.typeText(ch)
                later.append(window.lastFrameWork.elementRequests)
            }
            print("KEYSTROKE-QUEUE first=\(first) later=\(later)")
            #expect(first <= Self.firstKeyBudget, "first key: \(first)")
            #expect(later.allSatisfy { $0 <= Self.laterKeyBudget }, "later keys: \(later)")
            session.stop()
        }
    }

    /// A reply with both figures puts the model, the context and the speed on the status line; a keystroke still costs the same.
    @Test func typingWithStatusLineStaysInBudget() async throws {
        let script: [String: Any] = ["replies": [["Hi"]], "delayMs": 1, "reportPromptTokens": [4250], "reportTokensPerSecond": [38]]
        try await withFixture(script: script, withModels: true) { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var settings = f.app.modelSettings(for: small)
            settings.contextLength = 10_000
            f.app.updateByHand(settings, for: small)
            await f.app.select(model: small)
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            let session = try #require(f.app.current)
            session.send("hi")
            _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
            window.tick(); window.tick()
            #expect((try? window.element(identifier: "status-context")) != nil)
            #expect((try? window.element(identifier: "status-speed")) != nil)
            try window.typeText("a", into: window.element(identifier: "composer"))
            let first = window.lastFrameWork.elementRequests
            var later: [Int] = []
            for ch in ["b", "c", "d"] {
                window.typeText(ch)
                later.append(window.lastFrameWork.elementRequests)
            }
            print("KEYSTROKE-STATUS first=\(first) later=\(later)")
            #expect(first <= Self.firstKeyBudget, "first key: \(first)")
            #expect(later.allSatisfy { $0 <= Self.laterKeyBudget }, "later keys: \(later)")
        }
    }

    /// The pause row costs nothing per keystroke. The baseline is the very same transcript (same tool blocks, same notice, the
    /// reply still running) with `pausedNoticeID` cleared, so the row is not emitted. Paused, no key may cost more than its twin.
    @Test func typingWhilePausedCostsWhatTheSameTranscriptWithoutTheRowCosts() async throws {
        var withRow: (first: Int, later: [Int])?
        var without: (first: Int, later: [Int])?
        try await withPausedReply { _, session, window in
            withRow = try typeFourKeys(window)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
        try await withPausedReply(showRow: false) { _, session, window in
            without = try typeFourKeys(window)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
        let a = try #require(withRow), b = try #require(without)
        print("KEYSTROKE-PAUSED first=\(a.first) later=\(a.later) KEYSTROKE-PAUSED-NOROW first=\(b.first) later=\(b.later)")
        // Per key, the first included: under load a frame can cost less than its twin, never more because of the row.
        #expect(a.later.count == b.later.count)
        let rowKeys = [a.first] + a.later, plainKeys = [b.first] + b.later
        for (index, pair) in zip(rowKeys, plainKeys).enumerated() {
            #expect(pair.0 <= pair.1, "key \(index + 1): row \(pair.0), no row \(pair.1)")
        }
    }

    /// KNOWN PERF ISSUE, not a budget: tool blocks in the transcript raise what a keystroke costs, although the composer should
    /// re-run alone. An empty chat costs the 47 above; the paused transcript (the user message, four tool blocks and the
    /// notice) costs more. When that is fixed these numbers fall and this test changes with it.
    @Test func toolBlocksRaiseKeystrokeCost() async throws {
        var empty: (first: Int, later: [Int])?
        try await withFixture(withModels: false) { f in
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(750))) { rootView(app: f.app) }
            window.tick(); window.tick()
            empty = try typeFourKeys(window)
        }
        var withTools: (first: Int, later: [Int])?
        try await withPausedReply(showRow: false) { _, session, window in
            withTools = try typeFourKeys(window)
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
        let e = try #require(empty), t = try #require(withTools)
        print("KEYSTROKE-TOOLS empty=\(e) four-tool-blocks=\(t)")
        // Upper bounds, as the sibling test: under load a frame can cost less, never more than the known cost.
        #expect(e.first <= 47 && e.later.allSatisfy { $0 <= 47 })
        #expect(t.first <= 55 && t.later.allSatisfy { $0 <= 55 })
        // The issue itself, measured in this very test so load moves both sides: tool blocks cost more than an empty chat.
        let emptyTotal = e.first + e.later.reduce(0, +), toolsTotal = t.first + t.later.reduce(0, +)
        #expect(toolsTotal > emptyTotal, "tool blocks \(toolsTotal), empty chat \(emptyTotal)")
    }

    static let firstKeyBudget = 47
    static let laterKeyBudget = 47
}
