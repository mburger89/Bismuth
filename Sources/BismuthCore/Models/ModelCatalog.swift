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

/// Discovers GGUF models in the configured roots and remembers them, so models on an unmounted
/// drive stay listed (offline).
public struct ModelCatalog: Sendable {
    private let roots: ModelRoots
    private let cacheFile: URL
    private let projectorIndex: ProjectorIndex?

    public init(roots: ModelRoots, cacheFile: URL, projectorIndex: ProjectorIndex? = nil,
                fileManager: FileManager = .default) {
        self.roots = roots
        self.cacheFile = cacheFile
        self.projectorIndex = projectorIndex
    }

    /// The folders a scan looks in, in order.
    public var searchedFolders: [URL] {
        [roots.lmStudio, roots.hermes, roots.ollama, roots.huggingFace].compactMap { $0 } + roots.extraFolders
    }

    public func scan() -> [ModelEntry] {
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
            collect("lmStudio", scanGGUFTree(root: root, source: .lmStudio, cache: cachedByID, fm: fm) { "lmStudio:\($0.relative)" })
        }
        if let root = roots.hermes, isDirectory(root, fm) {
            collect("hermes", scanGGUFTree(root: root, source: .hermes, cache: cachedByID, fm: fm) { "hermes:\($0.relative)" })
        }
        for folder in roots.extraFolders where isDirectory(folder, fm) {
            collect(Self.folderKey(folder),
                    scanGGUFTree(root: folder, source: .folder, cache: cachedByID, fm: fm) { "folder:\($0.absolute)" })
        }
        if let root = roots.ollama, isDirectory(root, fm) {
            collect("ollama", scanOllama(root: root, cache: cachedByID, fm: fm))
        }
        if let root = roots.huggingFace, isDirectory(root, fm) {
            collect("huggingFace", scanHuggingFace(root: root, fm: fm))
        }

        var byID: [String: ModelEntry] = [:]
        for entry in fresh { byID[entry.id] = entry }
        for var old in cached where byID[old.id] == nil && (isUnreachable(old, fm) || isInFailedRoot(old, failedRoots)) {
            old.isOffline = true
            byID[old.id] = old
        }
        let result = byID.values.sorted {
            let order = $0.displayName.caseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        saveCache(result, fm)
        return result
    }

    // MARK: - Scanning

    private struct Location { var relative: String; var absolute: String }

    private func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// `failed` is set when enumeration or a stat error meant the root could not be read completely.
    private struct ScanResult { var entries: [ModelEntry] = []; var failed = false }

    private static func folderKey(_ folder: URL) -> String { "folder:" + folder.path }

