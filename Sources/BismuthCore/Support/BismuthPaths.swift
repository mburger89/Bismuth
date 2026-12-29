import Foundation

/// Where Bismuth keeps its files. `BISMUTH_DATA_DIR` overrides the base; directories are created on first access.
public enum BismuthPaths {
    /// The base directory URL, computed without touching the file system (the terminal client finds the socket from it).
    public static func baseDirectory(environment: [String: String]) -> URL {
        if let override = environment["BISMUTH_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Bismuth", isDirectory: true)
    }

    public static func dataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        ensureDirectory(baseDirectory(environment: environment))
    }

    public static func chatsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        ensureDirectory(dataDirectory(environment: environment).appendingPathComponent("chats", isDirectory: true))
    }

    public static func settingsFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("settings.json")
    }

    public static func catalogCacheFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("catalog-cache.json")
    }

    public static func permissionsFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("permissions.json")
    }

    /// `model-locations.json`: the places the user added by hand.
    public static func modelLocationsFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("model-locations.json")
    }

    public static func mcpFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("mcp.json")
    }

    public static func serveFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("serve.json")
    }

    /// `MCP`, holding one folder per server; not created here.
    public static func mcpDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("MCP", isDirectory: true)
    }

    /// `Agents`, holding one folder per agent (Claude, Codex); not created here.
    public static func agentsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Agents", isDirectory: true)
    }

    /// `Snapshots/<chatID>`, not created here.
    public static func snapshotsDirectory(chatID: UUID,
                                          environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Snapshots", isDirectory: true)
            .appendingPathComponent(chatID.uuidString, isDirectory: true)
    }

    /// `Work/<chatID>`, not created here.
    public static func workDirectory(chatID: UUID,
                                     environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Work", isDirectory: true)
            .appendingPathComponent(chatID.uuidString, isDirectory: true)
    }

    /// `Attachments/<chatID>`, not created here.
    public static func attachmentsDirectory(chatID: UUID,
                                            environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Attachments", isDirectory: true)
            .appendingPathComponent(chatID.uuidString, isDirectory: true)
    }

    /// `Projectors`, not created here.
    public static func projectorsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Projectors", isDirectory: true)
    }

    /// `Drafters`, not created here.
    public static func draftersDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("Drafters", isDirectory: true)
    }

    /// `SavedChats`, not created here.
    public static func savedChatsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataDirectory(environment: environment).appendingPathComponent("SavedChats", isDirectory: true)
    }

    private static func ensureDirectory(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
