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
        #expect(LlamaGeneration.contextRequest(-5, trained: 4096) == 0)
        #expect(LlamaGeneration.contextRequest(0, trained: 4096) == 0)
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
