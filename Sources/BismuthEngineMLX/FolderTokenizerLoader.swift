// Copied from Plexus (Sources/PlexusLLM/FolderTokenizerLoader.swift), the same author's MetalUI/MLX app.
import Foundation
import MLXLMCommon
import Tokenizers

/// Loads a tokenizer from a model folder with swift-transformers. Reads local files only; nothing is downloaded.
/// With `prepared`, the tokenizer can hand our own rendered prompt to a picture processor (see `PictureShimTokenizer`).
struct FolderTokenizerLoader: MLXLMCommon.TokenizerLoader {
    var prepared: PreparedTokens?

    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let bridge = TokenizerBridge(try await AutoTokenizer.from(modelFolder: directory))
        guard let prepared else { return bridge }
        return PictureShimTokenizer(base: bridge, prepared: prepared)
    }
}

/// Presents a swift-transformers tokenizer as an mlx-swift-lm one. The two protocols differ in the name of the
/// decode argument and in the missing-template error.
struct TokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
