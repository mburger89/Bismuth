import BismuthCore
import Foundation
import Testing
@testable import BismuthEngineMLX

struct MLXStreamDecoderTests {
    private func run(_ decoder: inout MLXStreamDecoder, _ ids: [Int]) -> [String] {
        ids.map { decoder.append($0) } + [decoder.finish()]
    }

    @Test func splitMultibyteCharacterIsHeldBack() {
        let tok = FakeTokenizer(pieces: [1: [0xC3], 2: [0xA9]])
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: false)
        #expect(decoder.append(1) == "")
        #expect(decoder.append(2) == "é")
        #expect(decoder.finish() == "")
    }

    @Test func streamedTextEqualsFullDecode() {
        let text = "Hello, wörld 🎉 done.\nSecond line é!"
        let (ids, pieces) = FakeTokenizer.byteTokens(text)
        let tok = FakeTokenizer(pieces: pieces)
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: false)
        let outputs = run(&decoder, ids)
        #expect(!outputs.joined().contains("\u{FFFD}"))
        #expect(outputs.joined() == tok.decode(tokenIds: ids, skipSpecialTokens: true))
        #expect(outputs.joined() == text)
    }

    @Test func sentencePieceSpaceIsKept() {
        let tok = FakeTokenizer(pieces: [1: Array("Hello".utf8), 2: Array("\u{2581}world".utf8)], sentencePieceSpaces: true)
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: false)
        #expect(run(&decoder, [1, 2]).joined() == "Hello world")
    }

    @Test func specialTokensDroppedButAddedTokensKept() {
        let tok = FakeTokenizer(pieces: [1: Array("<|im_end|>".utf8), 2: Array("<think>".utf8)], special: [1])
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: false)
        #expect(decoder.append(1) == "")
        #expect(decoder.append(2) == "<think>")
    }

    @Test func keepSpecialTokensForInkling() {
        let tok = FakeTokenizer(pieces: [1: Array("<|im_end|>".utf8)], special: [1])
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: true)
        #expect(decoder.append(1) == "<|im_end|>")
    }

    @Test func incompleteTailIsDroppedAtFinish() {
        let tok = FakeTokenizer(pieces: [1: [0xC3]])
        var decoder = MLXStreamDecoder(tokenizer: tok, keepSpecialTokens: false)
        #expect(decoder.append(1) == "")
        #expect(decoder.finish() == "")
    }

    @Test func qwenToolCallStreamsToAParsedCall() {
        let text = "<think>\nok\n</think>\n\n<tool_call>\n<function=read_file>\n<parameter=path>\nnotes.txt\n</parameter>\n</function>\n</tool_call>"
        let bytes = Array(text.utf8)
        var pieces: [Int: [UInt8]] = [:]
        var ids: [Int] = []
        for (index, start) in stride(from: 0, to: bytes.count, by: 3).enumerated() {
            pieces[index] = Array(bytes[start..<min(start + 3, bytes.count)])
            ids.append(index)
        }
        var decoder = MLXStreamDecoder(tokenizer: FakeTokenizer(pieces: pieces), keepSpecialTokens: false)
        let spec = ToolSpec(name: "read_file", description: "Read a file.",
                            parameters: .object(["type": .string("object"),
                                                 "properties": .object(["path": .object(["type": .string("string")])])]),
                            isReadOnly: true, group: .files)
        var splitter = ThinkingSplitter(startsInThinking: false)
        var parser = ToolCallParser(format: .qwenXML, specs: [spec])
        var thinking = "", calls: [ToolCall] = []
        func take(_ parsed: [ParsedPiece]) {
            for piece in parsed { if case .call(let call) = piece { calls.append(call) } }
        }
        for text in run(&decoder, ids) {
            for output in splitter.feed(text) {
                switch output {
                case .thinking(let t): thinking += t
                case .answer(let a): take(parser.feed(a))
                case .reclassifyAsThinking: break
                }
            }
        }
        take(parser.flush())
        #expect(calls.count == 1)
        #expect(calls.first?.name == "read_file")
        #expect(calls.first?.arguments == ["path": .string("notes.txt")])
        #expect(thinking == "\nok\n")
    }
}
