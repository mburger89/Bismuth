import BismuthCore
import Foundation

/// How the switched-on MCP tools reach the model for one reply run: chosen once when the run starts and held, with the
/// exact specs known then.
struct ToolOffer {
    var mode: MCPOfferMode
    /// Every switched-on MCP tool the user's permissions allow, as of the run's start. The parser and the grammar know all
    /// of them in every mode; the engine is offered them only in `.direct`.
    var mcpSpecs: [ToolSpec]
    /// The names of `mcpSpecs`.
    var mcpNames: Set<String>
    /// Built once for the run, in `.lookup` only.
    var index: MCPToolIndex?
    /// The catalogue that joins the system prompt, in `.lookup` only.
    var catalogue: String?
    /// The enabled servers, for the no-match message.
    var serverNames: [String]

    static let none = ToolOffer(mode: .none, mcpSpecs: [], mcpNames: [], index: nil, catalogue: nil, serverNames: [])

    /// Drops the held specs whose tools are no longer in the registry (switched off mid-run). The mode and the catalogue
    /// stay as they were; the `find_tools` index is rebuilt only when something went.
    mutating func keepOnly(_ live: Set<String>) {
        guard !mcpNames.isSubset(of: live) else { return }
        mcpSpecs.removeAll { !live.contains($0.name) }
        mcpNames.formIntersection(live)
        if index != nil { index = MCPToolIndex(mcpSpecs) }
    }
}

/// The `find_tools` chat tool: a search of the MCP tools the model was not shown.
enum FindTools {
    static let spec = ToolSpec(
        name: MCPToolsInUse.findTools,
        description: "Search the tools of the MCP servers listed in the system prompt. Returns up to 5 tools with their "
            + "parameters; call them by name afterwards.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object(["type": .string("string"), "description": .string("What you want to do, in a few words")]),
                "server": .object(["type": .string("string"), "description": .string("Only search this server")]),
            ]),
            "required": .array([.string("query")]),
        ]),
        isReadOnly: true, group: .chat)

    /// The result of one call: up to five tools with their parameters, or the no-match line.
    static func run(_ arguments: [String: JSONValue], offer: ToolOffer?) -> ToolOutput {
        guard let offer, let index = offer.index else {
            return ToolOutput(text: "Error: no MCP servers are listed in this chat.", isError: true)
        }
        guard case .string(let query)? = arguments["query"],
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolOutput(text: "Error: find_tools needs a query.", isError: true)
        }
        var server: String?
        if case .string(let name)? = arguments["server"], !name.isEmpty { server = name }
        let found = index.search(query, server: server, limit: 5)
        guard !found.isEmpty else { return ToolOutput(text: noMatch(query, servers: offer.serverNames)) }
        return ToolOutput(text: MCPToolIndex.render(found))
    }

    static func noMatch(_ query: String, servers: [String]) -> String {
        "No tools matched \"\(query)\". Servers: \(servers.joined(separator: ", "))."
    }

    /// `<noSuchToolPrefix><name>. Closest matches: a, b, c.` when something is close, else the plain line.
    static func unknownName(_ name: String, offer: ToolOffer?) -> String {
        let plain = ChatLog.noSuchToolPrefix + name
        guard offer?.mode == .lookup, let index = offer?.index else { return plain }
        let close = index.search(name, limit: 3).map(\.name)
        return close.isEmpty ? plain : plain + ". Closest matches: " + close.joined(separator: ", ") + "."
    }
}

extension ChatSession {
    /// Chooses how this run's MCP tools reach the model. Called once, when the run's first step has its model loaded.
    func makeOffer(app: AppModel, settings: PermissionSettings, level: PermissionLevel) -> ToolOffer {
        let all = app.tools.specs.filter { $0.group == .mcp }
        let specs = PermissionPolicy.offeredTools(all, settings: settings, level: level, canSeeImages: app.loadedCanSeeImages)
        let mode = MCPOfferMode.choose(mcpSpecs: specs, toolsTokens: app.mcpToolsTokens(specs), contextLength: app.imageContextLength,
                                       alwaysLookUp: app.mcp.currentSettings.alwaysLookUp)
        let names = Set(specs.map(\.name))
        guard mode == .lookup else {
            return ToolOffer(mode: mode, mcpSpecs: specs, mcpNames: names, index: nil, catalogue: nil, serverNames: [])
        }
        // Counts come from the specs the run can reach (permissions applied); a server never listed has no count.
        var counts: [String: Int] = [:]
        for spec in specs { counts[spec.origin?.server ?? "", default: 0] += 1 }
        let listings = app.mcp.listings().filter { !$0.listed || counts[$0.name, default: 0] > 0 }
        let entries: [(server: String, line: String, toolCount: Int?)] = listings.map {
            (server: $0.name, line: MCPCatalogue.line(name: $0.name, note: $0.note, instructions: $0.instructions),
             toolCount: $0.listed ? counts[$0.name, default: 0] : nil)
        }
        return ToolOffer(mode: .lookup, mcpSpecs: specs, mcpNames: names, index: MCPToolIndex(specs),
                         catalogue: MCPCatalogue.render(entries), serverNames: listings.map(\.name))
    }

    /// Starts the listing of servers whose tools were never listed, in the background: the call searches the cache now.
    func startListings(matching server: String?, app: AppModel) {
        for listing in app.mcp.listings() where !listing.listed && !findRefreshing.contains(listing.id)
            && (server == nil || server == listing.name) {
            findRefreshing.insert(listing.id)
            let id = listing.id
            Task { [weak self, mcp = app.mcp] in
                await mcp.refresh(id)
                self?.findRefreshing.remove(id)
            }
        }
    }

    /// The system prompt a request carries: the user's, then the catalogue in lookup mode.
    func effectiveSystemPrompt(_ base: String) -> String {
        guard let catalogue = currentOffer?.catalogue else { return base }
        return base.isEmpty ? catalogue : base + "\n\n" + catalogue
    }

    /// The UTF-8 offset where the catalogue begins in `prompt`, from ``effectiveSystemPrompt(_:)``; nil without one. Its
    /// lines come from the servers, so the engine reads it as plain text. It stays last in the prompt.
    func catalogueStart(in prompt: String) -> Int? {
        currentOffer?.catalogue.map { prompt.utf8.count - $0.utf8.count }
    }
}
