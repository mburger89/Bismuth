import Foundation

public struct ModelRoots: Sendable {
    public var lmStudio: URL?
    public var hermes: URL?
    public var ollama: URL?
    public var huggingFace: URL?
    public var extraFolders: [URL]

    public init(lmStudio: URL? = nil, hermes: URL? = nil, ollama: URL? = nil, huggingFace: URL? = nil,
                extraFolders: [URL] = []) {
        self.lmStudio = lmStudio
        self.hermes = hermes
        self.ollama = ollama
        self.huggingFace = huggingFace
        self.extraFolders = extraFolders
    }

    public static func standard(home: URL) -> ModelRoots {
        ModelRoots(
            lmStudio: home.appendingPathComponent(".lmstudio/models", isDirectory: true),
            hermes: home.appendingPathComponent(".hermes/models", isDirectory: true),
            ollama: home.appendingPathComponent(".ollama/models", isDirectory: true),
            huggingFace: home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true),
            extraFolders: []
        )
    }
}

/// `stat(2)` by path; the type has a member of the same name that would hide the system call.
private func sysStat(_ path: String, _ info: inout stat) -> Int32 { stat(path, &info) }

/// Discovers GGUF models in the configured roots and remembers them, so models on an unmounted
/// drive stay listed (offline).
public struct ModelCatalog: Sendable {
    private let roots: ModelRoots
    private let cacheFile: URL
    private let projectorIndex: ProjectorIndex?
    private let home: URL

    public init(roots: ModelRoots, cacheFile: URL, projectorIndex: ProjectorIndex? = nil,
                fileManager: FileManager = .default,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        self.roots = roots
        self.cacheFile = cacheFile
        self.projectorIndex = projectorIndex
    }

    /// The folders a scan looks in, in order.
    public var searchedFolders: [URL] {
        [roots.lmStudio, roots.hermes, roots.ollama, roots.huggingFace].compactMap { $0 } + roots.extraFolders
    }

