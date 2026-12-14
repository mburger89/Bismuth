import Foundation
import MLXLMCommon

/// A tokenizer stand-in: ids map to UTF-8 byte pieces, some ids are special, and decode concatenates the pieces. With
/// `sentencePieceSpaces`, a piece starting with "▁" decodes to a space plus the rest unless it is the first token of the call.
struct FakeTokenizer: MLXLMCommon.Tokenizer {
    var pieces: [Int: [UInt8]]
    var special: Set<Int> = []
    var sentencePieceSpaces = false

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        var bytes: [UInt8] = []
        for (index, id) in tokenIds.enumerated() {
            if skipSpecialTokens, special.contains(id) { continue }
            var piece = pieces[id] ?? []
            if sentencePieceSpaces, let text = String(bytes: piece, encoding: .utf8), text.hasPrefix("\u{2581}") {
                piece = Array((index == 0 ? String(text.dropFirst()) : " " + text.dropFirst()).utf8)
            }
            bytes += piece
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] { [] }

    /// One token per byte of `text`, registering the bytes as pieces from `base`.
    static func byteTokens(_ text: String, base: Int = 1000) -> (ids: [Int], pieces: [Int: [UInt8]]) {
        var pieces: [Int: [UInt8]] = [:]
        let ids = Array(text.utf8).enumerated().map { index, byte -> Int in
            pieces[base + index] = [byte]
            return base + index
        }
        return (ids, pieces)
    }
}
