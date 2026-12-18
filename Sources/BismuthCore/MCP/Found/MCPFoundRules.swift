import Foundation

/// Skip rules for found servers. Path comparisons only; nothing here touches a file except `isRemovableOrNetwork`.
public enum MCPFoundRules {
    /// Collapses `.` and `..` and repeated slashes without resolving links.
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    static func isInside(_ path: String, folder: String) -> Bool {
        let p = normalized(path), f = normalized(folder)
        return p == f || p.hasPrefix(f == "/" ? "/" : f + "/")
    }

    private static func isRelativePath(_ s: String) -> Bool {
        s == "." || s == ".." || s.hasPrefix("./") || s.hasPrefix("../")
    }

    private static let scriptExtensions: Set<String> = ["js", "mjs", "cjs", "ts", "py", "sh", "rb"]

    /// An argument that names a file in the project: absolute inside it, relative with a slash, or a bare script name.
    /// URLs, `@scope/pkg`, `~...` and `name:` prefixes (`github:org/repo`) are not paths.
    private static func argumentIsProjectPath(_ a: String, project: String) -> Bool {
        if a.isEmpty || a.hasPrefix("-") || a.hasPrefix("@") || a.hasPrefix("~") { return false }
        if a.hasPrefix("/") { return isInside(a, folder: project) }
        if isRelativePath(a) { return true }
        if a.contains("://") { return false }
        if let colon = a.firstIndex(of: ":"),
           a[a.startIndex..<colon].allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }) { return false }
        if a.contains("/") { return true }
        return scriptExtensions.contains((a as NSString).pathExtension.lowercased())
    }

    /// True when the server runs something from inside `project`: its command, a path argument or its working
    /// directory lies in the folder, or is relative (so it runs from there).
    public static func isInsideProject(command: String, arguments: [String], workingDirectory: String?,
                                       project: String) -> Bool {
        func hit(_ s: String, allowBareRelative: Bool) -> Bool {
            if s.hasPrefix("/") { return isInside(s, folder: project) }
            if isRelativePath(s) { return true }
            return allowBareRelative && s.contains("/") && !s.hasPrefix("~") && !s.hasPrefix("@")
        }
        if hit(command, allowBareRelative: true) { return true }
        if let cwd = workingDirectory, !cwd.isEmpty, !cwd.hasPrefix("~") {
            if !cwd.hasPrefix("/") || isInside(cwd, folder: project) { return true }
        }
        for argument in arguments {
            if argumentIsProjectPath(argument, project: project) { return true }
            if argument.hasPrefix("-"), let eq = argument.firstIndex(of: "=") {
                if argumentIsProjectPath(String(argument[argument.index(after: eq)...]), project: project) { return true }
            }
        }
        return false
    }

    /// A program inside an app bundle is that app's own helper.
    public static func isAppBundleProgram(_ command: String) -> Bool {
        command.contains(".app/Contents/")
    }

    /// Servers known to belong to an app and useless elsewhere. Matched on the program, not the name.
    public static func isKnownAppBound(command: String, arguments: [String]) -> Bool {
        if (command as NSString).lastPathComponent == "claude-db" { return true }
        return ([command] + arguments).contains { $0.contains("/node_modules/claude-db/") }
    }

    /// Folders macOS guards with a privacy prompt, plus other volumes. Path check only.
    public static func isProtectedLocation(_ path: String, home: URL) -> Bool {
        // APFS is case-insensitive: `/Users/x/documents/p` is the Documents folder too.
        let p = normalized(path).lowercased()
        if isInside(p, folder: "/volumes") { return true }
        let h = normalized(home.path).lowercased()
        for sub in ["desktop", "documents", "downloads", "library/mobile documents", "library/cloudstorage"]
        where isInside(p, folder: h + "/" + sub) { return true }
        return false
    }

    /// Removable or network volume. Call only for a path `isProtectedLocation` has already cleared.
    public static func isRemovableOrNetwork(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsLocalKey]) else { return false }
        return values.volumeIsRemovable == true || values.volumeIsLocal == false
    }
}
