import BismuthBrowse
import BismuthCore
import Foundation

/// The tools the app can offer a model, looked up by name.
public struct ToolRegistry: Sendable {
    private let byName: [String: any BismuthTool]
    /// The specs in registration order.
    public let specs: [ToolSpec]

    private init(byName: [String: any BismuthTool], specs: [ToolSpec]) {
        self.byName = byName
        self.specs = specs
    }

    /// This registry with `more` after its tools; a name already taken keeps its first tool.
    func adding(_ more: [any BismuthTool]) -> ToolRegistry {
        var named = byName
        var specs = self.specs
        for tool in more {
            let spec = tool.spec
            guard named[spec.name] == nil else { continue }
            named[spec.name] = tool
            specs.append(spec)
        }
        return ToolRegistry(byName: named, specs: specs)
    }

    public init(tools: [any BismuthTool]) {
        var named: [String: any BismuthTool] = [:]
        var specs: [ToolSpec] = []
        for tool in tools {
            let spec = tool.spec
            guard named[spec.name] == nil else { continue }
            named[spec.name] = tool
            specs.append(spec)
        }
        byName = named
        self.specs = specs
    }

    public func tool(named name: String) -> (any BismuthTool)? { byName[name] }

    /// The file tools and the shell tool.
    public static var standard: ToolRegistry {
        ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), WatchVideoTool(), ShellTool()])
    }

    /// The file tools, the shell tool and the five web tools. The web tools share `session`, which makes no browser until
    /// one of them runs, so building this registry costs nothing. `engine` is read on each search.
    @MainActor
    public static func standard(browse session: BrowseSession, engine: @escaping @Sendable () -> SearchEngine,
                                snapshots: SnapshotStore? = nil) -> ToolRegistry {
        ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool(), WatchVideoTool(), ShellTool()]
            + BrowseTools.all(session: session, engine: engine, snapshots: snapshots))
    }
}
