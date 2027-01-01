import BismuthCore
import Foundation

/// What the permission check needs from the chat's log. Read from the stored blocks at decision time, so a restart of
/// the app changes nothing.
struct ApprovalFacts {
    var quotedCall = false
    var composedAddress = false
    var allowedSite = false
    var shellAllowedOnce = false
}

extension ChatSession {
    private static let addressSources: Set<String> = ["web_search", "web_read", "read_file", "list_directory"]

    func approvalFacts(for call: ToolCall, tool: any BismuthTool, blockID: String, level: PermissionLevel,
                       readLocalData: Bool) async -> ApprovalFacts {
        var facts = ApprovalFacts()
        guard level != .fullAccess, level != .chatOnly else { return facts }
        let spec = tool.spec
        let opens = spec.name == "web_open" && spec.group == .web
        // Quoted reads don't ask.
        if !spec.isReadOnly || spec.group == .mcp || opens {
            var results: [(blockID: String, text: String)] = []
            for case .tool(let id, let record) in log.blocks where id != blockID {
                if let text = record.result, [.done, .failed, .blocked].contains(record.status) { results.append((id, text)) }
            }
            facts.quotedCall = await QuotedCallCache.shared.matches(call, chatID: id, results: results, spec: spec)
        }
        if spec.group == .shell {
            // A yes to the shell question itself, or "Always allow" at any shell question after a local read.
            facts.shellAllowedOnce = log.blocks.contains { block in
                guard case .tool(_, let record) = block, record.call.name == spec.name, record.origin == nil else { return false }
                return record.userAllowedAlways == true
                    || record.userAllowed == true && record.askReason == PermissionPolicy.shellReason
            }
        }
        guard opens, readLocalData, let url = await tool.targetURL(for: call),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() else { return facts }
        facts.allowedSite = allowed(for: PermissionPolicy.composedReason).contains { record in
            guard record.call.name == spec.name, let earlier = record.call.arguments["url"]?.stringValue else { return false }
            return URL(string: earlier.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() == host
        }
        if facts.allowedSite { return facts }
        var userTexts: [String] = []
        var sources: [OutsideAddress.Source] = []
        for block in log.blocks {
            switch block {
            case .user(_, let text, _):
                userTexts.append(text)
            case .tool(let id, let record):
                if id != blockID, record.origin == nil, record.status == .done, let result = record.result,
                   Self.addressSources.contains(record.call.name) {
                    sources.append(OutsideAddress.Source(result: result, arguments: record.call.arguments))
                }
            default:
                break
            }
        }
        facts.composedAddress = await Task.detached { [userTexts, sources] in
            !OutsideAddress.isKnown(url, userTexts: userTexts, results: sources)
        }.value
        return facts
    }

    /// The calls the user allowed after the question with this reason. A "no" or a Stop at the question leaves none.
    private func allowed(for reason: String) -> [ToolBlockRecord] {
        log.blocks.compactMap { block in
            guard case .tool(_, let record) = block, record.userAllowed == true, record.askReason == reason,
                  record.origin == nil else { return nil }
            return record
        }
    }
}
