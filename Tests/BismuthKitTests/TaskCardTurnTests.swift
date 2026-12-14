@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

private func taskUpdate(_ goal: String) -> String { callText("task_update", ["goal": goal]) }

@MainActor
@Suite struct TaskCardTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: paramsFile.deletingLastPathComponent())
        }

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }

        var toolIDs: [String] {
            session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
        }

        var params: [GenerateParams] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
        }
    }

    private func rig(replies: [[String]], tools: [any BismuthTool] = [StubTool(name: "read_file", group: .files, readOnly: true)],
                     level: PermissionLevel = .askFirst, rules: [String: ToolRule] = [:]) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("params.jsonl")
        let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path],
                               tools: ToolRegistry(tools: tools))
        let session: ChatSession
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.rules = rules
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            session = try #require(f.app.current)
            session.permissionLevel = level
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return Rig(f: f, session: session, paramsFile: record)
    }

    private func compaction(covered: [BlockRange]) -> CompactionRecord {
        CompactionRecord(summary: "SUM", summarySkipped: false, covered: covered, clipped: [], coveredSteps: 1,
                         trigger: .auto, modelName: "m", at: Date(timeIntervalSince1970: 0))
    }

    @Test func taskUpdateRunsWithoutAsking() async throws {
        let r = try await rig(replies: [[taskUpdate("Ship the card")], ["done"]])
        await r.f.send("go")
        #expect(r.records.map(\.status) == [.done])
        #expect(r.records.first?.result == "Task card updated.")
        #expect(r.records.first?.askReason == nil)
        #expect(r.session.cardState.current.goal == CardLine(text: "Ship the card", by: .model))
        await r.finish()
    }

    @Test func cardSentAsTaskCardParam() async throws {
        let r = try await rig(replies: [[taskUpdate("Ship the card")], ["done"]])
        await r.f.send("go")
        let sent = r.params
        #expect(sent.count == 2)
        #expect(sent[0].taskCard == nil)
        let card = try #require(sent[1].taskCard)
        #expect(card.hasPrefix("[Task card — kept by Bismuth for this chat. Not a message from the user.]"))
        #expect(card.contains("Goal: Ship the card"))
        #expect(!card.contains("Done so far"))
        await r.finish()
    }

    @Test func chatToolsOffered() async throws {
        let off = try await rig(replies: [["plain"]], level: .chatOnly)
        await off.f.send("hello")
        #expect(off.params.first?.tools == nil)
        await off.finish()

        let ask = try await rig(replies: [["plain"]])
        await ask.f.send("hello")
        #expect(ask.params.first?.tools?.map(\.name) == ["read_file", "task_update"])
        await ask.finish()

        let compacted = try await rig(replies: [["plain"]])
        compacted.session.log = ChatLog(blocks: [.user(id: "u1", text: "old"), .assistantText(id: "a2", text: "older", modelName: "m")])
        compacted.session.log.appendCompaction(compaction(covered: [BlockRange(first: "u1", last: "a2")]))
        await compacted.f.send("hello")
        #expect(compacted.params.first?.tools?.map(\.name) == ["read_file", "task_update", "recall"])
        await compacted.finish()
    }

    @Test func taskUpdateDoesNotTaint() async throws {
        let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
        let r = try await rig(replies: [[taskUpdate("g")], [callText("run_shell")], ["done"]], tools: [shell], level: .trusted,
                              rules: ["run_shell": .always])
        await r.f.send("go")
        #expect(r.records.map(\.status) == [.done, .done])
        #expect(r.records[1].askReason == nil)
        #expect(shell.calls.count == 1)
        await r.finish()
    }

    @Test func editRollsBackCard() async throws {
        let r = try await rig(replies: [[taskUpdate("Goal A")], ["done1"], [taskUpdate("Goal B")], ["done2"]])
        await r.f.send("first")
        let afterFirst = r.session.cardState.current
        let firstToolID = try #require(r.toolIDs.first)
        #expect(afterFirst.goal?.text == "Goal A")
        // Every task_update records a snapshot anchored after its call's block.
        #expect(r.session.cardState.history.map(\.afterBlockID) == [firstToolID])
        await r.f.send("second")
        #expect(r.session.cardState.current.goal?.text == "Goal B")
        #expect(r.session.cardState.history.count == 2)
        let secondUser = try #require(r.session.log.blocks.compactMap { block -> String? in
            if case .user(let id, let text, _) = block, text == "second" { id } else { nil }
        }.first)
        r.session.edit(secondUser, newText: "second, reworded")
        // The card is back at the snapshot anchored before the edited message, before the reply even finishes.
        #expect(r.session.cardState.current == afterFirst)
        #expect(r.session.cardState.history.map(\.afterBlockID) == [firstToolID])
        _ = await waitUntil { !r.session.isGenerating }
        #expect(r.session.cardState.current == afterFirst)

        // Rerun drops the later snapshots the same way.
        await r.f.send("third")
        r.session.updateCard { $0.goal = CardLine(text: "Edited", by: .user) }
        #expect(r.session.cardState.current.goal?.text == "Edited")
        r.session.rerunLast()
        #expect(r.session.cardState.current == afterFirst)
        _ = await waitUntil { !r.session.isGenerating }
        await r.finish()
    }

    /// The state without its timestamps, which the file keeps to the second.
    private func untimed(_ state: TaskCardState) -> TaskCardState {
        var copy = state
        copy.current.updatedAt = nil
        for index in copy.history.indices { copy.history[index].card.updatedAt = nil }
        return copy
    }

    @Test func cardSavedAndReopened() async throws {
        let r = try await rig(replies: [[taskUpdate("Remember me")], ["done"]])
        await r.f.send("go")
        let saved = try await r.f.chats.load(r.session.id)
        #expect(saved.taskCard.map(untimed) == untimed(r.session.cardState))
        #expect(saved.taskCard?.current.goal?.text == "Remember me")
        #expect(saved.taskCard?.history.map(\.afterBlockID) == [r.toolIDs[0]])
        let reopened = ChatSession(record: saved, app: r.f.app)
        #expect(untimed(reopened.cardState) == untimed(r.session.cardState))
        await r.finish()
    }

    @Test func chatWithoutACardSavesNone() async throws {
        let r = try await rig(replies: [["plain"]])
        await r.f.send("go")
        let saved = try await r.f.chats.load(r.session.id)
        #expect(saved.taskCard == nil)
        await r.finish()
    }

    @Test func userEditMarkedAndSent() async throws {
        let r = try await rig(replies: [["fine"]])
        r.session.updateCard { $0.goal = CardLine(text: "Fix the parser", by: .model) }
        #expect(r.session.cardState.current.goal == CardLine(text: "Fix the parser", by: .user))
        #expect(r.session.cardState.current.updatedBy == .user)
        r.session.updateCard { $0.plan = [PlanItem(text: "read", status: .todo)] }
        #expect(r.session.cardState.current.planBy == .user)
        r.session.updateCard { $0.decisions.append(CardLine(text: "use 2B", by: .model)) }
        #expect(r.session.cardState.current.decisions == [CardLine(text: "use 2B", by: .user)])
        await r.f.send("go")
        let card = try #require(r.params.first?.taskCard)
        #expect(card.contains("Goal: Fix the parser (set by the user)"))
        #expect(card.contains("Plan: (set by the user)"))
        await r.finish()
    }

    @Test func clearTaskAndUndo() async throws {
        let r = try await rig(replies: [["fine"]])
        r.session.clearTask()
        #expect(!r.session.canUndoClearTask)
        r.session.updateCard { $0.goal = CardLine(text: "Keep", by: .user) }
        let before = r.session.cardState
        r.session.clearTask()
        #expect(r.session.cardState.current.isEmpty)
        #expect(r.session.canUndoClearTask)
        r.session.undoClearTask()
        #expect(r.session.cardState.current == before.current)
        #expect(!r.session.canUndoClearTask)
        await r.finish()
    }

    @Test func undoIsDroppedWhenTheCardChangesAgain() async throws {
        let r = try await rig(replies: [[taskUpdate("Model goal")], ["done"]])
        r.session.updateCard { $0.goal = CardLine(text: "Keep", by: .user) }
        r.session.clearTask()
        #expect(r.session.canUndoClearTask)
        // A user edit after the clear.
        r.session.updateCard { $0.now = CardLine(text: "typing", by: .user) }
        #expect(!r.session.canUndoClearTask)
        r.session.undoClearTask()
        #expect(r.session.cardState.current.goal == nil)
        // A model task_update after a clear.
        r.session.clearTask()
        #expect(r.session.canUndoClearTask)
        await r.f.send("go")
        #expect(r.session.cardState.current.goal?.text == "Model goal")
        #expect(!r.session.canUndoClearTask)
        await r.finish()
    }

    @Test func undoIsDroppedWhenARollbackRemovesTheClear() async throws {
        let r = try await rig(replies: [["one"], ["two"]])
        await r.f.send("first")
        r.session.updateCard { $0.goal = CardLine(text: "Keep", by: .user) }
        r.session.clearTask()
        #expect(r.session.canUndoClearTask)
        r.session.rerunLast()
        #expect(!r.session.canUndoClearTask)
        _ = await waitUntil { !r.session.isGenerating }
        r.session.undoClearTask()
        #expect(r.session.cardState.current.isEmpty)
        await r.finish()
    }

    @Test func pinnedSummaryIsStableAcrossANewGoal() async throws {
        let r = try await rig(replies: [["fine"]])
        let read = ToolBlockRecord(call: ToolCall(id: "c1", name: "read_file", arguments: ["path": .string("/a/old.swift")]),
                                   status: .done, result: "body")
        r.session.log = ChatLog(blocks: [.user(id: "u1", text: "start"), .tool(id: "k2", record: read),
                                         .user(id: "u3", text: "next")])
        r.session.cardState.record(TaskCard(goal: CardLine(text: "Old job", by: .model),
                                            earlier: [EarlierGoal(text: "first job", done: true)]), after: "k2")
        let cid = r.session.log.appendCompaction(compaction(covered: [BlockRange(first: "u1", last: "k2")]))
        func summary() async -> String? {
            await r.session.generateParams(requestID: "r").messages.first { $0.content.hasPrefix("[Summary of earlier work") }?.content
        }
        let first = try #require(await summary())
        #expect(first.contains("first job") && first.contains("read_file /a/old.swift"))
        // A new-goal task_update after the compaction moves "Old job" to the earlier goals.
        var card = r.session.cardState.current
        _ = TaskUpdate.apply(["goal": .string("New job"), "plan": .array([.object(["text": .string("x"), "status": .string("todo")])])],
                             to: &card, at: Date())
        #expect(card.earlier.first?.text == "Old job")
        r.session.cardState.record(card, after: cid)
        #expect(await summary() == first)
        await r.finish()
    }

    @Test func toolBlocksGetFinishedAt() async throws {
        let r = try await rig(replies: [[callText("read_file"), taskUpdate("g")], ["done"]])
        r.f.app.current?.send("go")
        #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
        #expect(r.records.allSatisfy { $0.finishedAt == nil || $0.status != .awaitingApproval })
        let start = Date()
        r.session.deny(r.toolIDs[0])
        #expect(await waitUntil { !r.session.isGenerating })
        #expect(r.records.map(\.status) == [.denied, .done])
        for record in r.records {
            let at = try #require(record.finishedAt)
            #expect(at >= start.addingTimeInterval(-1) && at <= Date())
        }
        await r.finish()
    }

    @Test func recallRunsWithoutAskingAndFindsOldText() async throws {
        let r = try await rig(replies: [[callText("recall", ["query": "needle42"])], ["found it"]])
        r.session.log = ChatLog(blocks: [.user(id: "u1", text: "remember the needle42 code"),
                                         .assistantText(id: "a2", text: "ok", modelName: "m")])
        r.session.log.appendCompaction(compaction(covered: [BlockRange(first: "u1", last: "a2")]))
        await r.f.send("what was the code")
        #expect(r.records.map(\.status) == [.done])
        #expect(r.records.first?.result?.contains("needle42") == true)
        #expect(r.records.first?.askReason == nil)
        await r.finish()
    }

    @Test func pinnedFactsRideInTheSummaryNotTheLiveCard() async throws {
        let r = try await rig(replies: [["fine"]])
        let read = ToolBlockRecord(call: ToolCall(id: "c1", name: "read_file", arguments: ["path": .string("/a/old.swift")]),
                                   status: .done, result: "body")
        r.session.log = ChatLog(blocks: [.user(id: "u1", text: "start"), .tool(id: "k2", record: read)])
        r.session.log.appendCompaction(compaction(covered: [BlockRange(first: "u1", last: "k2")]))
        r.session.updateCard { $0.goal = CardLine(text: "Do it", by: .model) }
        await r.f.send("go on")
        let sent = try #require(r.params.first)
        let summary = try #require(sent.messages.first { $0.content.hasPrefix("[Summary of earlier work") })
        #expect(summary.content.contains("read_file /a/old.swift — ok, 4 chars"))
        let live = try #require(sent.taskCard)
        #expect(live.contains("Goal: Do it"))
        // The full record line rides in the summary; the live card has only the short recorded line (P14 F).
        #expect(!live.contains("read_file /a/old.swift"))
        #expect(live.contains("Done so far (recorded by Bismuth): read old.swift (ok)"))
        await r.finish()
    }

    // MARK: - App-set goal and the plan nudge

    private let readCall = callText("read_file", ["path": "notes.txt"])
    private let nudge = "Plan: none yet — call task_update with your plan."

    @Test func appSeedsGoalOnFirstToolCall() async throws {
        let r = try await rig(replies: [[readCall], ["done"]], level: .trusted)
        await r.f.send("Read the notes. Then say what is in them.")
        let goal = try #require(r.session.cardState.current.goal)
        #expect(goal == CardLine(text: "Read the notes. Then say what is in them.", by: .app))
        #expect(r.session.cardState.history.map(\.afterBlockID) == [try #require(r.toolIDs.first)])
        let sent = r.params
        #expect(sent[0].taskCard == nil)
        #expect(try #require(sent[1].taskCard).contains("Goal (from your request): Read the notes. Then say what is in them."))
        await r.finish()
    }

    @Test func modelGoalReplacesAppGoal() async throws {
        let r = try await rig(replies: [[readCall], [taskUpdate("Model goal")], ["done"]], level: .trusted)
        await r.f.send("do the thing")
        #expect(r.session.cardState.current.goal == CardLine(text: "Model goal", by: .model))
        #expect(r.session.cardState.current.earlier.isEmpty)
        await r.finish()
    }

    @Test func newRequestReplacesAppGoal() async throws {
        let r = try await rig(replies: [[readCall], ["d1"], [readCall], ["d2"]], level: .trusted)
        await r.f.send("first request")
        #expect(r.session.cardState.current.goal?.text == "first request")
        await r.f.send("second request")
        let card = r.session.cardState.current
        #expect(card.goal == CardLine(text: "second request", by: .app))
        #expect(card.earlier == [EarlierGoal(text: "first request", done: false)])
        await r.finish()
    }

    @Test func stoppedRunKeepsGoalAndPlanOnCarryOn() async throws {
        let plan = callText("task_update", ["plan": [["text": "read", "status": "doing"]], "decision": "use notes"])
        let r = try await rig(replies: [[readCall], [plan], ["d1"], [readCall], ["d2"]], level: .trusted)
        await r.f.send("first request")
        // Make the run read as if the user stopped it: a notice, not an answer, ends it.
        r.session.log = ChatLog(blocks: Array(r.session.log.blocks.dropLast()))
        r.session.log.appendNotice(.info, "Stopped.")
        await r.f.send("Carry on.")
        let card = r.session.cardState.current
        #expect(card.goal == CardLine(text: "first request", by: .app))
        #expect(card.earlier.isEmpty)
        #expect(card.plan.map(\.text) == ["read"])
        #expect(card.decisions.map(\.text) == ["use notes"])
        await r.finish()
    }

    @Test func stepLimitRunKeepsGoalAndPlanOnContinue() async throws {
        let plan = callText("task_update", ["plan": [["text": "read", "status": "doing"]], "decision": "use notes"])
        let r = try await rig(replies: [[readCall], [plan], [readCall], ["d2"]], level: .trusted)
        r.f.app.updatePermissions { $0.maxToolSteps = 2 }
        await r.f.send("first request")
        #expect(r.session.log.blocks.contains {
            if case .notice(_, _, let text) = $0 { text == ToolTurn.stepCapNotice(2) } else { false }
        })
        r.f.app.updatePermissions { $0.maxToolSteps = 0 }
        await r.f.send("continue")
        let card = r.session.cardState.current
        #expect(card.goal == CardLine(text: "first request", by: .app))
        #expect(card.earlier.isEmpty)
        #expect(card.plan.map(\.text) == ["read"])
        #expect(card.decisions.map(\.text) == ["use notes"])
        await r.finish()
    }

    @Test func incidentalNoticesAfterAnAnswerStillLetANewRequestReplaceTheGoal() async throws {
        let r = try await rig(replies: [[readCall], ["d1"], [readCall], ["d2"]], level: .trusted)
        await r.f.send("first request")
        r.session.log.appendNotice(.info, ChatSession.nothingToCompact)
        r.session.log.appendNotice(.info, "Stopped.")
        r.session.log.appendNotice(.info, "\(ChatSession.contextHintPrefix) X has room for a longer one.")
        r.session.log.appendNotice(.error, "Couldn't save this chat: disk. It's still open.")
        await r.f.send("second request")
        #expect(r.session.cardState.current.goal == CardLine(text: "second request", by: .app))
        #expect(r.session.cardState.current.earlier == [EarlierGoal(text: "first request", done: false)])
        await r.finish()
    }

    @Test func userGoalIsNotReplaced() async throws {
        let r = try await rig(replies: [[readCall], ["d1"], [readCall], ["d2"]], level: .trusted)
        await r.f.send("first request")
        r.session.updateCard { $0.goal = CardLine(text: "My own goal", by: .user) }
        await r.f.send("second request")
        #expect(r.session.cardState.current.goal == CardLine(text: "My own goal", by: .user))
        #expect(r.session.cardState.current.earlier.isEmpty)
        await r.finish()
    }

    @Test func seededGoalRollsBackOnEdit() async throws {
        let r = try await rig(replies: [[readCall], ["d1"], [readCall], ["d2"], ["d3"]], level: .trusted)
        await r.f.send("first request")
        let afterFirst = r.session.cardState.current
        await r.f.send("second request")
        #expect(r.session.cardState.current.goal?.text == "second request")
        let secondUser = try #require(r.session.log.blocks.compactMap { block -> String? in
            if case .user(let id, let text, _) = block, text == "second request" { id } else { nil }
        }.first)
        r.session.edit(secondUser, newText: "second, reworded")
        #expect(r.session.cardState.current == afterFirst)
        _ = await waitUntil { !r.session.isGenerating }
        await r.finish()
    }

    @Test func planNudgeAfterTwoCallsWithoutPlan() async throws {
        let r = try await rig(replies: [[readCall], [readCall], ["done"]], level: .trusted)
        await r.f.send("go on")
        let sent = r.params
        #expect(sent.count == 3)
        #expect(try #require(sent[1].taskCard).contains("Goal (from your request): go on"))
        #expect(!(try #require(sent[1].taskCard).contains(nudge)))
        #expect(try #require(sent[2].taskCard).contains(nudge))
        await r.finish()
    }

    @Test func noNudgeOnceAPlanExists() async throws {
        let plan = callText("task_update", ["goal": "Read", "plan": [["text": "read", "status": "doing"]]])
        let r = try await rig(replies: [[plan], [readCall], [readCall], ["done"]], level: .trusted)
        await r.f.send("go on")
        let sent = r.params
        #expect(sent.count == 4)
        #expect(sent.compactMap(\.taskCard).allSatisfy { !$0.contains(nudge) })
        await r.finish()
    }
}
