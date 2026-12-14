import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

/// Live check of the Inkling 2 format through the local server: Chat Completions with a `tools` array, streaming and not.
/// Gated by `BISMUTH_LIVE=1`; takes the GPU (run under the shared lock). Needs the Inkling 2 model in a model folder
/// (`BISMUTH_LIVE_MODEL=inkling`). Prints `LIVE_INKLING_SERVE` lines with the raw response bodies.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveInklingServeTests {
    nonisolated(unsafe) static let tools: [[String: Any]] = [[
        "type": "function",
        "function": ["name": "web_search", "description": "Search the web.",
                     "parameters": ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]]],
    ]]

    nonisolated static func post(port: UInt16, model: String, stream: Bool, thinking: Bool = true) async throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        let body: [String: Any] = ["model": model, "stream": stream, "max_tokens": 1200, "tools": tools,
                                   "messages": [["role": "user", "content": "give me an image of a cat it can be a link or actual image"]]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(decoding: data, as: UTF8.self)
    }

    @Test func chatCompletionsWithTools() async throws {
        try await LiveServeTests.withRig { rig in
            for stream in [false, true] {
                let start = ContinuousClock.now
                let text = try await Self.post(port: rig.port, model: rig.slug, stream: stream)
                print("LIVE_INKLING_SERVE stream=\(stream) took=\(start.duration(to: .now))\n<<<\(text)>>>")
            }
        }
    }
}
