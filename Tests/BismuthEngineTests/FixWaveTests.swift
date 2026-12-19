import Foundation
import Testing
@testable import BismuthEngine

@Suite struct FixWaveTests {
    @Test func addSpecialSkipsWhenPromptStartsWithBOS() {
        #expect(!LlamaGeneration.addSpecial(prompt: "<|begin_of_text|>hi", bosText: "<|begin_of_text|>"))
        #expect(LlamaGeneration.addSpecial(prompt: "hi", bosText: "<|begin_of_text|>"))
        #expect(LlamaGeneration.addSpecial(prompt: "x<|begin_of_text|>", bosText: "<|begin_of_text|>"))
        #expect(LlamaGeneration.addSpecial(prompt: "<|im_start|>user", bosText: nil))
        #expect(LlamaGeneration.addSpecial(prompt: "hi", bosText: ""))
    }

    @Test func contextRequestClamps() {
        #expect(LlamaGeneration.contextRequest(-5, trained: 4096) == 4096)
        #expect(LlamaGeneration.contextRequest(0, trained: 4096) == 4096)
        #expect(LlamaGeneration.contextRequest(0, trained: 1_048_576) == 8192)
        #expect(LlamaGeneration.contextRequest(0, trained: 0) == 8192)
        // Hand-set values are never capped below the trained length.
        #expect(LlamaGeneration.contextRequest(262_144, trained: 1_048_576) == 262_144)
        #expect(LlamaGeneration.contextRequest(8192, trained: 4096) == 4096)
        #expect(LlamaGeneration.contextRequest(2048, trained: 4096) == 2048)
        #expect(LlamaGeneration.contextRequest(Int.max, trained: 0) == UInt32.max)
        #expect(LlamaGeneration.contextRequest(Int.max, trained: Int.max) == UInt32.max)
    }

    @Test func loadFailureCarriesCause() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-fw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("truncated.gguf")
        try Data("GGUF".utf8).appendingZeros(8).write(to: file)
        do {
            _ = try LlamaModel(path: file.path, gpuLayers: 0)
            Issue.record("expected a load failure")
        } catch let error as LlamaEngineError {
            #expect(error.description.hasPrefix("could not load model file: "))
            #expect(error.description.count <= "could not load model file: ".count + LlamaRuntime.errorLimit)
        }
    }

    @Test func errorRecordIsCapped() {
        _ = LlamaRuntime.takeLastError()
        LlamaRuntime.recordError(String(repeating: "a", count: 1000), continuation: false)
        LlamaRuntime.recordError("more", continuation: true)
        #expect(LlamaRuntime.takeLastError().count == LlamaRuntime.errorLimit)
        #expect(LlamaRuntime.takeLastError().isEmpty)
    }
}

private extension Data {
    func appendingZeros(_ count: Int) -> Data { self + Data(repeating: 0, count: count) }
}

@Suite struct MarkerTokenTests {
    @Test func onlySingleTokenMarkersThatRenderAsThemselvesAreKept() {
        // A Qwen4-like vocab: the four markers are single control tokens; one more is not a marker.
        let ids: [String: [Int32]] = ["<think>": [10], "</think>": [11], "<tool_call>": [12], "</tool_call>": [13],
                                      "<tool_response>": [14]]
        let pieces: [Int32: String] = [10: "<think>", 11: "</think>", 12: "<tool_call>", 13: "</tool_call>", 14: "<other>"]
        let set = LlamaModel.markerTokenSet(markers: LlamaModel.streamMarkers, tokenize: { ids[$0] ?? [] }, piece: { pieces[$0] })
        #expect(set == [10, 11, 12, 13])
        #expect(!LlamaModel.streamMarkers.contains { $0.contains("tool_response") })
    }

    @Test func aVocabWithoutSingleTokenMarkersHidesEverything() {
        let set = LlamaModel.markerTokenSet(markers: LlamaModel.streamMarkers, tokenize: { _ in [1, 2] }, piece: { _ in nil })
        #expect(set.isEmpty)
    }
}
