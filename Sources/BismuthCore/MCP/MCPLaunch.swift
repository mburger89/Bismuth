import Foundation

/// How to start one local (stdio) MCP server: the program, its arguments, its environment and its folders.
public struct MCPLaunchPlan: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    /// `<data>/MCP/<name>`: the server's own folder, readable and writable, also its default working directory.
    public var stateDirectory: URL
    /// `<state>/tmp`: the server's `TMPDIR`.
    public var tempDirectory: URL
    /// `workingDirectory` from the config (made readable, not writable, in the sandbox), or the state folder. The
    /// launcher passes it to `ServerProcess` as `currentDirectory`.
    public var workingDirectory: URL
    public var sandboxed: Bool
}

public enum MCPLaunch {
    /// Builds the launch plan. It creates the state folder and the temp folder (so the sandbox profile and the
    /// working directory exist) and starts nothing; the manager hands the plan to `ServerProcess`.
    ///
    /// The temp folder is `<state>/tmp`: it stays inside the server's own folder, which the profile already grants,
    /// and the data-directory deny carves out only that one folder.
    ///
    /// With `scopes.sandbox` off, every server is unsandboxed, whatever its own setting.
    ///
    /// Global network off is the manager's job for unsandboxed servers (it stops them); a sandboxed server's profile
    /// only gets network when `scopes.network` and the server's own switch are both on.
    ///
    /// - Parameters:
    ///   - environment: the server's resolved environment (secrets already read from the Keychain); it wins over the
    ///     defaults, `PATH` included.
    ///   - loginPath: the `PATH` to find the command on and to give the child; `LoginPath.current()` in the app.
    public static func plan(_ server: MCPServerConfig, stdio: MCPStdio, environment: [String: String],
                            scopes: Scopes, home: URL, dataDirectory: URL, loginPath: String) throws -> MCPLaunchPlan {
        guard MCPServerConfig.isValidName(server.name) else {
            throw MCPError.protocolError("The server name isn't valid.")
        }
        guard let resolved = ServerProcess.resolve(stdio.command, path: loginPath) else {
            throw MCPError.protocolError("Can't find \(stdio.command) on your PATH.")
        }
        let state = BismuthPaths.mcpDirectory(environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
            .appendingPathComponent(server.name, isDirectory: true)
        let temp = state.appendingPathComponent("tmp", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        } catch {
            throw MCPError.protocolError("Can't create the folder for \(server.name): \(error.localizedDescription)")
        }

        var env: [String: String] = [
            "PATH": loginPath,
            "HOME": home.path,
            "TMPDIR": temp.path + "/",
            "LANG": "en_US.UTF-8",
            "XDG_CACHE_HOME": state.appendingPathComponent("cache").path,
            "npm_config_cache": state.appendingPathComponent("npm").path,
        ]
        for (key, value) in environment { env[key] = value }
        env[ProcessSweep.variable] = UUID().uuidString // after the merge: a config cannot override the marker

        let working = stdio.workingDirectory.map {
            SandboxProfile.real($0, home: home, work: state)
        }.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? state

        guard !server.sandbox.unsandboxed, scopes.sandbox else {
            return MCPLaunchPlan(executable: resolved, arguments: stdio.arguments, environment: env,
                                 stateDirectory: state, tempDirectory: temp, workingDirectory: working,
                                 sandboxed: false)
        }

        let profile = SandboxProfile.makeForServer(
            scopes: scopes, stateDirectory: state, tempDirectory: temp,
            extraReadable: executableFolders(resolved, home: home) + server.sandbox.readable
                + (stdio.workingDirectory == nil || isBroad(working.path, home: home) ? [] : [working.path]),
            extraWritable: server.sandbox.writable,
            network: scopes.network && server.sandbox.network, home: home, dataDirectory: dataDirectory)
        return MCPLaunchPlan(executable: "/usr/bin/sandbox-exec",
                             arguments: ["-p", profile, resolved] + stdio.arguments, environment: env,
                             stateDirectory: state, tempDirectory: temp, workingDirectory: working, sandboxed: true)
    }

    /// True for `/`, home and every ancestor of home (`/Users`): a grant that would expose far more than one folder.
    static func isBroad(_ path: String, home: URL) -> Bool {
        if path == "/" { return true }
        var homes = [home.standardizedFileURL.path]
        if let real = realpath(home.path, nil) { homes.append(String(cString: real)); free(real) }
        return homes.contains { $0 == path || $0.hasPrefix(path.hasSuffix("/") ? path : path + "/") }
    }

    /// True when `path` is inside home (not home itself), by either spelling of home.
    private static func depthBelowHome(_ path: String, home: URL) -> Int? {
        var homes = [home.standardizedFileURL.path]
        if let real = realpath(home.path, nil) { homes.append(String(cString: real)); free(real) }
        for h in homes where path.hasPrefix(h + "/") {
            return path.dropFirst(h.count + 1).split(separator: "/").count
        }
        return nil
    }

    /// The folders an executable needs: its own folder, and its parent (homebrew `Cellar`, `.venv/bin`), for the path
    /// as found and with symlinks followed. Never `/`, home or an ancestor of home. The parent is added only when it
    /// is outside home or at least two levels below it, so `~/.cargo/bin/x` does not expose `~/.cargo`.
    static func executableFolders(_ path: String, home: URL) -> [String] {
        var folders: [String] = []
        var seen = Set<String>()
        var candidates = [path]
        let followed = resolved(path)
        if followed != path { candidates.append(followed) }
        for candidate in candidates {
            // Every folder is resolved before it is checked, as `make` resolves it later: a symlinked folder or parent
            // that points at home must be judged by where it lands.
            let folder = URL(fileURLWithPath: candidate).deletingLastPathComponent()
            let parent = folder.deletingLastPathComponent()
            var wanted = [resolved(folder.path)]
            let realParent = resolved(parent.path)
            if depthBelowHome(realParent, home: home).map({ $0 >= 2 }) ?? true { wanted.append(realParent) }
            for p in wanted where !isBroad(p, home: home) {
                if seen.insert(p).inserted { folders.append(p) }
            }
        }
        return folders
    }

    /// Symlinks followed, and the usual spelling, so `isBroad` knows home however the path was written.
    private static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        let followed = String(cString: real)
        return PathScope.usualSpelling(URL(fileURLWithPath: followed))?.path ?? followed
    }
}
