import BismuthEngineCommon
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

    /// True when the model's memory is a sliding window: its chats are not saved.
    let hasSlidingWindow: Bool
    /// True when the model may work differently at another context length (long and short rope factors).
    let scalesWithContext: Bool

    /// The text of the vocab's BOS token, nil when it has none.
    let bosText: String?
    /// The text of the vocab's BOS token for chat templates, empty when it has none. Unlike `bosText` it ignores `add_bos`.
    let bosToken: String
    /// The text of the vocab's EOS token for chat templates, empty when it has none.
    let eosToken: String
    /// The context length the model was trained for; 0 when unknown.
    let trainedContext: Int

    /// The marker texts Bismuth's parsers read out of the stream. A model that marks one as a control token (Qwen4 does)
    /// would otherwise render as nothing, so these are shown as text; every other control token stays hidden.
    static let streamMarkers = ["<think>", "</think>", "<tool_call>", "</tool_call>"]

    /// Token ids that render as text even though the vocab marks them as control tokens: the ones where a marker
    /// tokenizes to exactly one token whose special piece is that marker.
    let markerTokens: Set<llama_token>

    /// Finds the text of the vocab's control tokens in messages, tools and cards, where it is only text.
    let controlTokens: ControlTokenGuard
    /// How a prompt cut there is tokenized.
    let pieceMode: PieceEncoding.Mode

    /// The token texts of `0..<count` by their attributes: control and unknown tokens, and user-defined ones.
    static func tokenLists(count: llama_token, attribute: (llama_token) -> llama_token_attr,
                           text: (llama_token) -> String?) -> (control: [String], userDefined: [String]) {
        var control: [String] = [], userDefined: [String] = []
        for token in 0..<max(0, count) {
            let bits = attribute(token).rawValue
            let isControl = bits & (LLAMA_TOKEN_ATTR_CONTROL.rawValue | LLAMA_TOKEN_ATTR_UNKNOWN.rawValue) != 0
            guard isControl || bits & LLAMA_TOKEN_ATTR_USER_DEFINED.rawValue != 0,
                  let text = text(token), !text.isEmpty else { continue }
            if isControl { control.append(text) } else { userDefined.append(text) }
        }
        return (control, userDefined)
    }

    static func controlGuard(vocab: OpaquePointer, template: String?) -> ControlTokenGuard {
        let lists = tokenLists(count: llama_vocab_n_tokens(vocab), attribute: { llama_vocab_get_attr(vocab, $0) },
                               text: { token in llama_vocab_get_text(vocab, token).map { String(cString: $0) } })
        return ControlTokenGuard(control: lists.control, userDefined: lists.userDefined, template: template)
    }

    /// The ids of `text`, control-token texts read as their tokens. `addSpecial` adds the BOS and EOS the vocab asks for.
    static func tokenIDs(_ vocab: OpaquePointer, _ text: String, addSpecial: Bool) throws -> [llama_token] {
        var utf8 = Array(text.utf8)
        guard utf8.count < Int(Int32.max) / 2 else { throw LlamaEngineError(description: "prompt too large to tokenize") }
        let length = Int32(utf8.count)
        var capacity = utf8.count / 2 + 16
        while true {
            var out = [llama_token](repeating: 0, count: capacity)
            let count = utf8.withUnsafeMutableBytes { raw -> Int32 in
                let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                return llama_tokenize(vocab, base, length, &out, Int32(capacity), addSpecial, true)
            }
            if count >= 0 { return Array(out[0..<Int(count)]) }
            if count == Int32.min { throw LlamaEngineError(description: "prompt too large to tokenize") }
            capacity = Int(-count)
        }
    }

    /// The pure decision: for each marker, its single token when `tokenize` gives one and `piece` renders it as the marker.
    static func markerTokenSet(markers: [String], tokenize: (String) -> [llama_token], piece: (llama_token) -> String?) -> Set<llama_token> {
        var result = Set<llama_token>()
        for marker in markers {
            let tokens = tokenize(marker)
            if tokens.count == 1, piece(tokens[0]) == marker { result.insert(tokens[0]) }
        }
        return result
    }

    /// "message" or "message: cause" when the library logged an error.
    static func failure(_ message: String) -> LlamaEngineError {
        let cause = LlamaRuntime.takeLastError()
        return LlamaEngineError(description: cause.isEmpty ? message : "\(message): \(cause)")
    }

    /// `loadMTP` also loads the model's MTP layers (or, for an `mtp-*.gguf`, the layers that are all it has).
    init(path: String, gpuLayers: Int, loadMTP: Bool = false) throws {
        _ = LlamaRuntime.shared
        _ = LlamaRuntime.takeLastError()
        var params = llama_model_default_params()
        params.n_gpu_layers = Int32(clamping: gpuLayers)
        params.load_mode = LLAMA_LOAD_MODE_MMAP
        params.lazy_mode = LLAMA_LAZY_MODE_AUTO   // stated, not assumed: huge marked tensors (Qwen4 n-gram table) stay on disk
        params.load_mtp = loadMTP
        guard let model = llama_model_load_from_file(path, params) else {
            throw Self.failure("could not load model file")
        }
        pointer = model
        vocab = llama_model_get_vocab(model)
        trainedContext = Int(max(0, llama_model_n_ctx_train(model)))
        bosText = Self.bosPiece(vocab)
        bosToken = Self.piece(vocab, llama_vocab_bos(vocab)) ?? ""
        eosToken = Self.piece(vocab, llama_vocab_eos(vocab)) ?? ""
        let architecture = Self.metadataString(model, "general.architecture") ?? ""
        hasExperts = Self.metadataString(model, "\(architecture).expert_count").flatMap { Int($0) }.map { $0 > 0 } ?? false
        hasSlidingWindow = llama_model_n_swa(model) > 0
        // Every model with two sets of factors names the length it was first trained for.
        scalesWithContext = Self.metadataString(model, "\(architecture).rope.scaling.original_context_length") != nil
        chatTemplate = llama_model_chat_template(model, nil).map { String(cString: $0) }
        let vocab = self.vocab
        let guardian = Self.controlGuard(vocab: vocab, template: chatTemplate)
        controlTokens = guardian
        pieceMode = try PieceEncoding.detect(tokens: guardian.tokens) { try Self.tokenIDs(vocab, $0, addSpecial: false) }
        markerTokens = Self.markerTokenSet(markers: Self.streamMarkers, tokenize: { text in
            var utf8 = Array(text.utf8)
            var out = [llama_token](repeating: 0, count: 8)
            let count = utf8.withUnsafeMutableBytes { raw -> Int32 in
                llama_tokenize(vocab, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), &out, 8, false, true)
            }
            return count > 0 ? Array(out[0..<Int(count)]) : []
        }, piece: { Self.piece(vocab, $0) })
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
