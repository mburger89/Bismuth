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
        let outside = ToolDenied(message: "Not allowed: \(path) is outside the folders you can read.")
        guard let resolved = resolve(path, home: home, workDirectory: workDirectory) else { return .failure(outside) }
        let comps = resolved.pathComponents
        let folded = comps.map(fold)
        let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory)?.pathComponents.map(fold)
        // The work folder is checked first because it lives under the data directory, which is otherwise denied.
        // A symlink or `..` leaving it resolves to a path outside it, so it still reaches the deny-list below.
        if let work, isInside(folded, work) { return .success(resolved) }

        // Deny-list matching ignores case and Unicode form: over-matching is the safe direction.
        let deny = Scopes.denyList(home: home, dataDirectory: dataDirectory)
            .map { (resolve($0, home: home, workDirectory: workDirectory) ?? URL(fileURLWithPath: $0)).pathComponents.map(fold) }
        // /dev/fd is the app's own open files, whatever they are. Not on the deny-list: the shell's sandbox needs /dev.
        if isInside(folded, ["/", "dev"]) || deny.contains(where: { isInside(folded, $0) }) {
            return .failure(ToolDenied(message: "Not allowed: \(path) is in a protected location."))
        }
        let readable = scopes.readable.compactMap { resolve($0, home: home, workDirectory: workDirectory)?.pathComponents }
        if readable.contains(where: { isInside(comps, $0) }) { return .success(resolved) }
        return .failure(outside)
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
        guard let inside = resolve(rewritten, home: home, workDirectory: workDirectory)?.pathComponents.map(fold),
              let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory)?.pathComponents.map(fold)
        else { return path }
        return isInside(inside, work) ? rewritten : path
    }

    /// The real path: symlinks followed in the deepest part that exists, the rest appended as written. Other spellings of a
    /// folder (see `usualSpelling`) come back as the usual one; nil when that can't be found, and the path must be refused.
    static func resolve(_ path: String, home: URL, workDirectory: URL) -> URL? {
        var p = path
        if p == "~" { p = home.path } else if p.hasPrefix("~/") { p = home.path + "/" + p.dropFirst(2) }
        let base = p.hasPrefix("/") ? URL(fileURLWithPath: p) : workDirectory.appendingPathComponent(p)
        var url = base.standardizedFileURL
        // Before the walk: `realpath` gives nothing for `/.resolve`.
        while let plain = withoutLookupPrefix(url.path) { url = URL(fileURLWithPath: plain).standardizedFileURL }
        // Foundation reads `/.file/id=…` as a file reference and can give it no path at all.
        guard url.path.hasPrefix("/") else { return nil }
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" {
            let parent = url.deletingLastPathComponent()
            guard parent.path.count < url.path.count else { return nil }
            tail.insert(url.lastPathComponent, at: 0)
            url = parent
        }
        // realpath returns the on-disk case, which `resolvingSymlinksInPath` does not on case-insensitive volumes.
        var real: URL
        if let c = realpath(url.path, nil) {
            real = URL(fileURLWithPath: String(cString: c))
            free(c)
        } else if url.path.hasPrefix("/.vol/") {
            // `resolvingSymlinksInPath` would rewrite it without `/private`; `usualSpelling` below does it properly.
            real = url
        } else {
            real = url.resolvingSymlinksInPath()
        }
        guard var usual = usualSpelling(real) else { return nil }
        for t in tail { usual.appendPathComponent(t) }
        // A missing item under one of these, or a spelling in another case, has no usual path.
        if mayBeOtherSpelling(usual.path), ["/.vol/", "/.file/", "/.resolve/", "/.nofollow/"]
            .contains(where: usual.path.lowercased().hasPrefix) { return nil }
        // Not `standardizedFileURL`: it turns /private/var back into /var.
        return usual
    }

    /// The usual path of an item that `realpath` leaves under another name: `/System/Volumes/Data/…`, `/.vol/<device>/<inode>`,
    /// `/.nofollow/…` and `/.resolve/<flags>/…`. Any other path comes back as it is. Nothing is opened. nil when not found.
    static func usualSpelling(_ url: URL) -> URL? {
        guard mayBeOtherSpelling(url.path) else { return url }
        var path = url.path
        while let plain = withoutLookupPrefix(path) { path = plain }
        let lower = path.lowercased()
        guard lower.hasPrefix("/.vol/") || lower.hasPrefix("/system/volumes/data/") else {
            return path == url.path ? url : URL(fileURLWithPath: path)
        }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        // A file with several names: asked by itself the system may answer with any of them, so ask for its folder.
        if info.st_mode & S_IFMT != S_IFDIR, info.st_nlink > 1 {
            let file = URL(fileURLWithPath: path)
            return fullPath(file.deletingLastPathComponent().path)
                .map { URL(fileURLWithPath: $0).appendingPathComponent(file.lastPathComponent) }
        }
        return fullPath(path).map { URL(fileURLWithPath: $0) }
    }

    /// Cheap first test, so ordinary paths cost nothing more: each other spelling starts `/.` or `/System/`.
    private static func mayBeOtherSpelling(_ path: String) -> Bool {
        path.hasPrefix("/.") || path.prefix(8).lowercased() == "/system/"
    }

    /// `path` without a leading `/.nofollow` or `/.resolve/<flags>`, which only change how the rest is looked up.
    private static func withoutLookupPrefix(_ path: String) -> String? {
        guard path.hasPrefix("/.") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        let count: Int
        switch parts.first?.lowercased() {
        case ".nofollow": count = 1
        case ".resolve" where parts.count > 1 && parts[1].allSatisfy(\.isNumber): count = 2
        default: return nil
        }
        guard parts.count > count else { return nil }
        return "/" + parts.dropFirst(count).joined(separator: "/")
    }

    /// `ATTR_CMN_FULLPATH`: the path the file system itself gives for an item.
    private static func fullPath(_ path: String) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_FULLPATH)
        // The reply: its length, then where the text is (from that field on) and how long, the NUL counted.
        var reply = [UInt8](repeating: 0, count: 12 + Int(PATH_MAX))
        return reply.withUnsafeMutableBytes { bytes -> String? in
            guard getattrlist(path, &request, bytes.baseAddress, bytes.count, 0) == 0 else { return nil }
            let start = 4 + Int(bytes.loadUnaligned(fromByteOffset: 4, as: Int32.self))
            let length = Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            guard length > 1, start >= 12, start + length <= bytes.count else { return nil }
            return String(decoding: bytes[start..<(start + length - 1)], as: UTF8.self)
        }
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
        let work = resolve(workDirectory.path, home: home, workDirectory: workDirectory)?.pathComponents.map(fold)
        let readable = scopes.readable.compactMap { resolve($0, home: home, workDirectory: workDirectory)?.pathComponents.map(fold) }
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
            guard let comps = resolve(prefix, home: home, workDirectory: workDirectory)?.pathComponents.map(fold) else { continue }
            if work.map({ isInside(comps, $0) }) == true || readable.contains(where: { isInside(comps, $0) }) { return true }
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
