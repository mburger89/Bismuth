@testable import BismuthEngine
import BismuthCore
import Foundation
import llama
import Testing

/// The lazy tool grammar's trigger, run by llama itself (its std::regex and its grammar) over a made-up vocabulary: no model.
@Suite struct ToolGrammarTriggerTests {
    /// What may follow the marker in the token that completes it: the start of a call, or nothing.
    static let accepted = ["", "\n", " ", "\n  ", "{", "{\"", "{ \"", " {\"", "\n{\"", "\n{\n  \"", "{\"na", "{\"name", "{\"name\"",
                           "{\"name\":", "{\"name\": ", "{\"name\": \""]
    /// What the grammar would refuse there.
    static let refused = ["\"", "\">", "</", "\n\n", "  ", " \n", "\r\n", "{}", "[", " (", "x", "{x", "{\"x", "{\"name\"}", "</tool_call>"]

    @Test(arguments: accepted) func aCallWakesTheGrammar(tail: String) throws {
        // The marker ending a token, joined with what follows, and after other text.
        for pieces in [["<tool_call", ">" + tail], ["<tool_call>" + tail], ["Sure. ", "<tool", "_call>" + tail]] {
            let trigger = try Trigger(pieces)
            #expect(trigger.wakes(after: pieces), "\(pieces)")
        }
        let trigger = try Trigger(["<tool_call>", tail])
        #expect(trigger.wakes(after: tail.isEmpty ? ["<tool_call>"] : ["<tool_call>", tail]))
    }

    // In a child process: an exception out of llama ends the process.
    @Test func textTheGrammarRefusesLeavesItAsleep() async {
        await #expect(processExitsWith: .success) {
            for tail in ToolGrammarTriggerTests.refused {
                for pieces in [["<tool_call", ">" + tail], ["<tool_call>" + tail]] {
                    let trigger = try Trigger(pieces + ["x", "<tool_call>", "\n"])
                    #expect(!trigger.wakes(after: pieces), "\(pieces)")
                    #expect(!trigger.wakes(after: pieces + ["x"]), "\(pieces)")
                    // A later call in the same reply still wakes it.
                    #expect(trigger.wakes(after: pieces + ["x", "<tool_call>", "\n"]), "\(pieces)")
                }
            }
        }
    }

    @Test func aLongReplyStaysAsleep() async {
        await #expect(processExitsWith: .success) {
            let prose = String(repeating: "Some words. ", count: 4200)
            let falseStarts = String(repeating: "<tool_call>x ", count: 4000)
            for text in [prose, falseStarts] {
                let trigger = try Trigger([text, "<tool_call>"])
                #expect(!trigger.wakes(after: [text]))
                #expect(trigger.wakes(after: [text, "<tool_call>"]))
            }
        }
    }
}

/// A vocabulary-only llama model whose tokens are the given pieces.
private struct Trigger {
    private let model: OpaquePointer
    private let ids: [String: llama_token]

    init(_ pieces: [String]) throws {
        // `zzz` is the probe: no part of a call allows it.
        var tokens = ["<unk>", "<s>", "</s>", "zzz"] + (0..<256).map { String(format: "<0x%02X>", $0) }
        var types: [Int32] = [2, 3, 3, 1] + Array(repeating: 6, count: 256)
        var ids: [String: llama_token] = [:]
        for piece in pieces where !piece.isEmpty && ids[piece] == nil {
            ids[piece] = llama_token(tokens.count)
            tokens.append(piece.replacingOccurrences(of: " ", with: "\u{2581}"))
            types.append(1)
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "vocab-\(UUID().uuidString).gguf")
        try Self.gguf(tokens: tokens, types: types).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var params = llama_model_default_params()
        params.vocab_only = true
        model = try #require(llama_model_load_from_file(file.path, params))
        self.ids = ids
    }

    /// Feeds the pieces to a fresh lazy grammar, as generation does, and says whether it now masks.
    func wakes(after pieces: [String]) -> Bool {
        let vocab = llama_model_get_vocab(model)
        let tool = ToolSpec(name: "read_file", description: "", parameters: .object([:]), isReadOnly: true, group: .files)
        let gbnf = ToolGrammar.gbnf(for: [tool])
        let sampler = ToolGrammar.triggerPattern.withCString { pattern -> UnsafeMutablePointer<llama_sampler>? in
            var patterns: [UnsafePointer<CChar>?] = [pattern]
            return llama_sampler_init_grammar_lazy_patterns(vocab, gbnf, "root", &patterns, 1, nil, 0)
        }
        guard let sampler else { return false }
        defer { llama_sampler_free(sampler) }
        for piece in pieces {
            guard let id = ids[piece] else { continue }
            llama_sampler_accept(sampler, id)
        }
        var probe = [llama_token_data(id: 3, logit: 0, p: 0)]
        return probe.withUnsafeMutableBufferPointer { buffer in
            var candidates = llama_token_data_array(data: buffer.baseAddress, size: 1, selected: -1, sorted: false)
            llama_sampler_apply(sampler, &candidates)
            return buffer[0].logit == -.infinity
        }
    }

    private static func gguf(tokens: [String], types: [Int32]) -> Data {
        var data = Data("GGUF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ text: String) {
            put(UInt64(text.utf8.count))
            data.append(contentsOf: text.utf8)
        }
        func key(_ name: String, type: UInt32) {
            string(name)
            put(type)
        }
        func array(_ name: String, of element: UInt32, count: Int) {
            key(name, type: 9)
            put(element)
            put(UInt64(count))
        }
        put(UInt32(3))
        put(UInt64(0))  // tensors
        put(UInt64(7))  // keys
        key("general.architecture", type: 8)
        string("llama")
        key("tokenizer.ggml.model", type: 8)
        string("llama")
        array("tokenizer.ggml.tokens", of: 8, count: tokens.count)
        tokens.forEach(string)
        array("tokenizer.ggml.scores", of: 6, count: tokens.count)
        tokens.forEach { _ in put(UInt32(0)) }
        array("tokenizer.ggml.token_type", of: 5, count: tokens.count)
        types.forEach { put($0) }
        key("tokenizer.ggml.bos_token_id", type: 4)
        put(UInt32(1))
        key("tokenizer.ggml.eos_token_id", type: 4)
        put(UInt32(2))
        return data
    }
}