    private func scanGGUFTree(root: URL, source: ModelSource, cache: [String: ModelEntry], fm: FileManager,
                              id: (Location) -> String) -> ScanResult {
        let resolved = Self.realURL(root)
        var result = ScanResult()
        var enumerationFailed = false
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = fm.enumerator(at: resolved, includingPropertiesForKeys: keys, options: [],
                                         errorHandler: { _, _ in enumerationFailed = true; return true })
        else { result.failed = true; return result }
        let prefix = resolved.path + "/"
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if name.hasPrefix(".") {
                walker.skipDescendants()
                continue
            }
            if name == "config.json" {
                let folder = url.deletingLastPathComponent()
                if let mlx = MLXFolder.read(folder) {
                    let relative = folder.path.hasPrefix(prefix) ? String(folder.path.dropFirst(prefix.count)) : folder.lastPathComponent
                    result.entries.append(ModelEntry(
                        id: id(Location(relative: relative, absolute: folder.path)), displayName: folder.lastPathComponent,
                        source: source, fileURL: folder, info: mlx.info, modifiedAt: Self.stat(url)?.modified,
                        unavailableReason: mlx.missingWeights, format: .mlx))
                }
                continue
            }
            guard Self.isListableGGUF(name) else { continue }
            guard let stat = Self.stat(url), !stat.isDirectory else {
                result.failed = true
                continue
            }
            let relative = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : name
            let entryID = id(Location(relative: relative, absolute: url.path))
            let shards = Self.shards(of: url, firstSize: stat.size)
            var info = loadInfo(url, stat: stat, expectedSize: shards.totalSize, cached: cache[entryID])
            info?.fileSize = shards.totalSize
            var entry = ModelEntry(id: entryID, displayName: Self.displayName(generalName: info?.name, fileName: name), source: source,
                                   fileURL: url, info: info, modifiedAt: stat.modified,
                                   unavailableReason: shards.missing)
            attachProjector(&entry, siblingFolder: url.deletingLastPathComponent(), ollamaLayer: nil, fm: fm)
            result.entries.append(entry)
        }
        result.failed = result.failed || enumerationFailed
        return result
    }

    /// `models--<org>--<repo>` directories of a Hugging Face hub cache; only MLX repos are listed.
    private func scanHuggingFace(root: URL, fm: FileManager) -> ScanResult {
        let resolved = Self.realURL(root)
        var result = ScanResult()
        guard let names = try? fm.contentsOfDirectory(atPath: resolved.path) else { result.failed = true; return result }
        for name in names.sorted() where name.hasPrefix("models--") {
            let repoDir = resolved.appendingPathComponent(name, isDirectory: true)
            let snapshots = repoDir.appendingPathComponent("snapshots", isDirectory: true)
            guard let snapshot = Self.currentSnapshot(repoDir: repoDir, snapshots: snapshots, fm: fm),
                  let mlx = MLXFolder.read(snapshot) else { continue }
            let rest = String(name.dropFirst("models--".count))
            let label: String, repo: String
            if let split = rest.range(of: "--") {
                repo = String(rest[split.upperBound...])
                label = "\(rest[..<split.lowerBound])/\(repo)"
            } else {
                repo = rest
                label = rest
            }
            result.entries.append(ModelEntry(
                id: "hf:" + label, displayName: repo, source: .huggingFace, fileURL: snapshot, info: mlx.info,
                modifiedAt: Self.stat(snapshot.appendingPathComponent("config.json"))?.modified,
                unavailableReason: mlx.missingWeights, format: .mlx))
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

    private static func stat(_ url: URL) -> FileStat? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return FileStat(size: Int64(size), modified: modified, isDirectory: values.isDirectory ?? false)
    }

    /// Symlink-resolved URL via realpath (URL.resolvingSymlinksInPath strips a leading /private).
    static func realURL(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func isListableGGUF(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard lower.hasSuffix(".gguf"), !lower.contains("mmproj") else { return false }
        // Split models: only the first shard is listed.
        if let range = lower.range(of: #"-(\d{5})-of-(\d{5})\.gguf$"#, options: .regularExpression) {
            let digits = lower[range].dropFirst().prefix(5)
            return Int(digits) == 1
        }
        return true
    }

    /// For a first shard `<base>-00001-of-0000N.gguf`: the summed size of all N parts and, when one is missing, "Missing part k of N".
    /// Any other file is its own single part.
    static func shards(of first: URL, firstSize: Int64) -> (totalSize: Int64, missing: String?) {
        let name = first.lastPathComponent
        // Matched on the original string (lowercasing can change a name's length, so indices must not cross strings).
        guard let range = name.range(of: #"-00001-of-(\d{5})\.gguf$"#, options: [.regularExpression, .caseInsensitive]),
              let count = Int(name[range].dropLast(5).suffix(5)), count > 1 else { return (firstSize, nil) }
        let base = name[..<range.lowerBound]
        var total = firstSize
        for part in 2...count {
            let sibling = first.deletingLastPathComponent()
                .appendingPathComponent(String(format: "%@-%05d-of-%05d.gguf", String(base), part, count))
            guard let size = stat(sibling)?.size else { return (firstSize, "Missing part \(part) of \(count)") }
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
           cached?.fileURL == url {
            return cachedInfo
        }
        return try? GGUFReader.read(url: url)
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
        var enumerationFailed = false
        guard let walker = fm.enumerator(at: manifests, includingPropertiesForKeys: [.isRegularFileKey], options: [],
                                         errorHandler: { _, _ in enumerationFailed = true; return true })
        else { result.failed = true; return result }
        let prefix = manifests.path + "/"
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  !url.lastPathComponent.hasPrefix("."), url.path.hasPrefix(prefix) else { continue }
            let relative = String(url.path.dropFirst(prefix.count))
            // <host>/<namespace>/<name>/<tag>
            let parts = relative.split(separator: "/").map(String.init)
            guard parts.count == 4,
                  let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  let layer = manifest.layers?.first(where: { $0.mediaType == "application/vnd.ollama.image.model" })
            else { continue }
            let projectorLayer = manifest.layers?.first(where: { $0.mediaType == "application/vnd.ollama.image.projector" })
            let blob = resolved.appendingPathComponent("blobs/" + layer.digest.replacingOccurrences(of: ":", with: "-"))
            guard fm.fileExists(atPath: blob.path) else { continue }
            guard let stat = Self.stat(blob) else {
                result.failed = true
                continue
            }
            let namespace = parts[1], name = parts[2], tag = parts[3]
            let label = namespace == "library" ? "\(name):\(tag)" : "\(namespace)/\(name):\(tag)"
            let entryID = "ollama:\(label)"
            var entry = ModelEntry(id: entryID, displayName: label, source: .ollama, fileURL: blob,
                                   info: loadInfo(blob, stat: stat, cached: cache[entryID]),
                                   modifiedAt: stat.modified)
            let projectorBlob = projectorLayer.map {
                resolved.appendingPathComponent("blobs/" + $0.digest.replacingOccurrences(of: ":", with: "-"))
            }
            attachProjector(&entry, siblingFolder: nil, ollamaLayer: projectorBlob, fm: fm)
            result.entries.append(entry)
        }
        result.failed = result.failed || enumerationFailed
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
