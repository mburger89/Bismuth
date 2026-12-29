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
                VStack { ModelSettingsView(app: f.app, model: f.app.models.first { $0.id == model.id } ?? model, onClose: {}) }
            }
            window.tick()
            window.tick()
            try await body(f, model, window)
        }
    }

    /// The panel for `model` with an MTP layer (or none) and in `format`, whatever the file on disk says.
    private func withPanel(mtp: MTPSource?, format: ModelFormat = .gguf,
                           _ body: (AppFixture, ModelEntry, TestWindow) throws -> Void) async throws {
        try await with { f, found, _ in
            var model = found
            model.mtp = mtp
            model.format = format
            let window = try TestWindow(size: Size(width: Pixels(500), height: Pixels(900))) {
                VStack { ModelSettingsView(app: f.app, model: model, onClose: {}) }
            }
            window.tick()
            window.tick()
            try body(f, model, window)
        }
    }

    private static let note = "Context length and KV cache apply the next time the model loads. Choose the model again to reload it."

    @Test func mtpSwitchForAModelWithMTP() async throws {
        try await withPanel(mtp: .builtIn) { _, _, window in
            let toggle = try window.element(identifier: "mtp-toggle")
            #expect(toggle.label == "Faster replies (MTP)")
            let picker = try window.element(identifier: "kv-cache")
            #expect(toggle.frame.minY.value >= picker.frame.maxY.value)
            let note = try window.element(label: "Guesses a few words ahead. Uses a little more memory.")
            #expect(note.frame.minY.value >= toggle.frame.maxY.value - 2)
            _ = try window.element(label: "Context length, KV cache and faster replies apply the next time the model loads. "
                                   + "Choose the model again to reload it.")
        }
    }

    @Test func noMTPSwitchWithoutMTP() async throws {
        try await withPanel(mtp: nil) { _, _, window in
            #expect(!has(window, "mtp-toggle"))
            _ = try window.element(label: Self.note)
        }
    }

    @Test func noMTPSwitchForMLX() async throws {
        try await withPanel(mtp: .builtIn, format: .mlx) { _, _, window in
            #expect(!has(window, "mtp-toggle"))
        }
    }

    @Test func clickingTheMTPSwitchSavesItAndMarksNothingCustom() async throws {
        try await withPanel(mtp: .builtIn) { f, model, window in
            for expected in [false, true] {
                try window.click(window.element(identifier: "mtp-toggle"))
                window.tick(); window.tick()
                #expect(f.app.modelSettings(for: model).mtp == expected)
                #expect(f.app.modelSettings(for: model).custom == [])
            }
        }
    }

    @Test func theCrossClosesThePanel() async throws {
        try await with { f, model, _ in
            await f.app.select(model: model)
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(900))) { VStack { TitleIsland(app: f.app) } }
            window.tick(); window.tick()
            try window.click(window.element(identifier: "model-settings"))
            #expect(await waitUntil { window.tick(); return has(window, "model-settings-panel") })
            let close = try window.element(identifier: "model-settings-close")
            #expect(close.label == "Close model settings")
            try window.click(close)
            window.tick(); window.tick()
            #expect(!f.app.settingsOpen)
            #expect(!has(window, "model-settings-panel"))
        }
    }

    /// A long name is cut off in the title; the help has all of it.
    @Test func theTitleSaysTheWholeName() async throws {
        let name = "A very long model name that cannot fit in the panel's title line, ending in 8bit"
        try await with(name: name) { _, _, window in
            let title = try window.element(identifier: "model-settings-name")
            #expect(title.hint == name)
        }
    }

    @Test func escapeClosesThePickerAndThePanel() async throws {
        try await with { f, model, _ in
            await f.app.select(model: model)
            let window = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(900))) { VStack { TitleIsland(app: f.app) } }
            window.tick(); window.tick()
            try window.click(window.element(identifier: "model-picker"))
            #expect(await waitUntil { window.tick(); return has(window, "model-picker-list") })
            window.typeKey(.escape)
            window.tick(); window.tick()
            #expect(!f.app.pickerOpen)
            try window.click(window.element(identifier: "model-settings"))
            #expect(await waitUntil { window.tick(); return has(window, "model-settings-panel") })
            window.typeKey(.escape)
            window.tick(); window.tick()
            #expect(!f.app.settingsOpen)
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

    @Test func thinkingToggleSavesTheSettingAndTheLabelFollows() async throws {
        try await with { f, model, window in
            let toggle = try window.element(identifier: "thinking-toggle")
            #expect(toggle.label == "Thinking")
            #expect(try toggle.frame.maxY.value <= window.element(identifier: "sampling-source").frame.minY.value)
            for (thinking, mode, topP) in [(false, "no thinking", 0.8), (true, "thinking", 0.95)] {
                try window.click(window.element(identifier: "thinking-toggle"))
                window.tick(); window.tick()
                #expect(f.app.modelSettings(for: model).thinking == thinking)
                #expect(f.app.modelSettings(for: model).custom == [])
                #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (\(mode))")
                #expect(near(number(window, "top-p"), topP))
            }
            #expect(f.app.loadHistory.isEmpty)
        }
    }

    /// The terminal and the phone set it on the chat (`/thinking on|off`): an open panel shows that.
    @Test func aThinkingChangeFromTheChatShowsInTheOpenPanel() async throws {
        try await with { f, model, window in
            await f.app.select(model: model)
            window.tick(); window.tick()
            let session = try #require(f.app.current)
            let before = try window.element(identifier: "thinking-toggle").value
            session.thinking = false
            window.tick(); window.tick()
            #expect(try window.element(identifier: "thinking-toggle").value != before)
            #expect(text(window, "sampling-source") == "Recommended for Qwen3.6 (no thinking)")
            // It is for the next reply: no reload.
            await f.app.select(model: model)
            #expect(f.app.loadHistory.count == 1)
        }
    }

    @Test func thinkingToggleForMLXToo() async throws {
        try await withPanel(mtp: nil, format: .mlx) { _, _, window in
            #expect(has(window, "thinking-toggle"))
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
        try await with { _, _, window in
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
