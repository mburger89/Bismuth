import Foundation

public struct MCPDiscoveryReading: Sendable, Equatable {
    public var candidates: [MCPFoundCandidate]
    /// Files that exist but failed to parse.
    public var unreadable: Set<String>
    /// The folders to watch: each is a real folder that passed the protected-places walk (the project folder for a
    /// project file, the parent folder for a user-level one). Never a file, never a path that was not walked safely.
    public var watched: [URL]

    public init(candidates: [MCPFoundCandidate] = [], unreadable: Set<String> = [], watched: [URL] = []) {
        self.candidates = candidates
        self.unreadable = unreadable
        self.watched = watched
    }
}

/// What a path is, learned without following links. Tests inject their own to record every path touched.
public enum FileProbe: Sendable, Equatable {
    case missing, directory, file, other
    case symlink(String)

    /// lstat and readlink only.
    public static func real(_ path: String) -> FileProbe {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .missing }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let n = readlink(path, &buffer, Int(PATH_MAX))
            return n >= 0 ? .symlink(String(decoding: buffer[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)) : .other
        default: return .other
        }
    }
}

/// Reads other apps' MCP setups. Read-only: no file is written, locked or created.
public enum MCPDiscovery {
    private enum Format { case json, toml }

    private static let files: [(app: MCPFoundApp, path: String, format: Format)] = [
        (.claudeDesktop, "Library/Application Support/Claude/claude_desktop_config.json", .json),
        (.cursor, ".cursor/mcp.json", .json),
        (.lmStudio, ".lmstudio/mcp.json", .json),
        (.vsCode, "Library/Application Support/Code/User/mcp.json", .json),
        (.vsCodeInsiders, "Library/Application Support/Code - Insiders/User/mcp.json", .json),
        (.codex, ".codex/config.toml", .toml),
        (.openCode, ".config/opencode/opencode.json", .json),
        (.openCode, ".config/opencode/opencode.jsonc", .json),
        (.windsurf, ".codeium/windsurf/mcp_config.json", .json),
        (.devin, ".config/devin/mcp_config.json", .json),
        (.gemini, ".gemini/settings.json", .json),
        (.zed, ".config/zed/settings.json", .json)
    ]

    private struct Pass {
        let home: URL
        let probe: (String) -> FileProbe
        var candidates: [MCPFoundCandidate] = []
        var unreadable: Set<String> = []
        var watched: [URL] = []
        private var seen: Set<String> = []

        init(home: URL, probe: @escaping (String) -> FileProbe) {
            self.home = home
            self.probe = probe
        }

        mutating func watch(_ url: URL) {
            if seen.insert(url.path).inserted { watched.append(url) }
        }

        static let sizeCap = 16 * 1024 * 1024

        enum Opened { case missing, failed, data(Data) }

        /// Opens without blocking, requires a regular file on the descriptor itself, reads at most the cap.
        static func readRegular(_ path: String, followLinks: Bool) -> Opened {
            let fd = open(path, O_RDONLY | O_NONBLOCK | (followLinks ? 0 : O_NOFOLLOW))
            if fd < 0 { return errno == ENOENT || errno == ENOTDIR ? .missing : .failed }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= sizeCap else { return .failed }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n < 0 { return .failed }
                if n == 0 { break }
                data.append(buffer, count: n)
                if data.count > sizeCap { return .failed }
            }
            return .data(data)
        }

