import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The settings panel: where the values came from, Use recommended, and the presence penalty slider.
@MainActor
@Suite(.serialized) struct ModelSettingsViewTests {
    private func with(name: String = "Qwen3.6 Test", architecture: String = "qwen35moe", extra: [(String, GGUFWriter.Value)] = [],
                      template: String = RecommendedSettingsAppTests.thinkingTemplate,
                      _ body: (AppFixture, ModelEntry, TestWindow) async throws -> Void) async throws {
        try await withFixture(withModels: false) { f in
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("model.gguf"), name: name, architecture: architecture,
                                 chatTemplate: template, extra: extra)
            await f.app.refreshModels()
            let model = try f.model(name)
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(900))) {
                VStack { ModelSettingsView(app: f.app, model: f.app.models.first { $0.id == model.id } ?? model) }
            }
            window.tick()
            window.tick()
            try await body(f, model, window)
        }
    }

    private func text(_ window: TestWindow, _ id: String) -> String {
        let element = try? window.element(identifier: id)
        return element?.value ?? element?.label ?? "<missing>"
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func number(_ window: TestWindow, _ id: String) -> Double {
        let element = try? window.element(identifier: id)
        return Double(element?.value ?? "") ?? .nan
    }

    /// MetalUI's `Slider` takes accessibility increment/decrement (not set-value): one step down by hand.
    private func stepDown(_ window: TestWindow, _ id: String) throws {
        let done = try window.performAccessibilityAction(.decrement, on: window.element(identifier: id))
        #expect(done)
        window.tick()
        window.tick()
    }

    private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

    @Test func labelShowsFamilyAndMode() async throws {
        try await with { f, model, window in
            #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (thinking)")
            f.app.setByHand(model, also: []) { $0.thinking = false }
            window.tick(); window.tick()
            #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (no thinking)")
        }
    }

    @Test func labelFollowsTheEffectiveModeWhenTheTemplateCannotThink() async throws {
        try await with(template: "{% for m in messages %}{{ m.content }}{% endfor %}") { f, model, window in
            #expect(f.app.modelSettings(for: model).thinking)
            #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (no thinking)")
        }
    }

    @Test func fileLabel() async throws {
        try await with(name: "Foo", architecture: "llama", extra: [("general.sampling.temp", .f32(0.4))]) { _, _, window in
            #expect(text(window, "sampling-source") == "From the model file")
        }
    }

    @Test func noLabelForDefaults() async throws {
        try await with(name: "Foo", architecture: "llama") { _, _, window in
            #expect(!has(window, "sampling-source"))
            #expect(has(window, "use-recommended"))
        }
    }

    @Test func dragMarksCustom() async throws {
        try await with { f, model, window in
            try stepDown(window, "temperature")
            #expect(f.app.modelSettings(for: model).custom == [.temperature])
            #expect(text(window, "sampling-source") == "Custom")
        }
    }

    @Test func useRecommendedResets() async throws {
        try await with { f, model, window in
            try stepDown(window, "temperature")
            try window.click(window.element(identifier: "use-recommended"))
            window.tick(); window.tick()
            #expect(f.app.modelSettings(for: model).sampling.temperature == 0.6)
            #expect(f.app.modelSettings(for: model).custom == [])
            #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (thinking)")
        }
    }

    @Test func useRecommendedDisabledWhenNothingCustom() async throws {
        try await with { f, model, window in
            let before = try window.element(identifier: "use-recommended").isEnabled
            #expect(!before)
            try stepDown(window, "temperature")
            let after = try window.element(identifier: "use-recommended").isEnabled
            #expect(after)
        }
    }

    @Test func presenceSliderShowsResolved() async throws {
        try await with { f, model, window in
            #expect(number(window, "presence-penalty") == 1.5)
            try stepDown(window, "presence-penalty")
            #expect(f.app.modelSettings(for: model).custom == [.presencePenalty])
            #expect(near(f.app.modelSettings(for: model).sampling.presencePenalty ?? -1, 1.45))
        }
    }

    @Test func presenceSliderShowsZeroForAFamilyWithout() async throws {
        try await with(name: "Gemma3 Test", architecture: "gemma3") { _, _, window in
            #expect(number(window, "presence-penalty") == 0)
        }
    }

    @Test func contextLengthTitleIsOneLineAboveThePicker() async throws {
        try await with { _, _, window in
            let title = try window.element(identifier: "context-length-title")
            let picker = try window.element(identifier: "context-length")
            #expect(title.frame.size.height.value < 20, "one line of 12 pt text, got \(title.frame.size.height.value)")
            #expect(title.frame.maxY.value <= picker.frame.minY.value)
            // The picker keeps its accessibility name though its label is hidden.
            #expect(picker.label == "Context length")
        }
    }

    @Test func slidersStayPutWhenTheSourceLabelChanges() async throws {
        // A label of two lines before (the family and mode) and "Custom" (one line) after, for two families, and a file label.
        let cases: [(String, String, [(String, GGUFWriter.Value)])] = [
            ("Qwen3.5 Test", "qwen35moe", []),
            ("Qwen3.6 Test", "qwen35moe", []),
            ("Foo", "llama", [("general.sampling.temp", .f32(0.4))]),
        ]
        for (name, architecture, extra) in cases {
            try await with(name: name, architecture: architecture, extra: extra) { f, model, window in
                let before = try window.element(identifier: "temperature").frame.origin.y.value
                let lowerBefore = try window.element(identifier: "top-p").frame.origin.y.value
                try stepDown(window, "temperature")
                #expect(text(window, "sampling-source") == "Custom")
                let after = try window.element(identifier: "temperature").frame.origin.y.value
                let lowerAfter = try window.element(identifier: "top-p").frame.origin.y.value
                #expect(before == after, "\(name): temperature moved \(after - before)")
                #expect(lowerBefore == lowerAfter, "\(name): top p moved \(lowerAfter - lowerBefore)")
                f.app.useRecommended(for: model)
                window.tick(); window.tick()
                #expect(try window.element(identifier: "temperature").frame.origin.y.value == before)
            }
        }
    }

    @Test func contextPickMarksCustom() async throws {
        try await with { f, model, window in
            try window.click(window.element(label: "16K"))
            window.tick(); window.tick()
            #expect(f.app.modelSettings(for: model).custom == [.contextLength])
            #expect(f.app.modelSettings(for: model).contextLength == 16_384)
        }
    }

    @Test func kvChangeIsNotCustom() async throws {
        try await with { f, model, window in
            try window.click(window.element(label: "q8_0"))
            window.tick(); window.tick()
            #expect(f.app.modelSettings(for: model).custom == [])
            #expect(f.app.modelSettings(for: model).kvCache == .q8_0)
        }
    }

    @Test func customSurvivesThinkingSwitchInPanel() async throws {
        try await with { f, model, window in
            try stepDown(window, "temperature")
            f.app.setByHand(model, also: [.temperature]) { $0.thinking = false }
            window.tick(); window.tick()
            #expect(near(number(window, "temperature"), 0.55))
            #expect(near(number(window, "top-p"), 0.8))
        }
    }
}
