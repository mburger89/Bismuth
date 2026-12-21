import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// The app uses the resolved settings everywhere: a new model gets its family's values, Thinking moves them, and a
/// value changed by hand stays.
@MainActor
@Suite struct RecommendedSettingsAppTests {
    static let thinkingTemplate = "{% if enable_thinking %}<think>{% endif %}{% for m in messages %}{{ m.content }}{% endfor %}"

    /// A fixture with no models, plus one model written into its folder and scanned.
    private func with(name: String, architecture: String, template: String = RecommendedSettingsAppTests.thinkingTemplate,
                      extra: [(String, GGUFWriter.Value)] = [], file: String = "model.gguf",
                      _ body: (AppFixture, ModelEntry) async throws -> Void) async throws {
        try await withFixture(withModels: false) { f in
            try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent(file), name: name, architecture: architecture,
                                 chatTemplate: template, extra: extra)
            await f.app.refreshModels()
            try await body(f, try f.model(name))
        }
    }

    private func sampling(_ s: Sampling) -> [Double] { [s.temperature, s.topP, Double(s.topK), s.minP, s.presencePenalty ?? 0] }

    @Test func newModelGetsItsFamilySet() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            await f.app.select(model: model)
            let session = try #require(f.app.current)
            let p = await session.generateParams(requestID: "r")
            #expect(sampling(p.sampling) == [0.6, 0.95, 20, 0, 1.5])
            #expect(f.app.samplingSource(for: model) == .family(.qwen36))
            #expect(f.app.family(for: model) == .qwen36)
        }
    }

    @Test func thinkingOffSwitchesTheSet() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            await f.app.select(model: model)
            let session = try #require(f.app.current)
            session.thinking = false
            let p = await session.generateParams(requestID: "r")
            #expect(sampling(p.sampling) == [0.7, 0.8, 20, 0, 1.5])
            #expect(p.thinking == false)
            await f.app.flushSaves()
            #expect(await f.settings.settings(for: model.id, info: model.info).custom == [])
        }
    }

    @Test func customSurvivesThinkingSwitch() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            await f.app.select(model: model)
            let session = try #require(f.app.current)
            f.app.setByHand(model) { $0.sampling.temperature = 0.3 }
            #expect(f.app.samplingSource(for: model) == .custom)
            session.thinking = false
            #expect(f.app.modelSettings(for: model).sampling.temperature == 0.3)
            session.thinking = true
            #expect(f.app.modelSettings(for: model).sampling.temperature == 0.3)
            #expect(f.app.modelSettings(for: model).sampling.topP == 0.95)
            #expect(f.app.modelSettings(for: model).custom == [.temperature])
        }
    }

    @Test func useRecommendedClearsCustom() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            f.app.setByHand(model) { $0.sampling.temperature = 0.3; $0.contextLength = 4_096 }
            #expect(f.app.modelSettings(for: model).contextLength == 4_096)
            f.app.useRecommended(for: model)
            let s = f.app.modelSettings(for: model)
            #expect(s.sampling.temperature == 0.6 && s.contextLength == 32_768 && s.custom == [])
            #expect(f.app.samplingSource(for: model) == .family(.qwen36))
            await f.app.flushSaves()
            #expect(await f.settings.settings(for: model.id, info: model.info).custom == [])
        }
    }

    @Test func fileKeysForUnknownFamily() async throws {
        try await with(name: "Foo", architecture: "llama", extra: [("general.sampling.temp", .f32(0.4))]) { f, model in
            #expect(f.app.family(for: model) == nil)
            let s = f.app.modelSettings(for: model)
            #expect(Float(s.sampling.temperature) == 0.4)
            #expect(s.sampling.topK == 40)
            #expect(f.app.samplingSource(for: model) == .modelFile)
        }
    }

    @Test func newModelContextFollowsTheFit() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            let expected = RecommendedSettings.fitContext(info: model.info, format: .gguf, kvCache: .f16, budget: AppFixture.budget)
            #expect(expected == 32_768)
            #expect(f.app.modelSettings(for: model).contextLength == expected)
            #expect(await f.app.loadParams(for: model).contextLength == expected)
        }
    }

    @Test func templateWithoutThinkingGetsTheNoThinkingSet() async throws {
        try await with(name: "Qwen3-Coder Test", architecture: "qwen3moe", template: "{%- for m in messages %}{{ m.content }}{%- endfor %}{%- if add_generation_prompt %}{{- '<|im_start|>assistant\\n' }}{%- endif %}") { f, model in
            let s = f.app.modelSettings(for: model)
            #expect(s.thinking)   // the switch is untouched
            #expect(sampling(s.sampling) == [0.7, 0.8, 20, 0, 0])
        }
    }

    @Test func modelSettingsOverrideDoesNotSave() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            let off = f.app.modelSettings(for: model, thinking: false)
            #expect(off.thinking == false && off.sampling.topP == 0.8)
            #expect(f.app.modelSettings(for: model).thinking)
        }
    }

    /// Review focus 1: a settings file from today's build, with a hand-changed value and no `custom` key.
    @Test func olderSettingsFileKeepsHandChangedValue() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            var old = ModelSettings.defaults(for: model.info)
            old.sampling.temperature = 0.3
            old.custom = nil
            try await f.settings.update(old, for: model.id)
            let relaunched = f.relaunch()
            await relaunched.refreshModels()
            let entry = try #require(relaunched.models.first)
            #expect(relaunched.modelSettings(for: entry).sampling.temperature == 0.3)
            #expect(relaunched.samplingSource(for: entry) == .custom)
            relaunched.updateSettings(relaunched.modelSettings(for: entry), for: entry)
            await relaunched.flushSaves()
            #expect(await f.settings.settings(for: model.id, info: model.info).custom == [.temperature])
            await relaunched.shutdown()
        }
    }

    @Test func theTemplateIsScannedOncePerModel() async throws {
        try await with(name: "Qwen3.6 Test", architecture: "qwen35moe") { f, model in
            let before = f.app.templateScans
            for _ in 0..<20 { _ = f.app.modelSettings(for: model); _ = f.app.modelSettings(for: model, thinking: false) }
            _ = f.app.samplingSource(for: model)
            #expect(f.app.templateScans - before <= 1)
            let mid = f.app.templateScans
            _ = f.app.modelSettings(for: model)
            #expect(f.app.templateScans == mid)
            await f.app.refreshModels()   // the list is assigned again: scanned again, once
            let entry = try f.model("Qwen3.6 Test")
            for _ in 0..<5 { _ = f.app.modelSettings(for: entry) }
            #expect(f.app.templateScans - mid == 1)
        }
    }
}
