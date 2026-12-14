@testable import BismuthCore
import Foundation
import Testing

@Suite struct ServeSettingsTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-serve-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("serve.json")
    }

    @Test func defaultsAreOffAndPort11535() {
        let settings = ServeSettings()
        #expect(settings.enabled == false)
        #expect(settings.port == 11535)
        #expect(settings.requireKey == false)
        #expect(settings.openAtLogin == false)
    }

    @Test func storeRoundTripsAndSetsAsideCorrupt() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = ServeStore(file: file)
        #expect(await store.load() == ServeSettings())
        #expect(!FileManager.default.fileExists(atPath: file.path), "nothing is written until the first save")
        let saved = ServeSettings(enabled: true, port: 12000, requireKey: true, openAtLogin: true)
        try await store.save(saved)
        #expect(await ServeStore(file: file).load() == saved)

        try Data("{ not json".utf8).write(to: file)
        let reopened = ServeStore(file: file)
        #expect(await reopened.load() == ServeSettings())
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(names.contains { $0.hasPrefix("serve.json.bad-") })
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func fileWithMissingKeysUsesDefaults() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"enabled":true}"#.utf8).write(to: file)
        let loaded = await ServeStore(file: file).load()
        #expect(loaded == ServeSettings(enabled: true))
    }

    @Test func codexSnippetExact() {
        let plain = ServeSnippets.codex(port: 11535, model: "qwen3.6-35b-a3b", contextLength: 32768, requireKey: false)
        #expect(plain == """
        model = "qwen3.6-35b-a3b"
        model_provider = "bismuth"
        model_context_window = 32768

        [model_providers.bismuth]
        name = "Bismuth"
        base_url = "http://127.0.0.1:11535/v1"
        wire_api = "responses"
        """)
        let keyed = ServeSnippets.codex(port: 12000, model: "current", contextLength: 8192, requireKey: true)
        #expect(keyed == """
        model = "current"
        model_provider = "bismuth"
        model_context_window = 8192

        [model_providers.bismuth]
        name = "Bismuth"
        base_url = "http://127.0.0.1:12000/v1"
        wire_api = "responses"
        env_key = "BISMUTH_API_KEY"
        """)
    }

    @Test func openCodeSnippetMatchesCapturedFormat() throws {
        let text = ServeSnippets.openCode(port: 11535, models: [("qwen3.6-35b-a3b", 32768), ("nemotron-nano-4b", 8192)],
                                          requireKey: false)
        let root = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(root["model"] as? String == "bismuth/qwen3.6-35b-a3b")
        let provider = try #require((root["provider"] as? [String: Any])?["bismuth"] as? [String: Any])
        #expect(provider["npm"] as? String == "@ai-sdk/openai-compatible")
        let options = try #require(provider["options"] as? [String: Any])
        #expect(options["baseURL"] as? String == "http://127.0.0.1:11535/v1")
        #expect(options["apiKey"] as? String == "bismuth")
        let models = try #require(provider["models"] as? [String: Any])
        #expect(Set(models.keys) == ["qwen3.6-35b-a3b", "nemotron-nano-4b"])
        let limit = try #require((models["nemotron-nano-4b"] as? [String: Any])?["limit"] as? [String: Any])
        #expect(limit["context"] as? Int == 8192)
        #expect(text.contains("http://127.0.0.1:11535/v1"), "slashes are not escaped")

        let keyed = ServeSnippets.openCode(port: 12000, models: [], requireKey: true)
        let keyedRoot = try #require(JSONSerialization.jsonObject(with: Data(keyed.utf8)) as? [String: Any])
        let keyedOptions = try #require(((keyedRoot["provider"] as? [String: Any])?["bismuth"] as? [String: Any])?["options"] as? [String: Any])
        #expect(keyedOptions["apiKey"] as? String == "{env:BISMUTH_API_KEY}")
        #expect(keyedRoot["model"] == nil)
    }
}
