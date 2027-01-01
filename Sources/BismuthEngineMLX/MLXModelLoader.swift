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
    /// Set only for a model loaded through the VLM factory; it can see pictures.
    var vision: MLXVisionFamily? = nil
    var prepared: PreparedTokens? = nil
    var imageTokenPixels: Int? = nil             // Qwen: pixels on one side that one token covers
    var imageMinTokens: Int? = nil
    var imageMaxTokens: Int? = nil               // Qwen: the library stops a picture at this many tokens
    var imageLimits = UserInput.Processing()
    /// The control-token texts that stay plain text in messages, tools and card, and how a prompt is cut around them.
    var controlTokens = ControlTokenGuard(control: [], userDefined: [], template: nil)
    var pieceMode = PieceEncoding.Mode.plain
    var canSeeImages: Bool { vision != nil && prepared != nil }

    /// The messages with their markers and the media in marker order. Any look-alike text the user typed is made harmless.
    /// Without pictures or clips (or on a model that can't see) the messages come back exactly as they were.
    func mediaPlan(_ messages: [WireMessage]) -> MLXPictures.Plan {
        guard canSeeImages, let vision else { return MLXPictures.Plan(messages: messages, inputs: []) }
        return MLXPictures.plan(messages, family: vision)
    }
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

    /// From the folder's added tokens, the list swift-transformers splits text by. Not readable: no tokens, and a line says so.
    static func controlTokens(in folder: URL, template: String?) -> ControlTokenGuard {
        let added = MLXAddedTokens.read(folder.appendingPathComponent("tokenizer.json"))
        if added == nil {
            EngineReply.diagnostic("the tokenizer's added tokens couldn't be read", prefix: "bismuth-engine-mlx")
        }
        return ControlTokenGuard(control: added?.control ?? [], userDefined: added?.userDefined ?? [], template: template)
    }

    /// Throws "Not an MLX model folder" when MLXFolder.read fails, and "This MLX model type (<t>) isn't supported." when no factory has the type.
    static func load(path: String, requestedContext: Int) async throws -> MLXLoadedModel {
        let url = URL(fileURLWithPath: path)
        guard let folder = MLXFolder.read(url) else { throw MLXLoadError(description: "Not an MLX model folder") }
        if let missing = folder.missingWeights { throw MLXLoadError(description: missing) }
        guard let kind = await factory(for: folder.modelType) else {
            throw MLXLoadError(description: "This MLX model type (\(folder.modelType)) isn't supported.")
        }
        var container: ModelContainer?
        var prepared: PreparedTokens?
        if folder.vision != nil, await VLMTypeRegistry.shared.contains(folder.modelType) {
            let box = PreparedTokens()
            do {
                container = try await VLMModelFactory.shared.loadContainer(from: url, using: FolderTokenizerLoader(prepared: box))
                prepared = box
            } catch {
                // Fall back to the text-only route when the LLM factory knows the type; otherwise this is the error.
                guard await LLMTypeRegistry.shared.contains(folder.modelType) else { throw error }
                EngineReply.diagnostic("image support didn't load, using text only", prefix: "bismuth-engine-mlx")
            }
        }
        if container == nil {
            let loader = FolderTokenizerLoader()
            switch kind {
            case .llm: container = try await LLMModelFactory.shared.loadContainer(from: url, using: loader)
            case .vlm: container = try await VLMModelFactory.shared.loadContainer(from: url, using: loader)
            }
        }
        guard let container else { throw MLXLoadError(description: "The model didn't load.") }
        let renderer = PromptRenderer(template: folder.chatTemplate, bosToken: folder.bosToken, eosToken: folder.eosToken)
        let probe = renderer.probe()
        var loaded = MLXLoadedModel(container: container, folder: folder, renderer: renderer, path: path,
                                    contextLength: contextLength(requested: requestedContext, trained: folder.info.contextLength),
                                    toolFormat: probe.toolFormat)
        loaded.controlTokens = controlTokens(in: url, template: folder.chatTemplate)
        let tokens = loaded.controlTokens.tokens
        loaded.pieceMode = await container.perform { context in
            PieceEncoding.detect(tokens: tokens) { context.tokenizer.encode(text: $0, addSpecialTokens: false) }
        }
        if let family = folder.vision, let prepared {
            loaded.vision = family
            loaded.prepared = prepared
            if family.isQwen, let side = MLXPictures.qwenTokenSide(configURL: url.appendingPathComponent("config.json")) {
                loaded.imageTokenPixels = side
                loaded.imageMinTokens = MLXPictures.qwenMinimumTokens
                loaded.imageMaxTokens = MLXPictures.qwenMaximumTokens
                loaded.imageLimits = MLXPictures.limits(minimumTokens: MLXPictures.qwenMinimumTokens, tokenSide: side)
            }
        }
        return loaded
    }
}
