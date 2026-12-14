import Foundation
import llama

struct LlamaEngineError: Error, CustomStringConvertible {
    var description: String
}

/// A GGUF model loaded with llama.cpp. Weights are memory-mapped; freed on deinit.
final class LlamaModel: @unchecked Sendable {
    let pointer: OpaquePointer
    let vocab: OpaquePointer
    /// The model's own chat template text, nil when the file has none.
    let chatTemplate: String?

    /// True for mixture-of-experts models (GGUF key `<architecture>.expert_count` above zero).
    let hasExperts: Bool

    /// The text of the vocab's BOS token, nil when it has none.
    let bosText: String?
    /// The text of the vocab's BOS token for chat templates, empty when it has none. Unlike `bosText` it ignores `add_bos`.
    let bosToken: String
    /// The text of the vocab's EOS token for chat templates, empty when it has none.
    let eosToken: String
    /// The context length the model was trained for; 0 when unknown.
    let trainedContext: Int

    /// "message" or "message: cause" when the library logged an error.
    static func failure(_ message: String) -> LlamaEngineError {
        let cause = LlamaRuntime.takeLastError()
        return LlamaEngineError(description: cause.isEmpty ? message : "\(message): \(cause)")
    }

    init(path: String, gpuLayers: Int) throws {
        _ = LlamaRuntime.shared
        _ = LlamaRuntime.takeLastError()
        var params = llama_model_default_params()
        params.n_gpu_layers = Int32(clamping: gpuLayers)
        params.load_mode = LLAMA_LOAD_MODE_MMAP
        guard let model = llama_model_load_from_file(path, params) else {
            throw Self.failure("could not load model file")
        }
        pointer = model
        vocab = llama_model_get_vocab(model)
        trainedContext = Int(max(0, llama_model_n_ctx_train(model)))
        bosText = Self.bosPiece(vocab)
        bosToken = Self.piece(vocab, llama_vocab_bos(vocab)) ?? ""
        eosToken = Self.piece(vocab, llama_vocab_eos(vocab)) ?? ""
        hasExperts = Self.metadataString(model, "general.architecture")
            .flatMap { Self.metadataString(model, "\($0).expert_count") }
            .flatMap { Int($0) }.map { $0 > 0 } ?? false
        chatTemplate = llama_model_chat_template(model, nil).map { String(cString: $0) }
    }

    private static func bosPiece(_ vocab: OpaquePointer) -> String? {
        let token = llama_vocab_bos(vocab)
        guard llama_vocab_get_add_bos(vocab) else { return nil }
        return piece(vocab, token)
    }

    private static func piece(_ vocab: OpaquePointer, _ token: llama_token) -> String? {
        guard token != LLAMA_TOKEN_NULL else { return nil }
        var buffer = [CChar](repeating: 0, count: 64)
        let count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        guard count > 0 else { return nil }
        return String(decoding: buffer[0..<Int(count)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func metadataString(_ model: OpaquePointer, _ key: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let count = llama_model_meta_val_str(model, key, &buffer, buffer.count)
        return count >= 0 ? String(cString: buffer) : nil
    }

    deinit { llama_model_free(pointer) }
}
