import BismuthCore
import BismuthEngineCommon
import Foundation
import MLX
import MLXLMCommon
import Testing
@testable import BismuthEngineMLX

/// The real model's M-RoPE position ids for a prompt with pictures and merged video moments, against an independent
/// computation from the grids. Gated by `BISMUTH_LIVE=1`; needs `BISMUTH_LIVE_MLX_MODEL` (a Qwen3.5 MLX folder).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveMLXPositionTests {
    /// Position ids [3][seq]: text counts up; a vision block starts at the running position and spreads its rows and columns
    /// from there (time stays), and the next text continues after the larger of its two sides.
    static func reference(tokens: [Int], imagePad: Int, videoPad: Int, imageGrids: [THW], videoGrids: [THW]) -> [[Int]] {
        var out = [[Int]](repeating: [], count: 3)
        var current = 0, i = 0, nextImage = 0, nextVideo = 0
        while i < tokens.count {
            let token = tokens[i]
            if token == imagePad || token == videoPad {
                let grid: THW
                if token == imagePad { grid = imageGrids[nextImage]; nextImage += 1 } else { grid = videoGrids[nextVideo]; nextVideo += 1 }
                let h = grid.h / 2, w = grid.w / 2, count = grid.t * h * w
                for k in 0 ..< count {
                    out[0].append(current + k / (h * w)); out[1].append(current + (k / w) % h); out[2].append(current + k % w)
                }
                i += count
                current += max(h, w)
            } else {
                for axis in 0 ..< 3 { out[axis].append(current) }
                current += 1
                i += 1
            }
        }
        return out
    }

    @Test func positionsFollowTheMarkersInBothMixedOrders() async throws {
        let path = ProcessInfo.processInfo.environment["BISMUTH_LIVE_MLX_MODEL"] ?? ""
        try #require(!path.isEmpty, "set BISMUTH_LIVE_MLX_MODEL")
        let loaded = try await MLXModelLoader.load(path: path, requestedContext: 8192)
        let prepared = try #require(loaded.prepared)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pic = try writePicture(folder, "p.png", width: 320, height: 192, gray: 1)
        let a = try writePicture(folder, "a.png", width: 224, height: 128, gray: 0)
        let b = try writePicture(folder, "b.png", width: 128, height: 224, gray: 1)
        let moments = [WireMoment(seconds: 0.3, paths: [a, a]), WireMoment(seconds: 1.5, paths: [b, b])]
        let cases: [(String, [WireMessage])] = [
            ("pictures first", [WireMessage(role: "user", content: "Q", imagePaths: [pic], clips: [moments])]),
            ("clip then picture", [WireMessage(role: "user", content: "one", clips: [moments]),
                                   WireMessage(role: "assistant", content: "ok"),
                                   WireMessage(role: "user", content: "two", imagePaths: [pic])]),
            ("two clips, a picture between", [WireMessage(role: "user", content: "one", imagePaths: [pic], clips: [[moments[0]]]),
                                              WireMessage(role: "user", content: "two", clips: [[moments[1]]])]),
        ]
        for (label, messages) in cases {
            let plan = loaded.mediaPlan(messages)
            let prompt = loaded.renderer.render(plan.messages, tools: nil, thinking: false, card: nil).prompt
            let result: (merged: Bool, positions: [[Int]], expected: [[Int]], tokens: Int) = try await loaded.container.perform { context in
                let tokens = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
                let made = try await MLXPictures.prepare(context: context, prepared: prepared, tokens: tokens, inputs: plan.inputs,
                                                         limits: UserInput.Processing())
                let cache = try context.model.newCache(parameters: nil)
                let out = try context.model.prepare(made.input, cache: cache, state: nil, prefill: PrefillParameters())
                guard case .logits(let logits) = out else { throw MLXLoadError(description: "unexpected prepare result") }
                let key = LMOutput.Key<MLXArray>("qwen35.precomputedPositionIds")
                let ids = try #require(logits.state?[key])
                let flat = ids.asArray(Int32.self).map(Int.init)
                let seq = flat.count / 3
                let positions = (0 ..< 3).map { Array(flat[$0 * seq ..< ($0 + 1) * seq]) }
                let expanded = made.input.text.tokens.reshaped(-1).asArray(Int.self)
                let imagePad = try #require(context.tokenizer.convertTokenToId("<|image_pad|>"))
                let videoPad = try #require(context.tokenizer.convertTokenToId("<|video_pad|>"))
                let expected = Self.reference(tokens: expanded, imagePad: imagePad, videoPad: videoPad,
                                              imageGrids: made.input.image?.frames ?? [], videoGrids: made.input.video?.frames ?? [])
                return (plan.merged, positions, expected, expanded.count)
            }
            print("LIVEPOS \(label): merged=\(result.merged) tokens=\(result.tokens) maxPosition=\(result.positions[0].max() ?? -1)")
            #expect(result.positions == result.expected, "\(label)")
        }
    }
}
