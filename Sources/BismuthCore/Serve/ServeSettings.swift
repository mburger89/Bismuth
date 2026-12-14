import Foundation

/// What the user chose for the local model server. The key is not here: it lives in the Keychain.
public struct ServeSettings: Codable, Equatable, Sendable {
    public static let defaultPort = 11535
    /// The ports the user may pick.
    public static let portRange = 1024...65535

    public var enabled: Bool
    public var port: Int
    public var requireKey: Bool
    /// Wired to the login item by the app; stored here as the user's choice.
    public var openAtLogin: Bool

    public init(enabled: Bool = false, port: Int = ServeSettings.defaultPort, requireKey: Bool = false,
                openAtLogin: Bool = false) {
        self.enabled = enabled
        self.port = port
        self.requireKey = requireKey
        self.openAtLogin = openAtLogin
    }

    private enum CodingKeys: String, CodingKey { case enabled, port, requireKey, openAtLogin }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let stored = try c.decodeIfPresent(Int.self, forKey: .port) ?? Self.defaultPort
        port = Self.portRange.contains(stored) ? stored : Self.defaultPort
        requireKey = try c.decodeIfPresent(Bool.self, forKey: .requireKey) ?? false
        openAtLogin = try c.decodeIfPresent(Bool.self, forKey: .openAtLogin) ?? false
    }
}

/// Keeps `serve.json`. A missing file gives the defaults and is written only on the first save; an unreadable one is set
/// aside, and the defaults stand in until then.
public actor ServeStore {
    private let file: URL
    private var current = ServeSettings()
    /// Set when the existing file could not be read or set aside: writing would destroy it.
    private var writeBlocked = false

    public enum StoreError: Error, LocalizedError {
        case unsafeToWrite

        public var errorDescription: String? {
            "The Serve settings file could not be read or set aside, so changes are not saved to protect it."
        }
    }

    public init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else {
            BismuthLog.logger(.storage).error("serve file exists but could not be read; writes disabled")
            writeBlocked = true
            return
        }
        if let decoded = try? JSONDecoder().decode(ServeSettings.self, from: data) {
            current = decoded
        } else if !Self.setAside(file) {
            writeBlocked = true
        }
    }

    private static func setAside(_ file: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).bad-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            BismuthLog.logger(.storage).warning("serve file was unreadable and has been set aside")
            return true
        } catch {
            BismuthLog.logger(.storage).error("serve file was unreadable and could not be set aside; writes disabled")
            return false
        }
    }

    public func load() -> ServeSettings { current }

    public func save(_ settings: ServeSettings) throws {
        if writeBlocked { throw StoreError.unsafeToWrite }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(settings).write(to: file, options: .atomic)
        current = settings
    }
}
