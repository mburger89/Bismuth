@testable import BismuthCore
import Foundation
import Testing

@Suite struct ChatLogBareCallTests {
    @Test func bareJSONReplyBecomesACallAndLeavesNoText() {
        let spec = ToolCallParserTests.spec("read_file", ["path": "string"])
        var log = ChatLog()
        log.appendUser("read it")
        log.beginReply(modelName: "m", parser: ToolCallParser(format: .hermesJSON, specs: [spec]))
        for piece in ["```json\n{\"name\": \"read_file\", ", "\"arguments\": {\"path\": \"/tmp/a\"}}\n```"] { log.applyPiece(piece) }
        log.finishReply(nil)
        let kinds = log.blocks.map { block -> String in
            switch block {
            case .user: "user"
            case .assistantText: "text"
            case .tool: "tool"
            default: "other"
            }
        }
        #expect(kinds == ["user", "tool"])
        #expect(log.takeToolCalls().map(\.call.name) == ["read_file"])
    }
}
