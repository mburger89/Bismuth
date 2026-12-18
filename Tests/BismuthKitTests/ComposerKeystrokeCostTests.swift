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

    static let firstKeyBudget = 47
    static let laterKeyBudget = 47
}
