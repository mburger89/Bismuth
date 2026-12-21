import Foundation
import Testing
import llama
@testable import BismuthEngine

@Suite struct VisionParamsTests {
    @Test func contextParamsSetMinimumForQwenVL() {
        let params = VisionSupport.contextParams(projectorType: "qwen3vl_merger", threads: 4, marker: nil)
        #expect(params.image_min_tokens == 1_024)
        #expect(params.n_threads == 4)
        #expect(params.use_gpu)
        let other = VisionSupport.contextParams(projectorType: "gemma3", threads: 4, marker: nil)
        #expect(other.image_min_tokens == mtmd_context_params_default().image_min_tokens)
        let none = VisionSupport.contextParams(projectorType: nil, threads: 4, marker: nil)
        #expect(none.image_min_tokens == mtmd_context_params_default().image_min_tokens)
    }

    /// A projector GGUF with the given string and integer keys (header only).
    private func projector(_ kv: [(String, Any)]) throws -> URL {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func str(_ s: String) -> Data { le(UInt64(s.utf8.count)) + Data(s.utf8) }
        var data = Data("GGUF".utf8)
        data.append(le(UInt32(3))); data.append(le(UInt64(0))); data.append(le(UInt64(kv.count)))
        for (key, value) in kv {
            data.append(str(key))
            if let text = value as? String { data.append(le(UInt32(8))); data.append(str(text)) }
            if let number = value as? UInt32 { data.append(le(UInt32(4))); data.append(le(number)) }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vp-\(UUID().uuidString).gguf")
        try data.write(to: url)
        return url
    }

    @Test func projectorTypeFallsBackToTheVisionKey() throws {
        let plain = try projector([("general.architecture", "clip"), ("clip.projector_type", "qwen3vl_merger"), ("clip.vision.patch_size", UInt32(16))])
        let mixed = try projector([("general.architecture", "clip"), ("clip.vision.projector_type", "qwen3vl_merger")])
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: mixed) }
        #expect(ProjectorCheck.projectorType(path: plain.path) == "qwen3vl_merger")
        #expect(ProjectorCheck.projectorType(path: mixed.path) == "qwen3vl_merger")
        #expect(ProjectorCheck.patchSize(path: plain.path) == 16)
        #expect(ProjectorCheck.patchSize(path: mixed.path) == nil)
    }
}
