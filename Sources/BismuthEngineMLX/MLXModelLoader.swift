import BismuthCore
import BismuthEngineCommon
import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM

enum MLXFactoryKind: Equatable { case llm, vlm }

struct MLXLoadedModel: @unchecked Sendable {     // ModelContainer serializes its own access
    let container: ModelContainer
    let folder: MLXFolderInfo
    let renderer: PromptRenderer                 // legacyRender: nil
    let path: String
    let contextLength: Int
    let toolFormat: ToolFormat                   // from renderer.probe()
}

struct MLXLoadError: Error, CustomStringConvertible {
    let description: String
}

enum MLXModelLoader {
    /// LLM factory when LLMTypeRegistry has the type (Qwen3.5 goes this way), else VLM factory, else nil.
    static func factory(for modelType: String) async -> MLXFactoryKind? {
        if await LLMTypeRegistry.shared.contains(modelType) { return .llm }
        if await VLMTypeRegistry.shared.contains(modelType) { return .vlm }
        return nil
    }

    /// requested > 0: min(requested, trained) (trained 0 = unknown: requested). Otherwise the new-chat default (8192, or trained when smaller).
    static func contextLength(requested: Int, trained: Int) -> Int {
        if requested > 0 { return trained > 0 ? min(requested, trained) : requested }
        return ModelSettings.defaultContext(trained: trained)
    }

    /// Throws "Not an MLX model folder" when MLXFolder.read fails, and "This MLX model type (<t>) isn't supported." when no factory has the type.
    static func load(path: String, requestedContext: Int) async throws -> MLXLoadedModel {
        let url = URL(fileURLWithPath: path)
        guard let folder = MLXFolder.read(url) else { throw MLXLoadError(description: "Not an MLX model folder") }
        if let missing = folder.missingWeights { throw MLXLoadError(description: missing) }
        guard let kind = await factory(for: folder.modelType) else {
            throw MLXLoadError(description: "This MLX model type (\(folder.modelType)) isn't supported.")
        }
        let loader = FolderTokenizerLoader()
        let container: ModelContainer
        switch kind {
        case .llm: container = try await LLMModelFactory.shared.loadContainer(from: url, using: loader)
        case .vlm: container = try await VLMModelFactory.shared.loadContainer(from: url, using: loader)
        }
        let renderer = PromptRenderer(template: folder.chatTemplate, bosToken: folder.bosToken, eosToken: folder.eosToken)
        let probe = renderer.probe()
        return MLXLoadedModel(container: container, folder: folder, renderer: renderer, path: path,
                              contextLength: contextLength(requested: requestedContext, trained: folder.info.contextLength),
                              toolFormat: probe.toolFormat)
    }
}
