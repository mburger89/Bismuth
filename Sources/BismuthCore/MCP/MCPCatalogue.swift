import Foundation

/// How the switched-on MCP tools reach the model.
public enum MCPOfferMode: Sendable, Equatable {
    /// No MCP tools are switched on.
    case none
    /// The tools go straight into the tools block (the shortcut).
    case direct
    /// The system prompt lists the servers and `find_tools` looks tools up.
    case lookup

    /// Chosen once when a reply starts. Direct when the user didn't ask to always look up and the tools' tokens are at
    /// most 15% of the context. `toolsTokens`, when given, is what `PromptEstimate.toolsTokens(specs:)` gives for
    /// `mcpSpecs` (the app counts it from sizes measured once per registry, rather than encoding every spec again).
    public static func choose(mcpSpecs: [ToolSpec], toolsTokens: Int? = nil, contextLength: Int, alwaysLookUp: Bool) -> MCPOfferMode {
        guard !mcpSpecs.isEmpty else { return .none }
        if alwaysLookUp { return .lookup }
        return (toolsTokens ?? PromptEstimate.toolsTokens(specs: mcpSpecs)) <= contextLength * 15 / 100 ? .direct : .lookup
    }
}

/// The part of the system prompt that lists the MCP servers in lookup mode.
public enum MCPCatalogue {
    public static let header = "Tools from these MCP servers are not listed here. Call find_tools with what you need to get "
        + "their names and parameters, then call them."
    static let lineLimit = 160

    /// The header, then `- <server>: <line> (<n> tools)` per server, each cut to 160 characters. A nil count (a server never
    /// listed) leaves the count out.
    public static func render(_ entries: [(server: String, line: String, toolCount: Int?)]) -> String {
        var lines = [header]
        for entry in entries {
            let tail = entry.toolCount.map { " (\($0) tools)" } ?? ""
            let head = "- \(entry.server): "
            let room = max(0, lineLimit - head.count - tail.count)
            lines.append(head + MCPToolIndex.cut(MCPToolIndex.collapse(entry.line), to: room) + tail)
        }
        return lines.joined(separator: "\n")
    }

    /// The server's own words for itself: the user's note, else the first sentence of the server's instructions, else its name.
    public static func line(name: String, note: String?, instructions: String?) -> String {
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { return note }
        if let text = instructions.map(MCPToolIndex.collapse), !text.isEmpty {
            var end = text.endIndex
            if let stop = text.range(of: ". ")?.lowerBound { end = stop }
            var sentence = String(text[..<end])
            if sentence.hasSuffix(".") { sentence.removeLast() }
            if !sentence.isEmpty { return sentence + "." }
        }
        return name
    }
}

/// The tools the model has used or looked up, for the task card, so they survive a long chat.
extension MCPToolsInUse {
    public static let limit = 10

    /// Exposed names from MCP-origin tool calls and from `find_tools` results (the first token of each tool block), the
    /// newest 10, oldest first.
    public static func names(_ blocks: [ChatBlock]) -> [String] {
        names(in: blocks[...], include: { _ in true })
    }

    /// The same for the blocks inside (`inside` true) or outside `ranges`.
    public static func names(_ blocks: [ChatBlock], ranges: [BlockRange], inside: Bool) -> [String] {
        let covered = CompactionPlanner.coveredIDs(of: ranges, in: blocks)
        return names(in: blocks[...], include: { covered.contains($0) == inside })
    }

    private static func names(in blocks: ArraySlice<ChatBlock>, include: (String) -> Bool) -> [String] {
        var order: [String] = []
        for block in blocks {
            guard case .tool(let id, let record) = block, include(id), record.status == .done || record.status == .failed else { continue }
            if record.origin != nil {
                order.append(record.call.name)
            } else if record.call.name == findTools, record.status == .done, let stored = record.result,
                      case let result = ContextMarks.withoutNote(stored), !result.hasPrefix("No tools matched") {
                for line in result.split(separator: "\n") where !line.hasPrefix(" ") {
                    if let token = line.split(separator: " ", maxSplits: 1).first { order.append(String(token)) }
                }
            }
        }
        var seen = Set<String>()
        var newestFirst: [String] = []
        for name in order.reversed() where seen.insert(name).inserted {
            newestFirst.append(name)
            if newestFirst.count == limit { break }
        }
        return newestFirst.reversed()
    }
}
