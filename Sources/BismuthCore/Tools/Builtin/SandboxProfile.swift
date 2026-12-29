import Foundation

/// Builds the `sandbox-exec` profile (SBPL) for one shell command from the chat's scopes.
///
/// The profile starts from `(deny default)` and adds only what a shell and ordinary commands need. Rules are
/// evaluated last-match-wins, so the deny-list comes last and beats every allowance above it.
public enum SandboxProfile {
    /// Read-only system locations a shell needs: the dynamic loader, system binaries, frameworks, config files,
    /// the time-zone database, device nodes and Homebrew tools.
    static let systemReadable = ["/usr", "/bin", "/sbin", "/System", "/Library", "/private/etc",
                                 "/private/var/db/timezone", "/dev", "/opt/homebrew"]

    /// - Parameters:
    ///   - scopes: the folders and switches the user allowed.
    ///   - workDirectory: the chat's `Work/<chatID>` folder; readable and writable.
    ///   - home: the user's home folder, for the deny-list.
    ///   - dataDirectory: Bismuth's data directory, protected by the deny-list.
    ///   - tempDirectory: the folder the command gets as `TMPDIR`; readable and writable.
    public static func make(scopes: Scopes, workDirectory: URL, home: URL,
                            dataDirectory: URL = BismuthPaths.dataDirectory(),
                            tempDirectory: URL? = nil) -> String {
        let work = real(workDirectory.path, home: home, work: workDirectory)
        // A folder spelled so that it has no usual path is not allowed at all.
        let readable = scopes.readable.compactMap { PathScope.resolve($0, home: home, workDirectory: workDirectory)?.path }
        let writable = scopes.writable.compactMap { PathScope.resolve($0, home: home, workDirectory: workDirectory)?.path }
        let temp = tempDirectory.map { real($0.path, home: home, work: workDirectory) }

        var out: [String] = ["(version 1)", "(deny default)"]

        // A shell starts programs, forks for pipelines and background jobs, and signals only its own group.
        out.append("(allow process-exec*)")
        out.append("(allow process-fork)")
        out.append("(allow signal (target same-sandbox))")
        // Tools ask the kernel for CPU count, OS version and similar; none of it is user data.
        out.append("(allow sysctl-read)")
        // libinfo resolves the user and group names `ls -l` and `id` print.
        out.append("""
        (allow mach-lookup
            (global-name "com.apple.system.opendirectoryd.libinfo")
            (global-name "com.apple.system.opendirectoryd.membership"))
        """)
        // `stat` on every parent of an allowed path, so `cd`, `realpath` and `ls -l` work. Contents stay unreadable.
        let ancestors = ancestorsOf(["/etc", "/tmp"] + (scopes.network ? ["/var"] : []) + Self.systemReadable + readable + writable + [work] + (temp.map { [$0] } ?? []))
        out.append("(allow file-read-metadata\n" + ancestors.map { "    (literal \(quote($0)))" }.joined(separator: "\n") + ")")

        // The loader reads the root directory itself when it starts a program; nothing else is listed.
        out.append("(allow file-read-data (literal \"/\"))")
        out.append("(allow file-read*\n" + (Self.systemReadable + readable + writable + [work] + (temp.map { [$0] } ?? []))
            .map { "    \(rule($0))" }.joined(separator: "\n") + ")")
        out.append("(allow file-write*\n" + (writable + [work] + (temp.map { [$0] } ?? []))
            .map { "    \(rule($0))" }.joined(separator: "\n") + "\n    (literal \"/dev/null\")\n    (literal \"/dev/tty\"))")

        if scopes.network {
            // Outbound IP only (TCP and UDP, which DNS uses), plus the resolver's own socket. No bind, no inbound
            // and no other unix-domain sockets: an ssh-agent or container socket must stay unreachable.
            out.append("(allow network-outbound (remote ip) (literal \"/private/var/run/mDNSResponder\"))")
            // TLS asks the trust evaluation service; the system resolver asks dnssd. The resolver also needs to stat
            // the `/var` symlink (listed with the metadata literals above). That makes `confstr` report the user temp
            // folder, which is not writable, so with network on `mktemp` needs `-p "$TMPDIR"`.
            out.append("""
            (allow mach-lookup
                (global-name "com.apple.TrustEvaluationAgent")
                (global-name "com.apple.dnssd.service"))
            """)
        }

        // The deny-list comes last, so it wins over every allowance above, whatever the folders say. The chat's own
        // work folder lives inside the data directory, so it is carved out of that one entry.
        for entry in Scopes.denyList(home: home, dataDirectory: dataDirectory) {
            let path = real(entry, home: home, work: workDirectory)
            let target = "(subpath \(quote(path)))"
            if isInside(work, path) {
                out.append("(deny file-read* file-write* (require-all \(target) (require-not (subpath \(quote(work))))))")
            } else {
                out.append("(deny file-read* file-write* \(target))")
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// The profile for one local MCP server. It is `make` with the server's state folder in the work folder's place
    /// (readable, writable and carved out of the data-directory deny) and only the server's own extra folders, so the
    /// base rules, the network rules and the final deny-list are the shell tool's, unchanged. The deny-list stays
    /// last, so it beats every extra folder.
    ///
    /// - Parameters:
    ///   - scopes: the global scopes; their readable and writable folders apply to the server too (the network switch
    ///     is `network`, not `scopes.network`).
    ///   - stateDirectory: `<data>/MCP/<name>`; readable and writable.
    ///   - tempDirectory: the server's `TMPDIR`; readable and writable.
    ///   - extraReadable: the executable's folders and the server's own readable folders.
    ///   - extraWritable: the server's own writable folders.
    ///   - network: the already-combined switch (global network and the server's own).
    public static func makeForServer(scopes: Scopes, stateDirectory: URL, tempDirectory: URL,
                                     extraReadable: [String], extraWritable: [String], network: Bool,
                                     home: URL, dataDirectory: URL) -> String {
        let own = Scopes(readable: scopes.readable + extraReadable, writable: scopes.writable + extraWritable,
                         network: network, shell: true)
        return make(scopes: own, workDirectory: stateDirectory, home: home, dataDirectory: dataDirectory,
                    tempDirectory: tempDirectory)
    }

    /// The real path (symlinks followed, `/var` becomes `/private/var`), because the sandbox matches vnode paths.
    static func real(_ path: String, home: URL, work: URL) -> String {
        // A spelling with no usual path stays as written: the sandbox matches real paths only, so the rule matches nothing.
        PathScope.resolve(path, home: home, workDirectory: work)?.path ?? path
    }

    /// An SBPL string literal: backslash and double quote escaped.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// `literal` for a file, `subpath` for a folder (or for a path that does not exist yet).
    private static func rule(_ path: String) -> String {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
            return "(literal \(quote(path)))"
        }
        return "(subpath \(quote(path)))"
    }

    private static func ancestorsOf(_ paths: [String]) -> [String] {
        var seen = Set<String>(["/"])
        for p in paths {
            var url = URL(fileURLWithPath: p)
            while url.path != "/" {
                seen.insert(url.path)
                let parent = url.deletingLastPathComponent()
                guard parent.path.count < url.path.count else { break }
                url = parent
            }
        }
        return seen.sorted()
    }

    private static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
