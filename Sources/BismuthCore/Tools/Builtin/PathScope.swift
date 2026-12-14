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

    /// Case and Unicode-form insensitive form of one path component.
    private static func fold(_ component: String) -> String {
        component.decomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isInside(_ path: [String], _ folder: [String]) -> Bool {
        path.count >= folder.count && Array(path.prefix(folder.count)) == folder
    }
}
