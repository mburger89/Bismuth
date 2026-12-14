import Foundation

/// The `bismuth` terminal command: a symlink at `~/.local/bin/bismuth` to the CLI inside the app bundle. No admin
/// prompt and nothing outside the home folder.
struct CommandLineInstall: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case notInstalled
        case installed
        /// Our link (it targets some `bismuth-cli`) but not this copy's: an older Bismuth's command. Install updates it.
        case pointsElsewhere(URL)
        /// Something that isn't ours is at `~/.local/bin/bismuth`: a file, or a link to anything but a `bismuth-cli`.
        case foreign(URL)
        /// The CLI isn't in this build (a dev build without `bismuth-cli` next to the app).
        case cliMissing
    }

    enum Failure: Error, Equatable, LocalizedError {
        case cliMissing
        case foreign(URL)

        var errorDescription: String? {
            switch self {
            case .cliMissing: "This build of Bismuth has no command-line tool."
            case .foreign(let url): "\(url.path) is not a Bismuth link, so it was left alone."
            }
        }
    }

    static let pathHintText = "export PATH=\"$HOME/.local/bin:$PATH\"  # add to ~/.zprofile"

    let home: URL
    let cliInBundle: URL
    let loginPath: String?

    init(home: URL, cliInBundle: URL, loginPath: String?) {
        self.home = home
        self.cliInBundle = cliInBundle
        self.loginPath = loginPath
    }

    private var binDirectory: URL { home.appendingPathComponent(".local/bin", isDirectory: true) }
    private var link: URL { binDirectory.appendingPathComponent("bismuth") }

    /// What is at the link path: nothing, a symlink (with its target), or something that isn't a symlink.
    private enum Occupant {
        case nothing
        case symlink(URL)
        case other
    }

    private var occupant: Occupant {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: link.path)) != nil else { return .nothing }
        guard let target = try? fm.destinationOfSymbolicLink(atPath: link.path) else { return .other }
        let url = target.hasPrefix("/") ? URL(fileURLWithPath: target)
            : URL(fileURLWithPath: target, relativeTo: binDirectory).absoluteURL
        return .symlink(url)
    }

    /// Ours: a symlink whose target's last component is `bismuth-cli`, whether in a bundle or a dev build.
    private static func isOurs(_ target: URL) -> Bool { target.lastPathComponent == "bismuth-cli" }

    /// True when the link is ours, even if this copy has no CLI or the link points at another copy (so Uninstall works).
    var linkIsOurs: Bool {
        if case .symlink(let target) = occupant { return Self.isOurs(target) }
        return false
    }

    /// Whether the Install button can act: this copy has a CLI and what is at the link path isn't someone else's.
    var canInstall: Bool {
        switch state {
        case .notInstalled, .pointsElsewhere, .installed: true
        case .foreign, .cliMissing: false
        }
    }

    var state: State {
        if !FileManager.default.fileExists(atPath: cliInBundle.path) { return .cliMissing }
        switch occupant {
        case .nothing: return .notInstalled
        case .other: return .foreign(link)
        case .symlink(let target):
            guard Self.isOurs(target) else { return .foreign(target) }
            return target.standardizedFileURL.path == cliInBundle.standardizedFileURL.path ? .installed : .pointsElsewhere(target)
        }
    }

    /// Links `~/.local/bin/bismuth` to the bundled CLI, creating the folder. Replaces only our own link, through a temp
    /// link and an atomic rename, so a failure never loses a working link.
    func install() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cliInBundle.path) else { throw Failure.cliMissing }
        switch occupant {
        case .nothing: break
        case .other: throw Failure.foreign(link)
        case .symlink(let target): guard Self.isOurs(target) else { throw Failure.foreign(link) }
        }
        try fm.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        let temp = binDirectory.appendingPathComponent(".bismuth-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: temp, withDestinationURL: cliInBundle)
        if rename(temp.path, link.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    /// Removes the link, only if it is ours. Nothing there is fine.
    func uninstall() throws {
        switch occupant {
        case .nothing: return
        case .other: throw Failure.foreign(link)
        case .symlink(let target):
            guard Self.isOurs(target) else { throw Failure.foreign(link) }
            try FileManager.default.removeItem(at: link)
        }
    }

    /// The line to add to the shell profile when `~/.local/bin` isn't on the login shell's PATH (nil when it is, or
    /// when the PATH couldn't be read).
    var pathHint: String? {
        guard let loginPath else { return nil }
        let wanted = binDirectory.standardizedFileURL.path
        let onPath = loginPath.split(separator: ":").contains { entry in
            let text = String(entry)
            let expanded = text.hasPrefix("~/") ? home.path + text.dropFirst(1) : text
            return URL(fileURLWithPath: expanded).standardizedFileURL.path == wanted
        }
        return onPath ? nil : Self.pathHintText
    }

    /// The CLI in the running app's bundle (`Contents/Helpers/bismuth-cli`), else `bismuth-cli` next to the app's
    /// executable (a dev build). The URL is returned even when nothing is there; `state` then reads `.cliMissing`.
    static func bundledCLI(bundleURL: URL = Bundle.main.bundleURL, executableURL: URL? = Bundle.main.executableURL) -> URL {
        let inBundle = bundleURL.appendingPathComponent("Contents/Helpers/bismuth-cli")
        if FileManager.default.fileExists(atPath: inBundle.path) { return inBundle }
        let beside = (executableURL ?? bundleURL).deletingLastPathComponent().appendingPathComponent("bismuth-cli")
        return FileManager.default.fileExists(atPath: beside.path) ? beside : inBundle
    }

    static let pathSentinel = "__BISMUTH_PATH__"

    /// The PATH a login shell has, read once off the main actor. The shell runs in its own process group; the read is
    /// polled against a deadline, and the whole group is killed at the end. nil if the shell fails or the deadline passes.
    static func readLoginPath(shell: String = "/bin/zsh", arguments: [String] = ["-lc", "printf '\(pathSentinel)%s' \"$PATH\""],
                              timeout: TimeInterval = 5) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probe(shell: shell, arguments: arguments, timeout: timeout))
            }
        }
    }

    private static func probe(shell: String, arguments: [String], timeout: TimeInterval) -> String? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, readEnd)
        posix_spawn_file_actions_addclose(&actions, writeEnd)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = ([shell] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, shell, &actions, &attributes, argv, environ)
        close(writeEnd)
        guard spawned == 0 else { close(readEnd); return nil }
        defer {
            killpg(pid, SIGKILL)
            close(readEnd)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(timeout)
        var finished = false
        while Date() < deadline {
            var poller = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            if poll(&poller, 1, 100) > 0 {
                let count = read(readEnd, &buffer, buffer.count)
                if count > 0 { collected.append(contentsOf: buffer[0..<count]); continue }
                if count == 0 { finished = true; break }
            }
            // The shell is gone: take what is already in the pipe and stop, even if a stray child holds it open.
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid {
                guard status == 0 else { return nil }
                finished = true
                break
            }
        }
        guard finished else { return nil }
        var tail = [UInt8](repeating: 0, count: 4096)
        var fl = fcntl(readEnd, F_GETFL); fl |= O_NONBLOCK; _ = fcntl(readEnd, F_SETFL, fl)
        while case let n = read(readEnd, &tail, tail.count), n > 0 { collected.append(contentsOf: tail[0..<n]) }
        let text = String(decoding: collected, as: UTF8.self)
        guard let range = text.range(of: pathSentinel, options: .backwards) else { return nil }
        let value = String(text[range.upperBound...])
        return value.isEmpty ? nil : value
    }
}

/// The login PATH, read at most once per process.
actor LoginPathCache {
    static let shared = LoginPathCache()
    private var task: Task<String?, Never>?
    func value() async -> String? {
        if let task { return await task.value }
        let task = Task { await CommandLineInstall.readLoginPath() }
        self.task = task
        return await task.value
    }
}
