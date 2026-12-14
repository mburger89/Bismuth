import Foundation

/// The agent setup text the Serve tab copies.
public enum ServeSnippets {
    /// The environment variable both snippets read the key from when one is required.
    public static let keyVariable = "BISMUTH_API_KEY"

    public static func codex(port: Int, model: String, contextLength: Int, requireKey: Bool) -> String {
        var lines = [
            "model = \"\(model)\"",
            "model_provider = \"bismuth\"",
            "model_context_window = \(contextLength)",
            "",
            "[model_providers.bismuth]",
            "name = \"Bismuth\"",
            "base_url = \"http://127.0.0.1:\(port)/v1\"",
            "wire_api = \"responses\"",
        ]
        if requireKey { lines.append("env_key = \"\(keyVariable)\"") }
        return lines.joined(separator: "\n")
    }

    /// The legacy `opencode.json` provider block that OpenCode 2.4.3 accepted in the Task 2 capture.
    public static func openCode(port: Int, models: [(slug: String, contextLength: Int)], requireKey: Bool) -> String {
        var modelTable: [String: Any] = [:]
        for model in models {
            modelTable[model.slug] = ["name": model.slug, "limit": ["context": model.contextLength, "output": 8192]]
        }
        let provider: [String: Any] = [
            "npm": "@ai-sdk/openai-compatible",
            "name": "Bismuth",
            "options": ["baseURL": "http://127.0.0.1:\(port)/v1",
                        "apiKey": requireKey ? "{env:\(keyVariable)}" : "bismuth"],
            "models": modelTable,
        ]
        var root: [String: Any] = ["$schema": "https://opencode.ai/config.json", "provider": ["bismuth": provider]]
        if let first = models.first { root["model"] = "bismuth/\(first.slug)" }
        let data = (try? JSONSerialization.data(withJSONObject: root,
                                                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
