import BismuthCore
import Foundation

/// The tools that belong to the chat itself, not to the tool registry: `task_update` keeps the task card current,
/// `recall` looks up the full transcript and `find_tools` searches the MCP tools. They need no permission, never taint a turn, and are never task-card facts.
enum ChatTools {
    static func isChatTool(_ name: String) -> Bool {
        name == TaskUpdate.spec.name || name == Recall.spec.name || name == FindTools.spec.name
    }

    /// `offered` plus the chat tools: `task_update` whenever any tool is offered, and `recall` too once the chat has a
    /// compaction (before one there is nothing to look up that is not already shown).
    /// `findTools` adds `find_tools` (lookup mode), which counts as offering a tool.
    static func specs(offered: [ToolSpec], hasCompaction: Bool, findTools: Bool = false) -> [ToolSpec] {
        let offered = findTools ? offered + [FindTools.spec] : offered
        guard !offered.isEmpty else { return offered }
        return offered + [TaskUpdate.spec] + (hasCompaction ? [Recall.spec] : [])
    }
}

extension ChatSession {
    /// Runs a chat tool call in place: no decision, no prompt, no registry lookup. Returns false when Stop ended the turn.
    func runChatTool(_ blockID: String, _ call: ToolCall, app: AppModel) async -> Bool {
        if call.name == TaskUpdate.spec.name {
            log.updateTool(blockID) { $0.status = .running }
            var card = cardState.current
            switch TaskUpdate.apply(call.arguments, to: &card, at: Date()) {
            case .success(let text):
                cardState.record(card, after: blockID)
                finishChatTool(blockID, .done, text)
            case .failure(let error):
                finishChatTool(blockID, .failed, error.message)
            }
            return !stopRequested
        }
        if call.name == FindTools.spec.name {
            log.updateTool(blockID) { $0.status = .running }
            let server: String? = if case .string(let name)? = call.arguments["server"], !name.isEmpty { name } else { nil }
            startListings(matching: server, app: app)
            let out = FindTools.run(call.arguments, offer: currentOffer)
            finishChatTool(blockID, out.isError ? .failed : .done, out.text)
            return !stopRequested
        }
        log.updateTool(blockID) { $0.status = .running }
        let blocks = log.blocks
        let length = app.loadedContextLength
        let arguments = call.arguments
        let task = Task.detached { () async throws -> ToolOutput in
            let found = Recall.run(arguments, blocks: blocks, contextLength: length)
            return ToolOutput(text: found.text, isError: found.isError)
        }
        toolTask = task
        runningToolBlockID = blockID
        defer { toolTask = nil; runningToolBlockID = nil }
        let out = await withTaskCancellationHandler { (try? await task.value) ?? ToolOutput(text: "Error: recall failed.", isError: true) }
            onCancel: { task.cancel() }
        if stopRequested {
            log.updateTool(blockID) { $0.status = .stopped; $0.result = nil }
            return false
        }
        finishChatTool(blockID, out.isError ? .failed : .done, out.text)
        return true
    }

    /// At a run's first tool call: with no goal on the card, the goal becomes the latest request; an app-set goal from an
    /// earlier request is replaced by the new one and moves to the earlier goals, but only when the run before it ended
    /// with an answer. After Stop, the step limit, the loop guard or an error the new message continues the same task, so
    /// the goal, plan and decisions stay. Model- and user-set goals stay.
    func seedGoalFromRequest(after blockID: String) {
        guard let request = log.blocks.reversed().lazy.compactMap({ block -> String? in
            if case .user(let id, let text, _) = block, !self.log.steeredUserIDs.contains(id) { text } else { nil }
        }).first, let text = TaskCard.goalText(fromRequest: request) else { return }
        var card = cardState.current
        if let old = card.goal {
            guard old.by == .app, old.text != text, previousRunEndedWithAnswer() else { return }
            let done = !card.plan.isEmpty && card.plan.allSatisfy { $0.status == .done }
            card.earlier.insert(EarlierGoal(text: old.text, done: done), at: 0)
            card.earlier = Array(card.earlier.prefix(TaskUpdate.earlierLimit))
            card.now = nil
            card.next = nil
            card.decisions = []
            if card.planBy != .user { card.plan = []; card.planBy = nil }
        }
        card.goal = CardLine(text: text, by: .app)
        card.updatedAt = Date()
        card.updatedBy = .app
        cardState.record(card, after: blockID)
    }

    /// True when the newest block before the latest request is the model's answer (compaction dividers do not count).
    /// A notice, a tool block or a request there means the earlier run was cut short.
    private func previousRunEndedWithAnswer() -> Bool {
        guard let requestIndex = log.blocks.lastIndex(where: {
            if case .user(let id, _, _) = $0 { !self.log.steeredUserIDs.contains(id) } else { false }
        }) else { return false }
        for block in log.blocks[..<requestIndex].reversed() {
            switch block {
            case .compaction: continue
            case .assistantText: return true
            case .notice(_, _, let text) where ChatSession.isIncidental(notice: text): continue
            default: return false
            }
        }
        return false
    }

    /// Notices that can follow a finished answer without cutting a run short: a `/compact` with nothing to do, a `/compact`
    /// stopped before it started (a Stop that cut a run has a tool or request before it, so it still reads as cut short), the
    /// context hint and a failed save.
    static func isIncidental(notice text: String) -> Bool {
        text == nothingToCompact || text == "Stopped." || text.hasPrefix(contextHintPrefix) || text.hasPrefix("Couldn't save this chat")
    }

    private func finishChatTool(_ blockID: String, _ status: ToolStatus, _ result: String) {
        log.updateTool(blockID) { $0.status = status; $0.result = result }
        app?.persist(self)
    }
}
