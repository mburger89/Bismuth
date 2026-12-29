import Foundation

/// The check the read-only file tools (`read_file`, `list_directory`, `watch_video`) make before they open a path, and the
/// same check the app makes to answer a call that is certain to fail without asking. One source for both, so the text a
/// skipped call gets is the text the tool gives.
public enum ReadCheck {
    /// What the tool's text says when nothing is there: a file, or a folder.
    public enum Subject: Sendable {
        case file, folder

        var missing: String { self == .folder ? "No such folder: " : "No such file: " }
        func unreadable(_ path: String) -> String { self == .folder ? "Cannot list \(path)." : "Cannot read \(path)." }
    }

    public enum Verdict: Equatable, Sendable {
        /// Allowed and something is there (or a symlink): the tool goes on.
        case go(URL)
        /// The name was not there but one real file differs only in the kind of space: that file.
        case corrected(URL)
        /// Refused. `certain`: it would be refused whether or not anything is there.
        case refused(String, certain: Bool)
        /// Allowed, and the disk says definitely nothing is there.
        case missing(String)
        /// Allowed, but the disk gave no clear answer (no permission, I/O error, ...).
        case unreadable(String)

        /// The file to open, when the tool goes on.
        public var url: URL? {
            switch self {
            case .go(let url), .corrected(let url): url
            default: nil
            }
        }

        /// The text the tool returns when it stops here; nil when it goes on.
        public var failure: String? {
            switch self {
            case .go, .corrected: nil
            case .refused(let text, _), .missing(let text), .unreadable(let text): text
            }
        }

        /// The failure text when the call is certain to fail with no new information; nil otherwise.
        public var certainFailure: String? {
            switch self {
            case .refused(let text, certain: true), .missing(let text): text
            default: nil
            }
        }
    }

    enum Presence { case present, missing, unknown }

    /// `lstat`: only ENOENT and ENOTDIR are a definite "not there". A symlink, even a broken one, is present.
    static func presence(atPath path: String) -> Presence {
        guard !path.utf8.contains(0) else { return .unknown }
        var info = stat()
        if lstat(path, &info) == 0 { return .present }
        return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown
    }

    public static func verdict(_ path: String, subject: Subject, context: ToolContext) -> Verdict {
        let home = context.home, work = context.workDirectory
        let aliased = PathScope.workAlias(path, home: home, workDirectory: work)
        let url: URL
        switch PathScope.check(aliased, scopes: context.scopes, home: home, workDirectory: work, dataDirectory: context.dataDirectory) {
        case .failure(let denied):
            let certain = !PathScope.reachesReadableFolder(aliased, scopes: context.scopes, home: home, workDirectory: work)
            return .refused(denied.message, certain: certain)
        case .success(let u): url = u
        }
        switch presence(atPath: url.path) {
        case .present: return .go(url)
        case .unknown: return .unreadable(subject.unreadable(path))
        case .missing:
            // The path as written, without the `..` collapsing and parent-skipping `resolve` does, must agree.
            guard presence(atPath: PathScope.asWritten(aliased, home: home, workDirectory: work)) == .missing,
                  foldersExist(for: url, context: context) else { return .unreadable(subject.unreadable(path)) }
            switch nearEntry(of: url) {
            case .none: return .missing(subject.missing + path)
            case .some(.unreadable): return .unreadable(subject.unreadable(path))
            case .some(.found(let candidate)):
                // The real file goes through the same check as any path: a link with such a name cannot lead outside.
                if case .success(let checked) = PathScope.check(candidate.path, scopes: context.scopes, home: home,
                                                               workDirectory: work, dataDirectory: context.dataDirectory),
                   presence(atPath: checked.path) == .present {
                    return .corrected(checked)
                }
                return .unreadable(subject.unreadable(path))
            }
        }
    }

    /// "Missing" is only true when the folder that makes the path readable is there: a drive that is not plugged in gives
    /// "not there" for everything on it. The work folder, which is made on first use, needs no such check. A path under several
    /// readable folders needs every one of them there (a nested one may be a mount point of its own).
    static func foldersExist(for url: URL, context: ToolContext) -> Bool {
        let home = context.home, work = context.workDirectory
        let workParts = PathScope.resolve(work.path, home: home, workDirectory: work)?.pathComponents.map(PathScope.fold)
        if let workParts, PathScope.isInside(url.pathComponents.map(PathScope.fold), workParts) { return true }
        let containing = context.scopes.readable
            .compactMap { PathScope.resolve($0, home: home, workDirectory: work) }
            .filter { PathScope.isInside(url.pathComponents, $0.pathComponents) }
        return containing.allSatisfy { presence(atPath: $0.path) == .present }
    }

    enum Near { case found(URL), unreadable }

    /// For a name that is not there: the one entry of its folder that differs from it only in the kind of space (and the
    /// Unicode form). nil when there is none or there are several; `.unreadable` when the folder is there but cannot be
    /// listed. Only the last part of the path is compared.
    static func nearEntry(of url: URL) -> Near? {
        let parent = url.deletingLastPathComponent()
        guard presence(atPath: parent.path) == .present else { return presence(atPath: parent.path) == .unknown ? .unreadable : nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return .unreadable }
        let wanted = spaceFolded(url.lastPathComponent)
        var found: String?
        for name in names where spaceFolded(name) == wanted {
            if found != nil { return nil }
            found = name
        }
        return found.map { .found(parent.appendingPathComponent($0)) }
    }

    /// Every Unicode space character as a plain space, and the canonical Unicode form: how a typed name is compared with a real one.
    public static func spaceFolded(_ name: String) -> String {
        var plain = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            plain.append(scalar.properties.generalCategory == .spaceSeparator ? " " : scalar)
        }
        return String(plain).precomposedStringWithCanonicalMapping
    }

    private static func validates(_ check: () throws -> Void) -> Bool {
        do { try check(); return true } catch { return false }
    }

    /// The text a call gets without being asked about, or nil when it must be asked (or run) as usual. Touches the disk,
    /// so it runs off the main actor. Only a call whose tool would fail at the path check, with the arguments valid, counts.
    public static func skipText(_ call: ToolCall, context: ToolContext) -> String? {
        guard case .string(let path)? = call.arguments["path"] else { return nil }
        let subject: Subject
        switch call.name {
        case "read_file":
            guard validates({ _ = try intArgument(call.arguments["offset"], name: "offset") }),
                  validates({ _ = try intArgument(call.arguments["limit"], name: "limit") }) else { return nil }
            subject = .file
        case "list_directory":
            subject = .folder
        case "watch_video":
            guard let videos = context.videos, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  validates({ _ = try WatchVideoTool.seconds(call.arguments["start"], name: "start") }),
                  validates({ _ = try WatchVideoTool.seconds(call.arguments["end"], name: "end") }),
                  WatchVideoTool.attachedVideo(for: call, in: videos.attached) == nil else { return nil }
            subject = .file
        default:
            return nil
        }
        return verdict(path, subject: subject, context: context).certainFailure
    }
}
