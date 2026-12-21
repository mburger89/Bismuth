import Foundation

/// How a tool call ended, as the task card's facts record it.
public enum FactOutcome: String, Codable, Sendable { case ok, error, denied, stopped }

/// Step numbers: the 1-based ordinal of a block among the chat's tool blocks. Truncation only removes later blocks,
/// so a number never changes once given.
public enum ToolSteps {
    public static func number(of blockID: String, in blocks: [ChatBlock]) -> Int? {
        var step = 0
        for block in blocks {
            guard case .tool = block else { continue }
            step += 1
            if block.id == blockID { return step }
        }
        return nil
    }

    public static func block(step: Int, in blocks: [ChatBlock]) -> (id: String, record: ToolBlockRecord)? {
        guard step >= 1 else { return nil }
        var seen = 0
        for case .tool(let id, let record) in blocks {
            seen += 1
            if seen == step { return (id, record) }
        }
        return nil
    }

    /// The tool blocks that are marked running but have not started: an earlier call of the same reply is still waiting for approval, for
    /// the browser or running, and a reply's calls run one after the other. Worked out for display; no status is stored for it.
    public static func waitingIDs(in blocks: [ChatBlock]) -> Set<String> {
        var out: Set<String> = []
        var busy: Set<Int> = []
        for case .tool(let id, let record) in blocks {
            guard let reply = record.reply else { continue }
            switch record.status {
            case .running:
                if busy.contains(reply) { out.insert(id) } else { busy.insert(reply) }
            case .awaitingApproval, .waitingForBrowser:
                busy.insert(reply)
            default:
                break
            }
        }
        return out
    }

    /// Every tool block's step number in one pass.
    public static func numbers(in blocks: [ChatBlock]) -> [String: Int] {
        var result: [String: Int] = [:]
        for case .tool(let id, _) in blocks { result[id] = result.count + 1 }
        return result
    }

    /// What the call acted on: its path, URL, command or query, the first of those the arguments carry.
    public static func target(of record: ToolBlockRecord) -> String? {
        for key in ["path", "url", "command", "query"] {
            if case .string(let value)? = record.call.arguments[key] { return value }
        }
        return nil
    }

    /// A call that never finished (still waiting, running or not run) counts as stopped.
    public static func outcome(of record: ToolBlockRecord) -> FactOutcome {
        switch record.status {
        case .done: .ok
        case .failed, .blocked: .error
        case .denied: .denied
        case .stopped, .notRun, .awaitingApproval, .waitingForBrowser, .running: .stopped
        }
    }
}
