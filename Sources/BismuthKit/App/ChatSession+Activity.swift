import BismuthCore
import Foundation

/// The chat's title and what it is at, kept as values so the title bar and the list's row never read the streaming log.
extension ChatSession {
    func refreshTitle() {
        let first = log.blocks.first { if case .user = $0 { true } else { false } }
        guard first != titleSource else { return }
        titleSource = first
        titleComputations += 1
        let next = ChatRecord.title(from: first.map { [StoredBlock($0)] } ?? [])
        if next != title { title = next }
    }

    /// Who can answer now; nil while the model or agent can't, or a message would have to wait.
    public var readyName: String? {
        guard let app else { return nil }
        if let agent {
            // Read so that a limit that starts again is asked about again.
            _ = app.listDay
            let atLimit = app.limits(of: agent.kind, now: app.limitClock()).contains { ($0.percent ?? 0) >= 100 }
            return app.agentsOn && app.agentStatus[agent.kind] == .ready && !atLimit ? agent.shownTitle : nil
        }
        // A read-ahead gives way at once.
        let line = app.turnLine
        let held = line.current.map { $0.id != turnID && !line.backgroundHeld } ?? false
        guard !held, let model = app.currentModel, app.loadedModelID == model.id, app.loadState == .idle,
              app.unavailableReason(model) == nil else { return nil }
        return model.shownName
    }

    /// Runs on every change of the log while a reply runs, so it looks only at the end of it.
    func refreshActivity() {
        var next = ChatActivity()
        if isGenerating || !approvals.isEmpty {
            if !approvals.isEmpty, let record = awaitingRecord {
                next.asks = Self.asks(record)
            } else if pausedNoticeID != nil {
                next.asks = pausedSamePage ? "Keeps opening one page. Go on?" : "Keeps repeating itself. Go on?"
            }
            if agent == nil, !cardState.current.plan.isEmpty {
                let plan = cardState.current.plan
                next.step = (plan.first { $0.status == .doing } ?? plan.first { $0.status == .todo })?.text
                next.progress = "\(plan.filter { $0.status == .done }.count) of \(plan.count)"
            }
            next.doing = Self.doing(log.blocks)
            // The box says these two, so the row does, over any step of the plan.
            if isStopping || isCompacting {
                next.doing = isStopping ? "Stopping\u{2026}" : "Compacting"
                next.step = nil
                next.progress = nil
            }
        }
        if next != activity { activity = next }
    }

    private var awaitingRecord: ToolBlockRecord? {
        for block in log.blocks.reversed() {
            if case .tool(let id, let record) = block, approvals[id] != nil { return record }
        }
        return nil
    }

    static func asks(_ record: ToolBlockRecord) -> String {
        let call = record.call
        func string(_ key: String) -> String {
            if case .string(let value)? = call.arguments[key] { return value }
            return ""
        }
        func spelled(_ text: some StringProtocol) -> String { VisibleText.marked(String(text), oneLine: true) }
        let file = StepChip.fileName(call).map(spelled)
        let what = switch call.name {
        case "read_file", "Read": "read \(file ?? "a file")"
        case "list_directory", "LS": "list \(file ?? "a folder")"
        case "Write": "write \(file ?? "a file")"
        case "Edit", "MultiEdit", "NotebookEdit": "change \(file ?? "a file")"
        case "run_shell", "Bash": "run \(StepChip.head(spelled(string("command").prefix { $0 != "\n" }), 60))"
        case "web_search", "WebSearch": "search the web"
        case "web_open", "web_follow", "web_read", "WebFetch": "open \(spelled(URL(string: string("url"))?.host ?? "a page"))"
        case "watch_video": "watch \(file ?? "a video")"
        default: "use \(record.mcpStepTitle.map { StepChip.cut(spelled($0)) } ?? StepChip.name(record))"
        }
        return "Needs your OK to \(what)"
    }

    static func doing(_ blocks: [ChatBlock]) -> String {
        switch blocks.last {
        case .thinking?: return "Thinking\u{2026}"
        case .assistantText?: return "Writing\u{2026}"
        case .tool?:
            // The calls of one reply run in order: the first that is not through yet is the one at work.
            var current: ToolBlockRecord?
            for block in blocks.reversed() {
                guard case .tool(_, let record) = block,
                      record.status == .running || record.status == .waitingForBrowser else { break }
                current = record
            }
            guard let current else { return "Working\u{2026}" }
            return current.status == .waitingForBrowser ? "Waiting for the browser" : StepChip.doing(current)
        default: return "Working\u{2026}"
        }
    }
}
