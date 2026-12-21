import Foundation
import Testing
@testable import BismuthCore

@Suite struct CompactionTypesTests {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func toolBlock(_ id: String, name: String = "read_file", args: [String: JSONValue] = [:],
                           status: ToolStatus = .done) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: args), status: status))
    }

    @Test func aRunningCallBehindAnEarlierUnfinishedOneIsWaiting() {
        func block(_ id: String, _ status: ToolStatus, reply: Int?) -> ChatBlock {
            .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: id, name: "watch_video", arguments: [:]), status: status, reply: reply))
        }
        let blocks = [block("a", .awaitingApproval, reply: 1), block("b", .running, reply: 1), block("c", .running, reply: 1),
                      block("d", .running, reply: 2), block("e", .done, reply: 3), block("f", .running, reply: 3),
                      block("g", .running, reply: nil), block("h", .running, reply: nil)]
        #expect(ToolSteps.waitingIDs(in: blocks) == ["b", "c"])
    }

    private func roundTrip(_ record: ChatRecord) throws -> (ChatRecord, String) {
        let data = try ChatDates.encoder().encode(record)
        return (try ChatDates.decoder().decode(ChatRecord.self, from: data), String(decoding: data, as: UTF8.self))
    }

    @Test func compactionBlockRoundTrips() throws {
        let compaction = CompactionRecord(
            summary: "Did things.", summarySkipped: false,
            covered: [BlockRange(first: "u1", last: "k4"), BlockRange(first: "a6", last: "k9")],
            clipped: ["k3", "k4"], coveredSteps: 2, trigger: .manual, hint: "focus on tests", modelName: "Qwen", at: date)
        var record = ChatRecord(title: "t", blocks: [StoredBlock(.user(id: "u1", text: "hi")),
                                                      StoredBlock(.compaction(id: "c10", record: compaction))])
        record.updatedAt = date
        let (back, json) = try roundTrip(record)
        #expect(json.contains("\"kind\":\"compaction\""))
        #expect(back.blocks == record.blocks)
        #expect(back.blocks[1].chatBlock == .compaction(id: "c10", record: compaction))
        #expect(back.unknownBlocks.isEmpty)
    }

    private func fullCard() -> TaskCard {
        var card = TaskCard(goal: CardLine(text: "Ship it", by: .user),
                            plan: [PlanItem(text: "a", status: .done), PlanItem(text: "b", status: .doing),
                                   PlanItem(text: "c", status: .todo)],
                            planBy: .model, now: CardLine(text: "b", by: .model), next: CardLine(text: "c", by: .app),
                            decisions: [CardLine(text: "use X", by: .user)],
                            earlier: [EarlierGoal(text: "old", done: true)], updatedAt: date, updatedBy: .user)
        card.decisions.append(CardLine(text: "avoid Y", by: .model))
        return card
    }

    @Test func taskCardRoundTrips() throws {
        let one = fullCard()
        var two = one
        two.goal = CardLine(text: "Ship it now", by: .user)
        let state = TaskCardState(current: two, history: [TaskCardSnapshot(afterBlockID: nil, card: TaskCard()),
                                                          TaskCardSnapshot(afterBlockID: "k3", card: one)])
        var record = ChatRecord(title: "t", blocks: [StoredBlock(.user(id: "u1", text: "hi"))])
        record.taskCard = state
        let (back, json) = try roundTrip(record)
        #expect(json.contains("\"taskCard\""))
        #expect(back.taskCard == state)
        #expect(back.extraFields["taskCard"] == nil)
        #expect(!two.isEmpty)
        #expect(TaskCard().isEmpty)
    }

    @Test func fileWithoutTaskCardDecodesNil() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
         "version":1,"blocks":[{"kind":"user","id":"u1","text":"hi"}]}
        """
        let rec = try ChatDates.decoder().decode(ChatRecord.self, from: Data(json.utf8))
        #expect(rec.taskCard == nil)
        let (_, out) = try roundTrip(rec)
        #expect(!out.contains("taskCard"))
    }

    @Test func unknownTopKeysStillRoundTrip() throws {
        var record = ChatRecord(title: "t", blocks: [StoredBlock(.user(id: "u1", text: "hi"))])
        record.taskCard = TaskCardState(current: fullCard(), history: [])
        record.extraFields["futureThing"] = .object(["a": .int(1)])
        let (back, json) = try roundTrip(record)
        #expect(back.extraFields == ["futureThing": .object(["a": .int(1)])])
        #expect(back.taskCard == record.taskCard)
        #expect(json.contains("futureThing"))
    }

    @Test func budgetsAreCapped() {
        #expect(TaskCard.budgetTokens(contextLength: 4_096) == 204)
        #expect(TaskCard.budgetTokens(contextLength: 32_768) == 400)
        #expect(TaskCard.pinnedBudgetTokens(contextLength: 4_096) == 205)
        #expect(TaskCard.pinnedBudgetTokens(contextLength: 32_768) == 800)
        #expect(TaskCard.pinnedBudgetTokens(contextLength: 8_192) == 419)
        #expect(TaskCard.wholeBudgetTokens(contextLength: 32_768) == 1_200)
    }

    @Test func generateParamsOmitsNilTaskCard() throws {
        let sampling = Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05)
        var params = GenerateParams(requestID: "r", messages: [], sampling: sampling, thinking: false)
        let bare = String(decoding: try JSONEncoder().encode(params), as: UTF8.self)
        #expect(!bare.contains("taskCard"))
        params.taskCard = "[Task card]"
        let with = String(decoding: try JSONEncoder().encode(params), as: UTF8.self)
        #expect(with.contains("\"taskCard\":\"[Task card]\""))
        let back = try JSONDecoder().decode(GenerateParams.self, from: Data(bare.utf8))
        #expect(back.taskCard == nil)
    }

    @Test func permissionsWithoutStepLimitDecode50() throws {
        let s = try JSONDecoder().decode(PermissionSettings.self, from: Data("{\"level\":\"trusted\"}".utf8))
        #expect(s.maxToolSteps == 50)
        #expect(PermissionSettings.stepLimitChoices == [20, 50, 100, 200, 0])
        var custom = s
        custom.maxToolSteps = 0
        let back = try JSONDecoder().decode(PermissionSettings.self, from: JSONEncoder().encode(custom))
        #expect(back.maxToolSteps == 0)
    }

    @Test func toolRecordWithoutFinishedAtDecodes() throws {
        let json = "{\"call\":{\"id\":\"c\",\"name\":\"read_file\",\"arguments\":{}},\"status\":\"done\"}"
        let record = try JSONDecoder().decode(ToolBlockRecord.self, from: Data(json.utf8))
        #expect(record.finishedAt == nil)
        var stamped = record
        stamped.finishedAt = date
        let back = try ChatDates.decoder().decode(ToolBlockRecord.self, from: ChatDates.encoder().encode(stamped))
        #expect(back.finishedAt == date)
    }

    @Test func chatGroupNeverDisabled() {
        let chat = ToolSpec(name: "task_update", description: "", parameters: .object([:]), isReadOnly: true, group: .chat)
        let files = ToolSpec(name: "read_file", description: "", parameters: .object([:]), isReadOnly: true, group: .files)
        var s = PermissionSettings.defaults(home: URL(fileURLWithPath: "/Users/test"))
        s.scopes.network = false
        s.scopes.shell = false
        #expect(PermissionPolicy.offeredTools([chat, files], settings: s, level: .trusted).map(\.name) == ["task_update", "read_file"])
        #expect(PermissionPolicy.decide(chat, settings: s, level: .trusted, tainted: false) == .run)
    }

    @Test func stepNumbersAreToolOrdinals() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "q"), .assistantText(id: "a2", text: "x", modelName: "m"),
                                   toolBlock("k3"), toolBlock("k4"), .assistantText(id: "a5", text: "y", modelName: "m"),
                                   toolBlock("k6")]
        #expect(ToolSteps.number(of: "k6", in: blocks) == 3)
        #expect(ToolSteps.number(of: "k3", in: blocks) == 1)
        #expect(ToolSteps.number(of: "a2", in: blocks) == nil)
        #expect(ToolSteps.number(of: "zz", in: blocks) == nil)
        #expect(ToolSteps.block(step: 2, in: blocks)?.id == "k4")
        #expect(ToolSteps.block(step: 0, in: blocks) == nil)
        #expect(ToolSteps.block(step: 4, in: blocks) == nil)
        #expect(ToolSteps.numbers(in: blocks) == ["k3": 1, "k4": 2, "k6": 3])
    }

    @Test func targetIsPathUrlCommandOrQuery() {
        func target(_ args: [String: JSONValue]) -> String? {
            guard case .tool(_, let r) = toolBlock("k1", args: args) else { return nil }
            return ToolSteps.target(of: r)
        }
        #expect(target(["path": .string("/a/b.txt")]) == "/a/b.txt")
        #expect(target(["url": .string("https://x.dev")]) == "https://x.dev")
        #expect(target(["command": .string("ls -la")]) == "ls -la")
        #expect(target(["query": .string("swift actors")]) == "swift actors")
        #expect(target(["path": .string("/p"), "command": .string("c")]) == "/p")
        #expect(target(["limit": .number(3)]) == nil)
        #expect(target([:]) == nil)
    }

    @Test func outcomeMapsStoredStatus() {
        let expected: [ToolStatus: FactOutcome] = [
            .done: .ok, .failed: .error, .blocked: .error, .denied: .denied, .stopped: .stopped, .notRun: .stopped,
            .awaitingApproval: .stopped, .waitingForBrowser: .stopped, .running: .stopped,
        ]
        for status in [ToolStatus.awaitingApproval, .waitingForBrowser, .running, .done, .denied, .failed, .blocked,
                       .stopped, .notRun] {
            let record = ToolBlockRecord(call: ToolCall(id: "c", name: "n", arguments: [:]), status: status)
            #expect(ToolSteps.outcome(of: record) == expected[status])
        }
    }
}
