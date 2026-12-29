import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct LongChatCostTests {
    private static let words = ["river", "lantern", "seven", "quiet", "harbor", "paper", "window", "gentle", "orbit", "maple"]

    private static func sentence(_ seed: Int, _ count: Int) -> String {
        (0..<count).map { words[(seed &* 7 &+ $0 &* 13) % words.count] }.joined(separator: " ") + "."
    }

    /// `turns` of a message, a thought, a tool step and a reply, with their times.
    private static func longChat(turns: Int, linked: Bool = false) -> ChatLog {
        var blocks: [ChatBlock] = []
        var times: [String: Date] = [:]
        var seconds: [String: Double] = [:]
        for i in 0..<turns {
            var reply = sentence(i, 18) + " " + sentence(i + 3, 14)
            if i % 5 == 1 { reply += "\n\n- " + sentence(i, 5) + "\n- " + sentence(i + 1, 6) }
            if linked { reply += " [page \(i)](https://a.example/\(i))" }
            if i % 7 == 2 { reply += "\n\n```swift\nprint(total)\n```" }
            let call = ToolCall(id: "call\(i)", name: "read_file", arguments: ["path": .string("notes/page-\(i).txt")])
            blocks += [.user(id: "u\(i)", text: sentence(i, 6 + i % 11)), .thinking(id: "t\(i)", text: sentence(i + 1, 20)),
                       .tool(id: "c\(i)", record: ToolBlockRecord(call: call, status: .done, result: "r")),
                       .assistantText(id: "a\(i)", text: reply, modelName: "m")]
            for id in ["u\(i)", "a\(i)"] { times[id] = Date(timeIntervalSince1970: 1_790_000_000 + Double(blocks.count) * 90) }
            seconds["t\(i)"] = Double(2 + i % 9)
        }
        var log = ChatLog(blocks: blocks)
        log.restoreTimes(times, thinkingSeconds: seconds)
        return log
    }

    /// Element requests of each of 200 streamed words under a long chat, one frame a word.
    private func costs(linked: Bool = false) throws -> [Int] {
        let host = StubHost()
        host.log = Self.longChat(turns: 250, linked: linked)
        host.log.appendUser("go")
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("first ")
        let window = try TestWindow(size: Size(width: Pixels(770), height: Pixels(690))) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<6 { window.tick() }
        return (0..<200).map { i in
            host.log.applyPiece(Self.words[(i * 3) % Self.words.count] + (i % 40 == 39 ? ".\n\n" : " "))
            window.tick()
            return window.lastFrameWork.elementRequests + window.lastFrameWork.redoneElementRequests
        }
    }

    /// The usual word is what the app's own rows cost. The mean is higher: in a long chat MetalUI often cannot move the rows
    /// above after a line wraps, and builds them again for some words.
    @Test func aStreamedWordInALongChatStaysInBudget() throws {
        let costs = try costs()
        let usual = costs.sorted()[costs.count / 2], mean = costs.reduce(0, +) / costs.count
        print("MEASURE long chat word, median / mean:", usual, mean)
        #expect(usual <= 63)
        #expect(mean <= 80)
    }

    /// A link in every reply costs no more than the same limits allow.
    @Test func linksInRepliesKeepTheBudget() throws {
        let costs = try costs(linked: true)
        let usual = costs.sorted()[costs.count / 2], mean = costs.reduce(0, +) / costs.count
        print("MEASURE long chat word with links, median / mean:", usual, mean)
        #expect(usual <= 63)
        #expect(mean <= 80)
    }
}
