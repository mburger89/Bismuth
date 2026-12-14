import Foundation

/// Keeps `mcp.json`. A missing file gives the defaults and is written only on the first save; an unreadable one is set
/// aside, and the defaults stand in until then. A server entry this version can't read is kept (`MCPSettings.unreadable`).
/// The file holds only `{"secret": "<account>"}` references, never secret text.
public actor MCPStore {
    private let file: URL
    private var current = MCPSettings()
    /// Set when the existing file could not be read or set aside: writing would destroy it.
    private var writeBlocked = false

    public enum StoreError: Error, LocalizedError {
        case unsafeToWrite

        public var errorDescription: String? {
            "The MCP settings file could not be read or set aside, so changes are not saved to protect it."
        }
    }

    public init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else {
            BismuthLog.logger(.storage).error("mcp file exists but could not be read; writes disabled")
            writeBlocked = true
            return
        }
        if let decoded = try? JSONDecoder().decode(MCPSettings.self, from: data) {
            current = decoded
            if !decoded.unreadable.isEmpty {
                BismuthLog.logger(.storage).warning("mcp file has server entries this version can't read; they are kept")
            }
        } else if !Self.setAside(file) {
            writeBlocked = true
        }
    }

    private static func setAside(_ file: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).bad-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            BismuthLog.logger(.storage).warning("mcp file was unreadable and has been set aside")
            return true
        } catch {
            BismuthLog.logger(.storage).error("mcp file was unreadable and could not be set aside; writes disabled")
            return false
        }
    }

    public func load() -> MCPSettings { current }

    public func save(_ settings: MCPSettings) throws {
        try write(settings)
        current = settings
    }

    private func write(_ value: MCPSettings) throws {
        if writeBlocked { throw StoreError.unsafeToWrite }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}
