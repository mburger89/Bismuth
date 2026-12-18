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
            for _ in 0..<20 { window.tick(); try? await Task.sleep(for: .milliseconds(5)) }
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
            f.app.updateSettings(settings, for: small)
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

    static let firstKeyBudget = 47
    static let laterKeyBudget = 47
}