        /// nil when the file is missing, refused or unreadable (the last is recorded). `project` files are never
        /// reached through a link: anything but a plain file is refused silently, never followed or recorded.
        mutating func load(_ url: URL, _ format: Format, project: Bool = false, watchFolder: String? = nil) -> [String: Any]? {
            var path = url.path
            if project {
                if let watchFolder { watch(URL(fileURLWithPath: watchFolder, isDirectory: true)) }
                if probe(path) != .file { return nil }
            } else {
                // The folder is walked with the protected rule first; a link is followed only as text, step by step.
                guard let resolved = resolveUserFile(url) else { return nil }
                path = resolved.file
                watch(URL(fileURLWithPath: resolved.folder, isDirectory: true))
            }
            switch Self.readRegular(path, followLinks: false) {
            case .missing: return nil
            case .failed:
                if !project { unreadable.insert(url.path) }
                return nil
            case .data(let data):
                switch format {
                case .json:
                    if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return object }
                    if let object = try? LenientJSON.object(data) { return object }
                case .toml:
                    if let text = String(data: data, encoding: .utf8), let object = try? MiniTOML.parse(text) { return object }
                }
                unreadable.insert(url.path)
                return nil
            }
        }

        /// A user-level file: its folder walked safely, then each link on the way read (never followed by the system)
        /// and its destination folder walked the same way. nil when anything on the way is protected or missing.
        func resolveUserFile(_ url: URL) -> (file: String, folder: String)? {
            guard var folder = safeFolder(url.deletingLastPathComponent().path) else { return nil }
            var name = url.lastPathComponent
            var hops = 0
            while true {
                let path = folder + "/" + name
                guard case .symlink(let destination) = probe(path) else { return (path, folder) }
                hops += 1
                if hops > 16 { return nil }
                let target = MCPFoundRules.normalized(destination.hasPrefix("/") ? destination : folder + "/" + destination)
                guard !isProtectedText(target),
                      let next = safeFolder((target as NSString).deletingLastPathComponent) else { return nil }
                folder = next
                name = (target as NSString).lastPathComponent
            }
        }

        func isProtectedText(_ p: String) -> Bool {
            MCPFoundRules.isProtectedLocation(p, home: home) || MCPFoundRules.isProtectedLocation(p, home: home.resolvingSymlinksInPath())
        }

        /// A real folder, not a link.
        func isPlainDirectory(_ url: URL) -> Bool { probe(url.path) == .directory }

        /// Walks `path` from `/`, probing a component only after its text has passed the protected rule; a link is
        /// read, not followed by the system, and its destination is checked as text before the walk goes on.
        /// Returns the physical folder, or nil when it is protected, missing, not a folder or on another volume.
        func safeFolder(_ path: String) -> String? {
            let resolvedHome = home.resolvingSymlinksInPath()
            func protected(_ p: String) -> Bool {
                MCPFoundRules.isProtectedLocation(p, home: home) || MCPFoundRules.isProtectedLocation(p, home: resolvedHome)
            }
            func parts(_ p: String) -> [String] { p.split(separator: "/", omittingEmptySubsequences: true).map(String.init) }
            guard !protected(path) else { return nil }
            var remaining = parts(path)
            var current: [String] = []
            var hops = 0
            while !remaining.isEmpty {
                let part = remaining.removeFirst()
                if part == "." { continue }
                if part == ".." { _ = current.popLast(); continue }
                let candidate = "/" + (current + [part]).joined(separator: "/")
                if protected(candidate) { return nil }
                switch probe(candidate) {
                case .directory: current.append(part)
                case .symlink(let destination):
                    hops += 1
                    if hops > 16 { return nil }
                    if destination.hasPrefix("/") {
                        current = []
                        if protected(destination) { return nil }
                    } else if protected("/" + (current + parts(destination)).joined(separator: "/")) {
                        return nil
                    }
                    remaining = parts(destination) + remaining
                default: return nil
                }
            }
            let physical = "/" + current.joined(separator: "/")
            guard !protected(physical), !MCPFoundRules.isRemovableOrNetwork(URL(fileURLWithPath: physical)) else { return nil }
            return physical
        }

        mutating func add(_ found: [MCPFoundCandidate], app: MCPFoundApp) {
            candidates += found.map { MCPVariables.canonicalize($0, app: app, home: home) }
        }
    }

    public static func read(home: URL, previous: MCPDiscoveryReading?,
                            probe: @escaping (String) -> FileProbe = FileProbe.real) -> MCPDiscoveryReading {
        var pass = Pass(home: home, probe: probe)
        readClaudeCode(&pass)
        let enablementFile = home.appendingPathComponent(".gemini/mcp-server-enablement.json")
        let enablement = pass.load(enablementFile, .json)
        let enablementBroken = pass.unreadable.contains(enablementFile.path)
        for source in files {
            let url = home.appendingPathComponent(source.path)
            guard let root = pass.load(url, source.format) else { continue }
            if source.app == .gemini, enablementBroken {
                pass.unreadable.insert(url.path)
                continue
            }
            let off = source.app == .gemini ? MCPFoundSources.geminiDisabled(enablement) : []
            pass.add(MCPFoundSources.candidates(app: source.app, root: root, file: url.path, extraExcluded: off),
                     app: source.app)
        }
        if let previous {
            let claudeBroken = pass.unreadable.contains(home.appendingPathComponent(".claude.json").path)
            func id(_ c: MCPFoundCandidate) -> String { "\(c.key.app.rawValue)|\(c.file)|\(c.key.scope)|\(c.key.sourceName)" }
            var have = Set(pass.candidates.map(id))
            for c in previous.candidates where pass.unreadable.contains(c.file) || (claudeBroken && c.key.app == .claudeCode) {
                if have.insert(id(c)).inserted { pass.candidates.append(c) }
            }
        }
        return MCPDiscoveryReading(candidates: pass.candidates, unreadable: pass.unreadable, watched: pass.watched)
    }

    // MARK: Claude Code

    private struct Approval {
        var enabled: Set<String> = []
        var disabled: Set<String> = []
        var all = false

        mutating func absorb(_ settings: [String: Any]) {
            enabled.formUnion(MCPFoundSources.strings(settings["enabledMcpjsonServers"]))
            disabled.formUnion(MCPFoundSources.strings(settings["disabledMcpjsonServers"]))
            if settings["enableAllProjectMcpServers"] as? Bool == true { all = true }
        }

        func allows(_ name: String) -> Bool { !disabled.contains(name) && (all || enabled.contains(name)) }
    }

    private static func readClaudeCode(_ pass: inout Pass) {
        let home = pass.home
        let file = home.appendingPathComponent(".claude.json")
        guard let root = pass.load(file, .json) else { return }
        var found = MCPFoundSources.candidates(app: .claudeCode,
                                               entries: MCPFoundSources.entries(app: .claudeCode, root: root),
                                               scope: .user, file: file.path)
        let userSettings = home.appendingPathComponent(".claude/settings.json")
        var userApproval = Approval()
        if let settings = pass.load(userSettings, .json) { userApproval.absorb(settings) }
        let userSettingsBroken = pass.unreadable.contains(userSettings.path)

        let projects = (root["projects"] as? [String: Any]) ?? [:]
        for path in projects.keys.sorted() {
            guard path.hasPrefix("/"), let project = projects[path] as? [String: Any] else { continue }
            let scope = MCPFoundScope.project(path)
            let off = Set(MCPFoundSources.strings(project["disabledMcpServers"]))
            let local = MCPFoundSources.candidates(app: .claudeCode,
                                                   entries: MCPFoundSources.entries(app: .claudeCode, root: project),
                                                   scope: scope, file: file.path, excluded: off)
            found += local
            guard let physical = pass.safeFolder(path) else { continue }
            let folder = URL(fileURLWithPath: path, isDirectory: true)

            let mcpFile = folder.appendingPathComponent(".mcp.json")
            guard let mcp = pass.load(mcpFile, .json, project: true, watchFolder: physical) else { continue }
            var approval = userApproval
            approval.absorb(project)
            let claudeFolder = folder.appendingPathComponent(".claude")
            let localSettings = claudeFolder.appendingPathComponent("settings.local.json")
            if pass.isPlainDirectory(claudeFolder),
               let settings = pass.load(localSettings, .json, project: true, watchFolder: physical + "/.claude") {
                approval.absorb(settings)
            }
            if userSettingsBroken || pass.unreadable.contains(localSettings.path) {
                pass.unreadable.insert(mcpFile.path)
                continue
            }

            let taken = Set(local.map(\.key.sourceName))
            let entries = MCPFoundSources.entries(app: .claudeCode, root: mcp)
                .filter { !taken.contains($0.0) && !off.contains($0.0) && approval.allows($0.0) }
            found += MCPFoundSources.candidates(app: .claudeCode, entries: entries, scope: scope, file: mcpFile.path)
        }
        pass.add(found, app: .claudeCode)
    }
}
