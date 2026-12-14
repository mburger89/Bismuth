import Foundation

/// Keeps `permissions.json`. A missing file gives the defaults; an unreadable one is set aside and replaced by them.
public actor PermissionsStore {
    private let file: URL
    private var current: PermissionSettings
    /// Set when the existing file could not be read or set aside: writing would destroy it.
    private var writeBlocked = false
    /// The first-launch write queued by `init`, kept so callers (tests) can wait for it.
    nonisolated(unsafe) private var initialWrite: Task<Void, Never>?

    public enum StoreError: Error, LocalizedError {
        case unsafeToWrite

        public var errorDescription: String? {
            "The permissions file could not be read or set aside, so changes are not saved to protect it."
        }
    }

    public init(file: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.file = file
        current = .defaults(home: home)
        guard FileManager.default.fileExists(atPath: file.path) else {
            initialWrite = Task { await self.persistInitial() }
            return
        }
        guard let data = try? Data(contentsOf: file) else {
            BismuthLog.logger(.storage).error("permissions file exists but could not be read; writes disabled")
            writeBlocked = true
            return
        }
        if let decoded = try? JSONDecoder().decode(PermissionSettings.self, from: data) {
            current = decoded
            // A file without the key got a fresh ID from decoding; keep it so cookies survive relaunches.
            struct Probe: Decodable { let browserDataStoreID: UUID? }
            if (try? JSONDecoder().decode(Probe.self, from: data))?.browserDataStoreID == nil { initialWrite = Task { await self.persistInitial() } }
        } else if !Self.setAside(file) {
            writeBlocked = true
        } else {
            initialWrite = Task { await self.persistInitial() }
        }
    }

    /// Completes once the write queued by `init` (if any) has finished.
    func waitForInitialWrite() async {
        await initialWrite?.value
    }

    private func persistInitial() {
        try? write(current)
    }

    /// Renames an unparseable file so a fresh start never overwrites it.
    private static func setAside(_ file: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).bad-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            BismuthLog.logger(.storage).warning("permissions file was unreadable and has been set aside")
            return true
        } catch {
            BismuthLog.logger(.storage).error("permissions file was unreadable and could not be set aside; writes disabled")
            return false
        }
    }

    public var settings: PermissionSettings { current }

    public func update(_ settings: PermissionSettings) throws {
        try write(settings)
        current = settings
    }

    /// Remembers "always allow" for one tool.
    public func addAlwaysRule(for name: String) throws {
        var next = current
        next.rules[name] = .always
        try write(next)
        current = next
    }

    private func write(_ value: PermissionSettings) throws {
        if writeBlocked { throw StoreError.unsafeToWrite }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}
