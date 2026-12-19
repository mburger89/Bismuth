import BismuthCore
import MLXLLM
import MLXVLM
import Testing
@testable import BismuthEngineMLX

struct MLXRegistryTests {
    /// Registry reads only: no GPU op runs here.
    @Test func everyListedTypeIsRegistered() async {
        var missing: [String] = []
        for type in MLXFolder.supportedModelTypes.sorted() {
            let inLLM = await LLMTypeRegistry.shared.contains(type)
            let inVLM = await VLMTypeRegistry.shared.contains(type)
            if !inLLM && !inVLM { missing.append(type) }
        }
        #expect(missing.isEmpty, "listed but not registered in mlx-swift-lm: \(missing)")
    }

    @Test func qwen35LoadsThroughTheLLMFactory() async {
        #expect(await MLXModelLoader.factory(for: "qwen3_5") == .llm)
    }

    @Test func unknownTypeHasNoFactory() async {
        #expect(await MLXModelLoader.factory(for: "no_such_model_type") == nil)
    }

    @Test func contextLengthCapsAtTrained() {
        #expect(MLXModelLoader.contextLength(requested: 8192, trained: 262_144) == 8192)
        #expect(MLXModelLoader.contextLength(requested: 1_000_000, trained: 262_144) == 262_144)
        #expect(MLXModelLoader.contextLength(requested: 0, trained: 262_144) == 8192)
        #expect(MLXModelLoader.contextLength(requested: 0, trained: 4096) == 4096)
        #expect(MLXModelLoader.contextLength(requested: -1, trained: 1_048_576) == 8192)
        #expect(MLXModelLoader.contextLength(requested: 4096, trained: 0) == 4096)
        #expect(MLXModelLoader.contextLength(requested: 0, trained: 0) == 8192)
    }
}
