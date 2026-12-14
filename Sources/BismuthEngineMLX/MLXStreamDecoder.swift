import Foundation
import MLXLMCommon

/// Turns sampled token ids into text that is certain: a character split over several tokens is held back until it is
/// whole, and a SentencePiece space is kept. Built on the library's incremental detokenizer over a tokenizer whose
/// `decode` has the special-token policy fixed.
struct MLXStreamDecoder {
    private var detokenizer: NaiveStreamingDetokenizer

    /// keepSpecialTokens: false drops tokens marked special (<|im_end|>) and keeps added non-special ones (<think>, <tool_call>),
    /// matching llama_token_to_piece(special: false); true for Inkling, whose control tokens the translator reads.
    init(tokenizer: any MLXLMCommon.Tokenizer, keepSpecialTokens: Bool) {
        detokenizer = NaiveStreamingDetokenizer(tokenizer: SpecialPolicyTokenizer(base: tokenizer, skipSpecial: !keepSpecialTokens))
    }

    /// The text that is now certain; "" while held back.
    mutating func append(_ token: Int) -> String {
        detokenizer.append(token: token)
        return detokenizer.next() ?? ""
    }

    /// The rest, without a trailing U+FFFD.
    mutating func finish() -> String {
        var rest = detokenizer.finish() ?? ""
        while rest.last == "\u{FFFD}" { rest.removeLast() }
        return rest
    }
}

/// Forwards to a tokenizer, but decodes with a fixed `skipSpecialTokens`.
private struct SpecialPolicyTokenizer: MLXLMCommon.Tokenizer {
    let base: any MLXLMCommon.Tokenizer
    let skipSpecial: Bool

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecial) }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
