import BismuthCore
import Foundation

/// Finds the agents' programs and says where and with what they run.
public struct AgentLauncher: Sendable {
    private let dataDirectory: URL
    private let home: URL
    private let loginPath: @Sendable () async -> String
    /// Where the programs are often installed, searched after the login shell's `PATH`.
    let extraFolders: [String]
    /// Claude Code's version, where it was recent enough.
    let claudeVersions = ProgramVersions()

    public init(dataDirectory: URL, home: URL,
                loginPath: @escaping @Sendable () async -> String = { await LoginPath.current() }) {
        self.init(dataDirectory: dataDirectory, home: home, loginPath: loginPath,
                  extraFolders: [home.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
    }

    /// Tests name their own folders, so they never find a program installed on this Mac.
    init(dataDirectory: URL, home: URL, loginPath: @escaping @Sendable () async -> String, extraFolders: [String]) {
        self.dataDirectory = dataDirectory
        self.home = home
        self.loginPath = loginPath
        self.extraFolders = extraFolders
    }

    /// The program's path, from the login shell's `PATH` or the usual folders; nil when it isn't installed.
    public func locate(_ kind: AgentKind) async -> String? {
        let command = switch kind {
        case .claude: "claude"
        case .codex: "codex"
        }
        return ServerProcess.resolve(command, path: await searchPath())
    }

    /// The login shell's `PATH` with the usual folders it lacks at its end. A child gets it too, so that a program found
    /// there finds `node`.
    private func searchPath() async -> String {
        let path = await loginPath()
        let present = Set(path.split(separator: ":").map(String.init))
        return ([path] + extraFolders.filter { !present.contains($0) }).filter { !$0.isEmpty }.joined(separator: ":")
    }

    /// The whole environment of a child. Nothing is inherited, so a key set in the user's shell is not used by accident.
    public func environment() async -> [String: String] {
        [
            "PATH": await searchPath(),
            "HOME": home.path,
            "USER": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
            ProcessSweep.variable: UUID().uuidString,
        ]
    }

    /// `<data>/Agents/<kind>/work`: the empty folder the program runs in, for this user only.
    public func workFolder(_ kind: AgentKind) throws -> URL {
        let folder = BismuthPaths.agentsDirectory(environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent("work", isDirectory: true)
        let owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: owner)
        try FileManager.default.setAttributes(owner, ofItemAtPath: folder.path) // one that was already there
        return folder
    }
}

/// The programs whose `--version` was found recent enough, each as it was on disk then.
final class ProgramVersions: @unchecked Sendable {
    private let lock = NSLock()
    private var recent: Set<String> = []

    func isRecent(_ key: String) -> Bool { lock.withLock { recent.contains(key) } }

    func note(_ key: String, recent isRecent: Bool) {
        lock.withLock {
            if isRecent { recent.insert(key) } else { recent.remove(key) }
        }
    }

    /// The program a path leads to, and when that was last changed.
    static func key(_ path: String) -> String {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let changed = (try? FileManager.default.attributesOfItem(atPath: real))?[.modificationDate] as? Date
        return "\(real) \(changed?.timeIntervalSince1970 ?? 0)"
    }
}