    /// Scans the built-in places and the ones the user added.
    public func scan(added: [ModelLocation]) -> ModelScan {
        let fm = FileManager.default
        let cached = loadCache()
        let cachedByID = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var fresh: [ModelEntry] = []
        var failedRoots: Set<String> = []
        func collect(_ key: String, _ result: ScanResult) {
            fresh += result.entries
            if result.failed { failedRoots.insert(key) }
        }
        if let root = roots.lmStudio, isDirectory(root, fm) {
            collect("lmStudio", scanGGUFTree(root: Self.realURL(root), source: .lmStudio, cache: cachedByID, fm: fm) { "lmStudio:\($0.relative)" })
        }
        if let root = roots.hermes, isDirectory(root, fm) {
            collect("hermes", scanGGUFTree(root: Self.realURL(root), source: .hermes, cache: cachedByID, fm: fm) { "hermes:\($0.relative)" })
        }
        for folder in roots.extraFolders where isDirectory(folder, fm) {
            collect(Self.folderKey(folder),
                    scanGGUFTree(root: Self.realURL(folder), source: .folder, cache: cachedByID, fm: fm) { "folder:\($0.absolute)" })
        }
        if let root = roots.ollama, isDirectory(root, fm) {
            collect("ollama", scanOllama(root: root, cache: cachedByID, fm: fm))
        }
        if let root = roots.huggingFace, isDirectory(root, fm) {
            collect("huggingFace", scanHuggingFace(root: root, cache: cachedByID, fm: fm))
        }

        // Added places, after the built-in ones: an entry whose real path is already listed is dropped.
        var statuses: [String: ModelLocationStatus] = [:]
        var addedEntries: [ModelEntry] = []
        var missingPlaces: Set<String> = []
        var failedPlaces: Set<String> = []
        var droppedIDs: Set<String> = []
        var seenPaths: Set<String> = []
        var uniqueAdded: [ModelLocation] = []
        if !added.isEmpty {
            for entry in fresh { seenPaths.insert(Self.realPath(entry.fileURL)) }
            var seenPlaces: Set<String> = []
            uniqueAdded = added.filter { seenPlaces.insert($0.id).inserted }
        }
        for location in uniqueAdded {
            let result = scanAdded(location, cache: cachedByID, fm: fm)
            var listed = 0
            for entry in result.entries {
                listed += 1
                if seenPaths.insert(Self.realPath(entry.fileURL)).inserted {
                    addedEntries.append(entry)
                } else {
                    droppedIDs.insert(entry.id)
                }
            }
            if result.missing { missingPlaces.insert(location.id) }
            if result.failed { failedPlaces.insert(location.id) }
            if result.missing {
                statuses[location.id] = .missing
            } else if listed > 0 {
                statuses[location.id] = .found(models: listed, leftOut: result.leftOut)
            } else {
                statuses[location.id] = .problem(result.problem ?? "No models in this folder.")
            }
        }

        var byID: [String: ModelEntry] = [:]
        for entry in fresh + addedEntries { byID[entry.id] = entry }
        // Remembered entries: kept (offline) while their place is unreachable, or failed and the file may still be there.
        // One whose real path is listed already (or kept already) is a stale copy and goes.
        var listed = Set(byID.values.map { Self.realPath($0.fileURL) })
        let remembered = cached.sorted { ($0.source == .folder ? 1 : 0, $0.id) < ($1.source == .folder ? 1 : 0, $1.id) }
        for var old in remembered where byID[old.id] == nil && !droppedIDs.contains(old.id) {
            let missingPlace = isUnreachable(old, fm)
                || isOfflineAdded(old, places: uniqueAdded, among: missingPlaces)
            let failedPlace = isInFailedRoot(old, failedRoots)
                || isOfflineAdded(old, places: uniqueAdded, among: failedPlaces)
            guard missingPlace || (failedPlace && !Self.isCertainlyGone(old.fileURL, fm)) else { continue }
            // An older build listed drafters.
            guard old.info?.architecture != Self.drafterArchitecture else { continue }
            guard listed.insert(Self.realPath(old.fileURL)).inserted else { continue }
            old.isOffline = true
            byID[old.id] = old
        }
        let result = byID.values.sorted {
            let order = $0.displayName.caseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        saveCache(result, fm)
        return ModelScan(entries: result, locations: statuses)
    }

    public func scan() -> [ModelEntry] {
        scan(added: []).entries
    }

    /// True when `entry` belongs to one of the added places named in `among`.
    private func isOfflineAdded(_ entry: ModelEntry, places: [ModelLocation], among: Set<String>) -> Bool {
        guard entry.source == .folder, !among.isEmpty else { return false }
        return places.contains { place in
            guard among.contains(place.id) else { return false }
            let path = entry.fileURL.path
            let real = Self.realURL(place.url).path
            return path == place.path || path == real || path.hasPrefix(place.path + "/") || path.hasPrefix(real + "/")
        }
    }

    /// True when the file or folder is certainly not there any more: the nearest folder above it that exists can be
    /// listed and doesn't hold it. An unreadable folder on the way leaves it uncertain.
    static func isCertainlyGone(_ url: URL, _ fm: FileManager) -> Bool {
        var path = url.path
        while path.count > 1 {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            if let names = try? fm.contentsOfDirectory(atPath: parent) { return !names.contains(name) }
            var info = Darwin.stat()
            guard Darwin.lstat(parent, &info) != 0, errno == ENOENT else { return false }
            path = parent
        }
        return false
    }

    // MARK: - Scanning

    private struct Location { var relative: String; var absolute: String }

    private func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// `failed` is set when enumeration or a stat error meant the root could not be read completely.
    /// `rootUnreadable`: the top folder itself could not be listed. `leftOut`: GGUF files skipped by a chat-template filter.
    private struct ScanResult { var entries: [ModelEntry] = []; var failed = false; var rootUnreadable = false; var leftOut = 0 }

    private static func folderKey(_ folder: URL) -> String { "folder:" + folder.path }

    /// True for a link target a walk must not follow: the disk root, `/Users`, `/Volumes`, the home folder, one of its
    /// standard folders themselves, or a folder that holds the root being walked. All paths are real paths.
    static func isTooBroadToFollow(realTarget: String, realRoot: String, home: String) -> Bool {
        let standard = ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures"]
        let broad = Set(["/", "/Users", "/Volumes", home] + standard.map { home + "/" + $0 })
        if broad.contains(realTarget) { return true }
        return realRoot.hasPrefix(realTarget + "/")
    }

    /// Walks `root` and everything under it. Linked folders are followed, each real folder once per walk, real paths first and
    /// links after them in the order found (so a link that points at its own parent ends); a dangling link is skipped. `onFolder` gets each folder with its visible names,
    /// `onFile` each file (a link to a file included) by the path it was reached through.
    /// Returns (failed, rootUnreadable).
    private static func walk(root: URL, home: String, fm: FileManager, onFolder: (URL, [String]) -> Void,
                             onFile: (URL) -> Void) -> (failed: Bool, rootUnreadable: Bool) {
        guard let resolved = realpath(root.path, nil) else { return (true, true) }
        let rootReal = String(cString: resolved)
        free(resolved)
        var failed = false
        var rootUnreadable = false
        var visited: Set<String> = []
        // Linked folders wait until every real folder is done, so a link never claims a folder a real path reaches.
        var queue: [(url: URL, real: String)] = []
        func visit(_ dir: URL, real: String, isRoot: Bool) {
            guard visited.insert(real).inserted else { return }
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
                failed = true
                if isRoot { rootUnreadable = true }
                return
            }
            let shown = names.filter { !$0.hasPrefix(".") }.sorted()
            onFolder(dir, shown)
            var folders: [(URL, String)] = []
            for name in shown {
                let url = dir.appendingPathComponent(name)
                var info = Darwin.stat()
                guard Darwin.lstat(url.path, &info) == 0 else { failed = true; continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    folders.append((url, real + "/" + name))
                case S_IFLNK:
                    var target = Darwin.stat()
                    guard sysStat(url.path, &target) == 0, let resolved = realpath(url.path, nil) else { continue }
                    let path = String(cString: resolved)
                    free(resolved)
                    if target.st_mode & S_IFMT == S_IFDIR {
                        if !isTooBroadToFollow(realTarget: path, realRoot: rootReal, home: home) { queue.append((url, path)) }
                    } else { onFile(url) }
                default:
                    onFile(url)
                }
            }
            for (url, path) in folders { visit(url, real: path, isRoot: false) }
        }
        visit(root, real: rootReal, isRoot: true)
        var next = 0
        while next < queue.count {
            let item = queue[next]
            next += 1
            visit(item.url, real: item.real, isRoot: false)
        }
        return (failed, rootUnreadable)
    }

