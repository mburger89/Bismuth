import Foundation
@testable import BismuthCore
@testable import BismuthWire

/// A local chat with a bit of everything a file can hold. `Fixtures/local-chat.json` is this record as the code before agent
/// chats wrote it.
enum LocalChatFixture {
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/local-chat.json")

    static func record() -> ChatRecord {
        let date = Date(timeIntervalSince1970: 1_700_000_000.5)
        let image = ImageAttachment(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "cat.png", file: "cat.png",
                                    pixelWidth: 4, pixelHeight: 3, byteCount: 12, sentAsImage: true)
        let call = ToolCall(id: "call-4", name: "web_read", arguments: ["url": .string("https://example.com"), "limit": .number(3)])
        var record = ChatRecord(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, createdAt: date,
                                updatedAt: date.addingTimeInterval(60), modelID: "model-x", blocks: [
            .user(id: "u1", text: "Look at this\n\nplease", images: [image]),
            .thinking(id: "t2", text: "hmm"),
            .assistant(id: "a3", text: "Reading.", modelName: "Qwen"),
            .tool(id: "k4", record: ToolBlockRecord(call: call, status: .done, result: "ok", url: "https://example.com",
                                                    finishedAt: date.addingTimeInterval(5), reply: 1)),
            .user(id: "u5", text: "and this"),
            .notice(id: "n6", kind: .info, text: "Stopped."),
        ])
        record.permissionLevel = .trusted
        record.taskCard = TaskCardState(current: TaskCard(goal: CardLine(text: "read it", by: .user),
                                                       plan: [PlanItem(text: "read", status: .done)], updatedAt: date, updatedBy: .model))
        record.steeredUserIDs = ["u5"]
        record.hidesToolPictures = true
        record.extraFields = ["laterField": .object(["a": .int(1), "b": .array([.bool(true), .null])])]
        record.blockExtras = ["a3": ["laterKey": .string("kept")]]
        record.unknownBlocks = [ChatRecord.UnknownBlock(afterBlockID: "u5", raw: .object(["kind": .string("later"), "id": .string("z9")]))]
        return record
    }
}
