import Foundation

/// Why a path was refused. The text goes back to the model as an error result.
public struct ToolDenied: Error, Sendable, Equatable {
    public var message: String
    public init(message: String) { self.message = message }
}

/// Decides whether a tool may read a path: it must be inside a readable folder or the chat's work folder, and
/// never inside the deny-list.
public enum PathScope {
    /// Expands `~`, resolves relative paths against the work folder, follows every symlink, and checks the real
    /// path. Whole path components are compared, so `/a/notes2` is not inside `/a/notes`. A deny-list entry that
    /// does not exist on disk still denies its normalised path.
    public static func check(_ path: String, scopes: Scopes, home: URL, workDirectory: URL,
                             dataDirectory: URL) -> Result<URL, ToolDenied> {
        let resolved = resolve(path, home: home, workDirectory: workDirectory)
        let comps = resolved.pathComponents
        let folded = comps.map(fold)
        let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory).pathComponents.map(fold)
        // The work folder is checked first because it lives under the data directory, which is otherwise denied.
        // A symlink or `..` leaving it resolves to a path outside it, so it still reaches the deny-list below.
        if isInside(folded, work) { return .success(resolved) }

        // Deny-list matching ignores case and Unicode form: over-matching is the safe direction.
        let deny = Scopes.denyList(home: home, dataDirectory: dataDirectory)
            .map { resolve($0, home: home, workDirectory: workDirectory).pathComponents.map(fold) }
        if deny.contains(where: { isInside(folded, $0) }) {
            return .failure(ToolDenied(message: "Not allowed: \(path) is in a protected location."))
        }
        let readable = scopes.readable.map { resolve($0, home: home, workDirectory: workDirectory).pathComponents }
        if readable.contains(where: { isInside(comps, $0) }) { return .success(resolved) }
        return .failure(ToolDenied(message: "Not allowed: \(path) is outside the folders you can read."))
    }

    /// `check` for the read-only file tools, which first take `work/x` for `x` (see `workAlias`). The rewritten path
    /// goes through the same `check` as any other.
    public static func checkRead(_ path: String, scopes: Scopes, home: URL, workDirectory: URL,
                                 dataDirectory: URL) -> Result<URL, ToolDenied> {
        check(workAlias(path, home: home, workDirectory: workDirectory), scopes: scopes, home: home,
              workDirectory: workDirectory, dataDirectory: dataDirectory)
    }

    /// A model told "in the work folder" often writes `work/picture.png`, but relative paths already start in the work
    /// folder. When a relative path's first part is `work` (any case), the work folder has no item called `work` in any
    /// case, and the rest of the path exists there, the rest comes back as `./rest` (`.` for `work` alone). Otherwise the
    /// path comes back as it was. A rest with `..`, or one that resolves outside the work folder (a symlink), is never
    /// used, so the result only ever points inside the work folder; `check` still decides on it.
    static func workAlias(_ path: String, home: URL, workDirectory: URL) -> String {
        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return path }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = parts.first, fold(first) == "work" else { return path }
        let rest = parts.dropFirst().filter { $0 != "." }
        guard !rest.contains(".."), !rest.contains(where: { $0.contains("\0") }) else { return path }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: workDirectory.path),
              !entries.contains(where: { fold($0) == "work" }) else { return path }
        let rewritten = rest.isEmpty ? "." : "./" + rest.joined(separator: "/")
        if !rest.isEmpty, (try? fm.attributesOfItem(atPath: workDirectory.appendingPathComponent(rest.joined(separator: "/")).path)) == nil {
            // Not there under that name: a real file that differs only in the kind of space counts as there.
            guard case .found? = ReadCheck.nearEntry(of: workDirectory.appendingPathComponent(rest.joined(separator: "/"))) else {
                return path
            }
        }
        let inside = resolve(rewritten, home: home, workDirectory: workDirectory).pathComponents.map(fold)
        let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory).pathComponents.map(fold)
        return isInside(inside, work) ? rewritten : path
    }

    /// The real path: symlinks followed in the deepest part that exists, the rest appended as written.
    static func resolve(_ path: String, home: URL, workDirectory: URL) -> URL {
        var p = path
        if p == "~" { p = home.path } else if p.hasPrefix("~/") { p = home.path + "/" + p.dropFirst(2) }
        let base = p.hasPrefix("/") ? URL(fileURLWithPath: p) : workDirectory.appendingPathComponent(p)
        var url = base.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" {
            tail.insert(url.lastPathComponent, at: 0)
            url = url.deletingLastPathComponent()
        }
        // realpath returns the on-disk case, which `resolvingSymlinksInPath` does not on case-insensitive volumes.
        var real: URL
        if let c = realpath(url.path, nil) {
            real = URL(fileURLWithPath: String(cString: c))
            free(c)
        } else {
            real = url.resolvingSymlinksInPath()
        }
        for t in tail { real.appendPathComponent(t) }
        // Not `standardizedFileURL`: it turns /private/var back into /var.
        return real
    }

    /// The path as the disk would be asked for it: `~` expanded, relative to the work folder, nothing collapsed or followed.
    static func asWritten(_ path: String, home: URL, workDirectory: URL) -> String {
        var p = path
        if p == "~" { p = home.path } else if p.hasPrefix("~/") { p = home.path + "/" + p.dropFirst(2) }
        return p.hasPrefix("/") ? p : workDirectory.path + "/" + p
    }

    /// Whether the path, or any folder above it (as written, and with `..` collapsed), resolves inside the work folder or a
    /// readable folder. A refused path for which this is true might be refused only because of what a link there points at,
    /// so the refusal tells more than the path itself.
    static func reachesReadableFolder(_ path: String, scopes: Scopes, home: URL, workDirectory: URL) -> Bool {
        let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory).pathComponents.map(fold)
        let readable = scopes.readable.map { resolve($0, home: home, workDirectory: workDirectory).pathComponents.map(fold) }
        let written = asWritten(path, home: home, workDirectory: workDirectory)
        var prefixes: [String] = []
        for text in [written, URL(fileURLWithPath: written).standardizedFileURL.path] {
            var parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            while !parts.isEmpty {
                prefixes.append("/" + parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        for prefix in Set(prefixes) {
            let comps = resolve(prefix, home: home, workDirectory: workDirectory).pathComponents.map(fold)
            if isInside(comps, work) || readable.contains(where: { isInside(comps, $0) }) { return true }
        }
        return false
    }

    /// Case and Unicode-form insensitive form of one path component.
    static func fold(_ component: String) -> String {
        component.decomposedStringWithCanonicalMapping.lowercased()
    }

    static func isInside(_ path: [String], _ folder: [String]) -> Bool {
        path.count >= folder.count && Array(path.prefix(folder.count)) == folder
    }
}