    /// `requireChatTemplate`: a GGUF whose header doesn't read, or has no chat template, is left out and counted.
    /// `findMLX`: a folder with a runnable MLX model in it is listed too.
    private func scanGGUFTree(root: URL, source: ModelSource, cache: [String: ModelEntry], fm: FileManager,
                              requireChatTemplate: Bool = false, findMLX: Bool = true,
                              id: (Location) -> String) -> ScanResult {
        var result = ScanResult()
        let prefix = root.path + "/"
        let outcome = Self.walk(root: root, home: Self.realPath(home), fm: fm, onFolder: { folder, names in
            guard findMLX, names.contains("config.json"), let mlx = MLXFolder.read(folder) else { return }
            let relative = folder.path.hasPrefix(prefix) ? String(folder.path.dropFirst(prefix.count)) : folder.lastPathComponent
            result.entries.append(ModelEntry(
                id: id(Location(relative: relative, absolute: folder.path)), displayName: folder.lastPathComponent,
                source: source, fileURL: folder, info: mlx.info,
                modifiedAt: Self.stat(folder.appendingPathComponent("config.json"))?.modified,
                unavailableReason: mlx.missingWeights, format: .mlx,
                seesWithoutProjector: mlx.vision != nil))
        }, onFile: { url in
            let name = url.lastPathComponent
            guard Self.isListableGGUF(name) else { return }
            guard let stat = Self.stat(url), !stat.isDirectory else {
                result.failed = true
                return
            }
            let relative = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : name
            let entryID = id(Location(relative: relative, absolute: url.path))
            let shards = Self.shards(of: url, firstSize: stat.size)
            var info = loadInfo(url, stat: stat, expectedSize: shards.totalSize, cached: cache[entryID])
            guard !Self.isDrafter(info, url: url) else { return }
            if requireChatTemplate {
                guard let template = info?.chatTemplate,
                      !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    result.leftOut += 1
                    return
                }
            }
            info?.fileSize = shards.totalSize
            var entry = ModelEntry(id: entryID, displayName: Self.displayName(generalName: info?.name, fileName: name), source: source,
                                   fileURL: url, info: info, modifiedAt: stat.modified,
                                   unavailableReason: shards.missing)
            attachProjector(&entry, siblingFolder: url.deletingLastPathComponent(), ollamaLayer: nil, fm: fm)
            attachMTP(&entry, siblingFolder: url.deletingLastPathComponent(), fm: fm)
            result.entries.append(entry)
        })
        result.failed = result.failed || outcome.failed
        result.rootUnreadable = outcome.rootUnreadable
        return result
    }

    private struct AddedResult {
        var entries: [ModelEntry] = []
        var leftOut = 0
        var failed = false
        var missing = false
        /// The sentence for a place that gave no model.
        var problem: String?
    }

    /// One added place: a file listed whenever its header reads, a folder scanned as a tree.
    private func scanAdded(_ location: ModelLocation, cache: [String: ModelEntry], fm: FileManager) -> AddedResult {
        var result = AddedResult()
        var info = Darwin.stat()
        guard sysStat(location.path, &info) == 0 else { result.missing = true; return result }
        let url = URL(fileURLWithPath: location.path)
        if info.st_mode & S_IFMT != S_IFDIR {
            let name = url.lastPathComponent
            let entryID = "folder:" + location.path
            guard let fileStat = Self.stat(url) else {
                result.failed = true
                result.problem = "Bismuth can\u{2019}t read this file as a GGUF model."
                return result
            }
            let shards = Self.shards(of: url, firstSize: fileStat.size)
            var gguf = loadInfo(url, stat: fileStat, expectedSize: shards.totalSize, cached: cache[entryID])
            guard !Self.isDrafter(gguf, url: url) else {
                result.problem = "This file helps another model guess. It isn\u{2019}t a chat model."
                return result
            }
            guard gguf != nil else {
                result.problem = "Bismuth can\u{2019}t read this file as a GGUF model."
                return result
            }
            gguf?.fileSize = shards.totalSize
            var entry = ModelEntry(id: entryID, displayName: Self.displayName(generalName: gguf?.name, fileName: name),
                                   source: .folder, fileURL: url, info: gguf, modifiedAt: fileStat.modified,
                                   unavailableReason: shards.missing)
            attachProjector(&entry, siblingFolder: url.deletingLastPathComponent(), ollamaLayer: nil, fm: fm)
            attachMTP(&entry, siblingFolder: url.deletingLastPathComponent(), fm: fm)
            result.entries = [entry]
            return result
        }
        let tree = scanGGUFTree(root: URL(fileURLWithPath: location.path, isDirectory: true), source: .folder, cache: cache,
                                fm: fm, requireChatTemplate: true) { "folder:\($0.absolute)" }
        result.entries = tree.entries
        result.leftOut = tree.leftOut
        result.failed = tree.failed
        guard tree.entries.isEmpty else { return result }
        if tree.failed {
            result.problem = "Bismuth couldn\u{2019}t read this folder."
        } else if let type = MLXFolder.unsupportedModelType(URL(fileURLWithPath: location.path, isDirectory: true)) {
            result.problem = "This MLX model type isn\u{2019}t supported yet: \(type)."
        } else if tree.leftOut > 0 {
            let files = tree.leftOut == 1 ? "1 other GGUF file" : "\(tree.leftOut) other GGUF files"
            result.problem = "No chat models in this folder. \(files) left out; add one directly to use it."
        } else {
            result.problem = "No models in this folder."
        }
        return result
    }

    /// `models--<org>--<repo>` directories of a Hugging Face hub cache. A repo's MLX model is listed as `hf:<org>/<repo>`;
    /// every GGUF file in its current snapshot that has a chat template as `hf:<org>/<repo>/<path in snapshot>`.
    private func scanHuggingFace(root: URL, cache: [String: ModelEntry], fm: FileManager) -> ScanResult {
        let resolved = Self.realURL(root)
        var result = ScanResult()
        guard let names = try? fm.contentsOfDirectory(atPath: resolved.path) else { result.failed = true; return result }
        for name in names.sorted() where name.hasPrefix("models--") {
            let repoDir = resolved.appendingPathComponent(name, isDirectory: true)
            let snapshots = repoDir.appendingPathComponent("snapshots", isDirectory: true)
            guard let snapshot = Self.currentSnapshot(repoDir: repoDir, snapshots: snapshots, fm: fm) else { continue }
            let rest = String(name.dropFirst("models--".count))
            let label: String, repo: String
            if let split = rest.range(of: "--") {
                repo = String(rest[split.upperBound...])
                label = "\(rest[..<split.lowerBound])/\(repo)"
            } else {
                repo = rest
                label = rest
            }
            if let mlx = MLXFolder.read(snapshot) {
                result.entries.append(ModelEntry(
                    id: "hf:" + label, displayName: repo, source: .huggingFace, fileURL: snapshot, info: mlx.info,
                    modifiedAt: Self.stat(snapshot.appendingPathComponent("config.json"))?.modified,
                    unavailableReason: mlx.missingWeights, format: .mlx,
                    seesWithoutProjector: mlx.vision != nil))
            }
            let ggufs = scanGGUFTree(root: snapshot, source: .huggingFace, cache: cache, fm: fm,
                                     requireChatTemplate: true, findMLX: false) { "hf:\(label)/\($0.relative)" }
            result.entries += ggufs.entries
            if ggufs.failed { result.failed = true }
        }
        return result
    }

    /// `snapshots/<refs/main>` when it exists, else the newest snapshot folder.
    private static func currentSnapshot(repoDir: URL, snapshots: URL, fm: FileManager) -> URL? {
        if let ref = try? String(contentsOf: repoDir.appendingPathComponent("refs/main"), encoding: .utf8) {
            let hash = ref.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = snapshots.appendingPathComponent(hash, isDirectory: true)
            var isDir: ObjCBool = false
            if !hash.isEmpty, !hash.contains("/"), fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        guard let names = try? fm.contentsOfDirectory(atPath: snapshots.path) else { return nil }
        let dated = names.compactMap { name -> (URL, Date)? in
            let url = snapshots.appendingPathComponent(name, isDirectory: true)
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                  values.isDirectory == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }
        return dated.max { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.lastPathComponent < $1.0.lastPathComponent }?.0
    }

    private struct FileStat { var size: Int64; var modified: Date; var isDirectory: Bool }

    /// Size, date and kind of the file itself. A link is measured by its target.
    private static func stat(_ url: URL) -> FileStat? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard var values = try? url.resourceValues(forKeys: keys) else { return nil }
        if values.isSymbolicLink == true {
            guard let resolved = realpath(url.path, nil) else { return nil }
            defer { free(resolved) }
            guard let target = try? URL(fileURLWithPath: String(cString: resolved)).resourceValues(forKeys: keys) else { return nil }
            values = target
        }
        guard let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return FileStat(size: Int64(size), modified: modified, isDirectory: values.isDirectory ?? false)
    }

    /// The size of the file at `url`, of its target when it is a link; 0 when it cannot be read.
    public static func fileBytes(at url: URL) -> UInt64 { stat(url).map { UInt64($0.size) } ?? 0 }

    /// The path with every link resolved; the path itself when that fails.
    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Symlink-resolved URL via realpath (URL.resolvingSymlinksInPath strips a leading /private).
    static func realURL(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    /// The architecture of a DFlash drafter: it only guesses for another model, so it is never listed as a chat model.
    private static let drafterArchitecture = "dflash"

    /// `info` is nil when the header lacks what a chat model needs; the architecture alone still says what the file is.
    private static func isDrafter(_ info: GGUFInfo?, url: URL) -> Bool {
        (info?.architecture ?? (try? GGUFReader.architecture(url: url))) == drafterArchitecture
    }

    static func isListableGGUF(_ name: String) -> Bool {
        let lower = name.lowercased()
        // mmproj files are projectors and mtp-* files are speculative-decoding heads; neither is a chat model.
        guard lower.hasSuffix(".gguf"), !lower.contains("mmproj"), !lower.hasPrefix("mtp-") else { return false }
        return isFirstShard(lower)
    }

    /// False for the second and later parts of a split file. `lower` is the lowercased file name.
    private static func isFirstShard(_ lower: String) -> Bool {
        if let range = lower.range(of: #"-(\d{5})-of-(\d{5})\.gguf$"#, options: .regularExpression) {
            let digits = lower[range].dropFirst().prefix(5)
            return Int(digits) == 1
        }
        return true
    }

    /// For a first shard `<base>-00001-of-0000N.gguf`: the summed size of all N parts and, when one is missing, "Missing part k of N".
    /// Any other file is its own single part.
    static func shards(of first: URL, firstSize: Int64) -> (totalSize: Int64, missing: String?) {
        guard let all = shardURLs(of: first, existing: false) else { return (firstSize, nil) }
        var total = firstSize
        for (index, sibling) in all.enumerated().dropFirst() {
            guard let size = stat(sibling)?.size else { return (firstSize, "Missing part \(index + 1) of \(all.count)") }
            total += size
        }
        return (total, nil)
    }

    private static func stem(_ name: String) -> String {
        (name as NSString).deletingPathExtension
    }

    /// The name a model shows. The GGUF `general.name` when it is usable: some quantizers write junk there (LM Studio's
    /// Nemotron file says "Lmstudio Community_Nn"). A name that shares no word of three or more characters with the file
    /// name (a word inside another counts) is junk; the file name without its quant suffix is shown instead. A file name
    /// with no such word (`a.gguf`) gives nothing to compare against, so the metadata name stays.
    public static func displayName(generalName: String?, fileName: String) -> String {
        let base = strippedStem(fileName)
        guard let generalName, !generalName.isEmpty else { return base }
        let fileWords = words(of: base)
        guard !fileWords.isEmpty else { return generalName }
        // A word counts as shared when one contains the other, so `qwen` (file) and `Qwen3.6` (metadata) agree.
        let shared = words(of: generalName).contains { name in fileWords.contains { name.contains($0) || $0.contains(name) } }
        return shared ? generalName : base
    }

    /// The file name without its extension, shard number and quant suffix: `NVIDIA-Nemotron-3-Nano-4B-Q4_K_M.gguf` is
    /// `NVIDIA-Nemotron-3-Nano-4B`.
    public static func strippedStem(_ fileName: String) -> String {
        var text = stem(fileName)
        let quant = #"([-_.]UD)?[-_.](?:[IT]?Q\d+(?:_[A-Z0-9]+)*|BF16|FP16|F16|F32|MXFP4)$"#
        for pattern in [#"-\d{5}-of-\d{5}$"#, quant, #"[-_.]i1$"#] {
            if let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                text.removeSubrange(range)
            }
        }
        return text.isEmpty ? stem(fileName) : text
    }

    /// Words that say nothing about which model a file is.
    private static let genericWords: Set<String> = ["instruct", "chat", "base", "model", "models", "ggml", "gguf", "unsloth",
                                                    "merged", "lmstudio", "community", "hf", "it"]

    /// The comparable words of a name: three or more characters, with a letter, not a size (`30b`, `1.5b`) or a generic word.
    private static func words(of text: String) -> Set<String> {
        let size = #"^\d+(\.\d+)?[bBmM]$"#
        return Set(text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "." }.map(String.init).filter { word in
            word.count >= 3 && word.contains(where: \.isLetter) && !genericWords.contains(word)
                && word.range(of: size, options: .regularExpression) == nil
        })
    }

    /// Cached info is reused only when both size and modification date match what is on disk now.
    private func loadInfo(_ url: URL, stat: FileStat, expectedSize: Int64? = nil, cached: ModelEntry?) -> GGUFInfo? {
        if let cachedInfo = cached?.info, cachedInfo.fileSize == (expectedSize ?? stat.size), cached?.modifiedAt == stat.modified,
           cached?.fileURL == url, cachedInfo.lazyScanVersion == Self.lazyScanVersion {
            return cachedInfo
        }
        return Self.readInfo(url)
    }

    private static func readInfo(_ url: URL) -> GGUFInfo? {
        guard var info = try? GGUFReader.read(url: url) else { return nil }
        if GGUFReader.lazyArchitectures.contains(info.architecture) {
            info.lazyBytes = (Self.shardURLs(of: url, existing: true) ?? [url]).reduce(0) {
                $0 + ((try? GGUFReader.lazyTensorBytes(url: $1, architecture: info.architecture)) ?? 0)
            }
        } else {
            info.lazyBytes = 0
        }
        do {
            info.hasMTP = try Self.builtInMTP(url, architecture: info.architecture)
            info.lazyScanVersion = Self.lazyScanVersion
        } catch {
            // Not "no MTP": without a scan version the file is read again at the next scan.
            info.hasMTP = nil
            info.lazyScanVersion = nil
        }
        return info
    }

    /// Bump when the lazy-tensor scan or what else is read into `GGUFInfo` changes; cached entries from an older one are
    /// re-read. 2: every shard is read. 3: also reads general.sampling.*. 4: also looks for a built-in MTP layer.
    static let lazyScanVersion = 4

    /// The architectures that carry MTP inside the model, and those that take it from a file beside the model. Explicit
    /// because other families drive MTP differently in llama.cpp.
    private static let builtInMTPArchitectures: Set<String> = ["qwen35", "qwen35moe"]
    private static let besideMTPArchitecture = "qwen4exp"
    private static let mtpTensorSuffix = "nextn.eh_proj.weight"

    /// Whether the model at `url` carries an MTP layer; nil, without opening the file, for other architectures. Throws when
    /// a file cannot be read and no other part has the layer.
    private static func builtInMTP(_ url: URL, architecture: String) throws -> Bool? {
        guard builtInMTPArchitectures.contains(architecture) else { return nil }
        // Some files keep the key and drop the tensors, so both are checked.
        guard let layers = try GGUFReader.integer("\(architecture).nextn_predict_layers", url: url), layers > 0 else {
            return false
        }
        return try anyShardHasMTPTensor(url)
    }

    /// Whether a part of the model at `url` (the file itself when it is not split) holds the MTP tensor.
    private static func anyShardHasMTPTensor(_ url: URL) throws -> Bool {
        var failure: (any Error)?
        for shard in shardURLs(of: url, existing: true) ?? [url] {
            do {
                if try GGUFReader.hasTensor(suffix: mtpTensorSuffix, url: shard) { return true }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return false
    }

    private func attachMTP(_ entry: inout ModelEntry, siblingFolder: URL?, fm: FileManager) {
        entry.mtp = Self.mtpSource(entry.info, model: entry.fileURL, siblingFolder: siblingFolder, fm: fm)
    }

    private static func mtpSource(_ info: GGUFInfo?, model: URL, siblingFolder: URL?, fm: FileManager) -> MTPSource? {
        if info?.hasMTP == true { return .builtIn }
        guard info?.architecture == besideMTPArchitecture, let folder = siblingFolder else { return nil }
        return siblingMTP(of: model, in: folder, fm: fm)
    }

    /// What a scan would find about the GGUF model at `url` alone, for the bench: its metadata, its MTP layer and a
    /// projector beside it. Nil when the file cannot be read.
    public static func inspect(modelAt url: URL) -> ModelEntry? {
        let fm = FileManager.default
        guard let found = stat(url), var info = readInfo(url) else { return nil }
        info.fileSize = shards(of: url, firstSize: found.size).totalSize
        let folder = url.deletingLastPathComponent()
        return ModelEntry(id: folderKey(url), displayName: url.lastPathComponent, source: .folder, fileURL: url, info: info,
                          projectorURL: siblingProjector(in: folder, fm: fm),
                          mtp: mtpSource(info, model: url, siblingFolder: folder, fm: fm))
    }

    /// The smallest `mtp-*.gguf` in `folder` that is named for `model` and really holds an MTP layer for it. Only files
    /// with a matching name are opened, smallest first. A split one is named by its first part, needs every part and
    /// counts them all.
    private static func siblingMTP(of model: URL, in folder: URL, fm: FileManager) -> MTPSource? {
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let base = mtpBaseName(model.lastPathComponent)
        let candidates = names.compactMap { name -> (url: URL, size: Int64)? in
            let lower = name.lowercased()
            guard lower.hasPrefix("mtp-"), lower.hasSuffix(".gguf"), isFirstShard(lower), mtpBaseName(name) == base else {
                return nil
            }
            let url = folder.appendingPathComponent(name)
            guard let first = stat(url) else { return nil }
            let shards = shards(of: url, firstSize: first.size)
            return shards.missing == nil ? (url, shards.totalSize) : nil
        }
        let found = candidates.sorted { ($0.size, $0.url.lastPathComponent) < ($1.size, $1.url.lastPathComponent) }.first {
            (try? GGUFReader.architecture(url: $0.url)) == besideMTPArchitecture
                && (try? anyShardHasMTPTensor($0.url)) == true
        }
        return found.map { .file($0.url, bytes: UInt64($0.size)) }
    }

    /// The model a GGUF file name belongs to, for pairing an `mtp-` file with its model: lowercased, without `.gguf`, a
    /// leading `mtp-`, the shard number and the quantization.
    static func mtpBaseName(_ fileName: String) -> String {
        let name = strippedStem(fileName).lowercased()
        return name.hasPrefix("mtp-") ? String(name.dropFirst("mtp-".count)) : name
    }

    /// For a first shard `<base>-00001-of-0000N.gguf`: all N shard URLs, `first` first (only those that exist when
    /// `existing`); nil for any other file. The one place the shard naming lives.
    static func shardURLs(of first: URL, existing: Bool) -> [URL]? {
        let name = first.lastPathComponent
        // Matched on the original string (lowercasing can change a name's length, so indices must not cross strings).
        guard let range = name.range(of: #"-00001-of-(\d{5})\.gguf$"#, options: [.regularExpression, .caseInsensitive]),
              let count = Int(name[range].dropLast(5).suffix(5)), count > 1 else { return nil }
        let base = String(name[..<range.lowerBound])
        let folder = first.deletingLastPathComponent()
        let siblings = (2...count).map { folder.appendingPathComponent(String(format: "%@-%05d-of-%05d.gguf", base, $0, count)) }
        return [first] + (existing ? siblings.filter { FileManager.default.fileExists(atPath: $0.path) } : siblings)
    }

    /// Finds the projector: an `mmproj*.gguf` beside the model, else an Ollama projector layer, else the index.
    /// A model without one that Bismuth knows how to fetch a projector for gets `knownVisionModel`.
    private func attachProjector(_ entry: inout ModelEntry, siblingFolder: URL?, ollamaLayer: URL?, fm: FileManager) {
        if let folder = siblingFolder, let sibling = Self.siblingProjector(in: folder, fm: fm) {
            entry.projectorURL = sibling
        } else if let layer = ollamaLayer, fm.fileExists(atPath: layer.path) {
            entry.projectorURL = layer
        } else if let downloaded = projectorIndex?.projector(for: entry) {
            entry.projectorURL = downloaded
        }
        entry.knownVisionModel = entry.projectorURL == nil ? KnownProjector.matching(entry.info) : nil
    }

    /// The `mmproj*.gguf` files in `folder`: F16 first, then BF16, then the largest.
    static func siblingProjector(in folder: URL, fm: FileManager) -> URL? {
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let candidates = names.filter {
            let lower = $0.lowercased()
            return lower.hasPrefix("mmproj") && lower.hasSuffix(".gguf")
        }.map { folder.appendingPathComponent($0) }
        func rank(_ url: URL) -> Int {
            let lower = url.lastPathComponent.lowercased()
            if lower.range(of: #"(?<![a-z0-9])f16(?![a-z0-9])"#, options: .regularExpression) != nil { return 0 }
            if lower.range(of: #"(?<![a-z0-9])bf16(?![a-z0-9])"#, options: .regularExpression) != nil { return 1 }
            return 2
        }
        return candidates.min { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            let (sa, sb) = (Self.stat(a)?.size ?? 0, Self.stat(b)?.size ?? 0)
            return sa != sb ? sa > sb : a.lastPathComponent < b.lastPathComponent
        }
    }

    private struct Manifest: Decodable {
        struct Layer: Decodable { var mediaType: String; var digest: String }
        var layers: [Layer]?
    }

    private func scanOllama(root: URL, cache: [String: ModelEntry], fm: FileManager) -> ScanResult {
        let resolved = Self.realURL(root)
        let manifests = resolved.appendingPathComponent("manifests", isDirectory: true)
        var result = ScanResult()
        guard isDirectory(manifests, fm) else { return result }
        let prefix = manifests.path + "/"
        let outcome = Self.walk(root: manifests, home: Self.realPath(home), fm: fm, onFolder: { _, _ in }, onFile: { url in
            guard url.path.hasPrefix(prefix) else { return }
            let relative = String(url.path.dropFirst(prefix.count))
            // <host>/<namespace>/<name>/<tag>
            let parts = relative.split(separator: "/").map(String.init)
            guard parts.count == 4,
                  let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  let layer = manifest.layers?.first(where: { $0.mediaType == "application/vnd.ollama.image.model" })
            else { return }
            let projectorLayer = manifest.layers?.first(where: { $0.mediaType == "application/vnd.ollama.image.projector" })
            let blob = resolved.appendingPathComponent("blobs/" + layer.digest.replacingOccurrences(of: ":", with: "-"))
            guard fm.fileExists(atPath: blob.path) else { return }
            guard let stat = Self.stat(blob) else {
                result.failed = true
                return
            }
            let namespace = parts[1], name = parts[2], tag = parts[3]
            let label = namespace == "library" ? "\(name):\(tag)" : "\(namespace)/\(name):\(tag)"
            let entryID = "ollama:\(label)"
            let info = loadInfo(blob, stat: stat, cached: cache[entryID])
            guard !Self.isDrafter(info, url: blob) else { return }
            var entry = ModelEntry(id: entryID, displayName: label, source: .ollama, fileURL: blob, info: info,
                                   modifiedAt: stat.modified)
            let projectorBlob = projectorLayer.map {
                resolved.appendingPathComponent("blobs/" + $0.digest.replacingOccurrences(of: ":", with: "-"))
            }
            attachProjector(&entry, siblingFolder: nil, ollamaLayer: projectorBlob, fm: fm)
            attachMTP(&entry, siblingFolder: nil, fm: fm)
            result.entries.append(entry)
        })
        result.failed = result.failed || outcome.failed
        return result
    }

    // MARK: - Cache

    /// A cached entry is kept (offline) only while its whole root is unreachable.
    private func isUnreachable(_ entry: ModelEntry, _ fm: FileManager) -> Bool {
        switch entry.source {
        case .lmStudio: return roots.lmStudio.map { !isDirectory($0, fm) } ?? false
        case .hermes: return roots.hermes.map { !isDirectory($0, fm) } ?? false
        case .ollama: return roots.ollama.map { !isDirectory($0, fm) } ?? false
        case .huggingFace: return roots.huggingFace.map { !isDirectory($0, fm) } ?? false
        case .folder:
            return roots.extraFolders.contains { folder in
                let base = Self.realURL(folder).path + "/"
                return (entry.fileURL.path.hasPrefix(base) || entry.fileURL.path.hasPrefix(folder.path + "/"))
                    && !isDirectory(folder, fm)
            }
        }
    }

    /// True when the entry belongs to a root whose scan did not complete (it stays listed, offline).
    private func isInFailedRoot(_ entry: ModelEntry, _ failed: Set<String>) -> Bool {
        switch entry.source {
        case .lmStudio: return failed.contains("lmStudio")
        case .hermes: return failed.contains("hermes")
        case .ollama: return failed.contains("ollama")
        case .huggingFace: return failed.contains("huggingFace")
        case .folder:
            return roots.extraFolders.contains { folder in
                failed.contains(Self.folderKey(folder))
                    && (entry.fileURL.path.hasPrefix(Self.realURL(folder).path + "/")
                        || entry.fileURL.path.hasPrefix(folder.path + "/"))
            }
        }
    }

    private func loadCache() -> [ModelEntry] {
        guard let data = try? Data(contentsOf: cacheFile) else { return [] }
        return (try? JSONDecoder().decode([ModelEntry].self, from: data)) ?? []
    }

    private func saveCache(_ entries: [ModelEntry], _ fm: FileManager) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? fm.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheFile, options: .atomic)
    }
}
