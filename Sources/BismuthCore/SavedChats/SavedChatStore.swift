import CryptoKit
import Foundation

public struct SavedPoint: Codable, Sendable {
    public var itemsHash: String
    public var positions: Int
    /// The hashes of the whole pieces before the point, in order.
    public var pieces: [String]
    /// `SeqState.Layout`, encoded by the engine.
    public var layout: Data
    public var drafterState: [Float]

    public init(itemsHash: String, positions: Int, pieces: [String], layout: Data, drafterState: [Float]) {
        self.itemsHash = itemsHash
        self.positions = positions
        self.pieces = pieces
        self.layout = layout
        self.drafterState = drafterState
    }
}

/// What one save writes. `cut` is asked only for pieces that are not on disk yet.
public struct PendingSave: Sendable {
    public var point: SavedPoint
    /// The positions of each of `point.pieces`: what `cut` is asked for.
    public var ranges: [Range<Int>]
    /// Positions after the last whole piece, and the unsplittable part.
    public var tail: Data, fixed: Data
    /// The drafter's own tail, or its whole cache when it is windowed.
    public var drafterTail: Data?
    /// Whether `cut` gives the drafter's rows too, so that a piece on disk without them is written again.
    public var hasDrafterRows: Bool
    /// Must not call the store: a piece that vanished during the save is cut again while the folder is locked.
    public var cut: @Sendable (Range<Int>) throws -> (model: Data, drafter: Data?)

    public init(point: SavedPoint, ranges: [Range<Int>], tail: Data, fixed: Data, drafterTail: Data?,
                hasDrafterRows: Bool = false, cut: @escaping @Sendable (Range<Int>) throws -> (model: Data, drafter: Data?)) {
        self.point = point
        self.ranges = ranges
        self.tail = tail
        self.fixed = fixed
        self.drafterTail = drafterTail
        self.hasDrafterRows = hasDrafterRows
        self.cut = cut
    }
}

/// A save read back. Its `Data` is mapped from the files, not copied.
public struct FoundSave: Sendable {
    public var point: SavedPoint
    public var pieces: [(model: Data, drafter: Data?)]
    public var tail: Data, fixed: Data
    public var drafterTail: Data?
    public var isStart: Bool
    /// Where it was read from, for `discard`: its key's folder, and its index and point (none for a run of pieces).
    var origin: (folder: URL, index: URL?, point: String)
}

/// The saves on disk. The app and the helper both change the folder, so every change holds its `lock` file. A save writes its
/// big files without it and takes them in at the end: it is refused then if its chat was deleted or the folder cleared.
///
/// `<key>/` holds `<hash>.piece`, `<hash>.point`, one `<chat>.chat` or `<items hash>.start` index for each save, and `layout`
/// for models with no fixed part. A piece or point that no index lists is removed. `forgotten/<chat>` marks deleted chats,
/// `cleared-<id>` changes with every clear, and savers hold `saving` shared, so that nothing of theirs is swept as stray.
public final class SavedChatStore: Sendable {
    public enum Refusal: Error, Equatable { case forgotten, cleared, diskFull, tooLarge }
    /// Where a test may look at the folder in the middle of a save.
    enum Stage: Sendable { case piecesWritten, pointWritten, damaged }

    static let formatVersion: UInt32 = 1
    private static let minimumFreeDisk: Int64 = 10_000_000_000
    private static let startsPerKey = 4
    private static let tombstoneAge: TimeInterval = 86_400
    /// Set while the folder's lock is held, so that what is reached from inside does not wait for it again.
    @TaskLocal private static var holdsLock = false
    private static let magic = Data("BMSC".utf8)
    /// Magic, format version, payload length, SHA-256 of the payload.
    private static let headerSize = 48
    /// Files of a save read and checked at once. More gains nothing: the point alone takes as long as the pieces beside it.
    private static let readsAtOnce = 4

    /// What an index file holds.
    private struct Index: Codable {
        var used: Date
        var itemsHash: String
        var positions: Int
        var pieces: [String]
        var point: String
    }

    private struct Entry {
        var url: URL
        var index: Index
        var isStart: Bool { url.pathExtension == "start" }
    }

    private let folder: URL
    private let limitBytes: Int64
    private let freeDisk: @Sendable () -> Int64
    private let now: @Sendable () -> Date
    private let onStage: (@Sendable (Stage) -> Void)?

    public convenience init(folder: URL, limitBytes: Int64, freeDisk: @escaping @Sendable () -> Int64) {
        self.init(folder: folder, limitBytes: limitBytes, freeDisk: freeDisk, now: { Date() })
    }

    init(folder: URL, limitBytes: Int64, freeDisk: @escaping @Sendable () -> Int64, now: @escaping @Sendable () -> Date,
         onStage: (@Sendable (Stage) -> Void)? = nil) {
        self.folder = folder
        self.limitBytes = limitBytes
        self.freeDisk = freeDisk
        self.now = now
        self.onStage = onStage
    }

    // MARK: - Saving

    /// Writes the missing pieces, then the point, then the index. `chat` nil saves a start.
    public func save(_ save: PendingSave, chat: UUID?, key: SaveKey) throws {
        precondition(save.ranges.count == save.point.pieces.count, "one range for each piece")
        let keyFolder = folder.appendingPathComponent(key.name, isDirectory: true)
        let pieceURLs = save.point.pieces.map { keyFolder.appendingPathComponent("\($0).piece") }

        var saving: Int32 = -1
        defer { if saving >= 0 { close(saving) } }
        let cleared = try locked {
            if isForgotten(chat) { throw Refusal.forgotten }
            guard freeDisk() >= Self.minimumFreeDisk else { throw Refusal.diskFull }
            try makeFolder(keyFolder)
            saving = try openLock("saving", LOCK_SH)
            // There from the start, so that a clear only has to rename it, which works on a full disk.
            if clearMark() == nil { markCleared() }
            return clearMark()
        }

        var written: [URL] = []
        var temporary: URL?
        do {
            // The half of the limit is checked against what is known before anything is written, then as pieces arrive.
            var size = Int64(save.tail.count + save.fixed.count + (save.drafterTail?.count ?? 0))
            var missing: [Int] = []
            for (i, url) in pieceURLs.enumerated() {
                if let bytes = pieceSize(url, drafter: save.hasDrafterRows) { size += bytes } else { missing.append(i) }
            }
            func checkSize(_ size: Int64) throws {
                if size > limitBytes / 2 { throw Refusal.tooLarge }
            }
            try checkSize(size)
            for i in missing {
                let piece = try cutPiece(save, i)
                try writePiece(piece.parts, to: pieceURLs[i])
                written.append(pieceURLs[i])
                size += piece.bytes
                try checkSize(size)
            }
            onStage?(.piecesWritten)

            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let point = try writeTemporary(Self.sections([try encoder.encode(save.point), save.tail, save.fixed, save.drafterTail]),
                                           in: keyFolder)
            temporary = point.url
            onStage?(.pointWritten)

            try locked {
                if isForgotten(chat) { throw Refusal.forgotten }
                if clearMark() != cleared { throw Refusal.cleared }
                // Another process may have removed a piece that was there, or swept one of ours.
                for (i, url) in pieceURLs.enumerated() where pieceSize(url, drafter: save.hasDrafterRows) == nil {
                    try writePiece(cutPiece(save, i).parts, to: url)
                    written.append(url)
                }
                let pointURL = keyFolder.appendingPathComponent("\(point.hash).point")
                try move(point.url, to: pointURL)
                temporary = nil
                written.append(pointURL)
                if save.fixed.isEmpty {
                    try write([save.point.layout], to: keyFolder.appendingPathComponent("layout"))
                }
                let name = chat.map { "\($0.uuidString).chat" } ?? "\(save.point.itemsHash).start"
                let indexURL = keyFolder.appendingPathComponent(name)
                let old = readIndex(indexURL)
                try writeIndex(Index(used: now(), itemsHash: save.point.itemsHash, positions: save.point.positions,
                                     pieces: save.point.pieces, point: point.hash), to: indexURL)
                written = []
                if let old { removeUnlisted(by: old, in: keyFolder) }
                if chat == nil {
                    let starts = entries(in: keyFolder).filter(\.isStart).sorted { $0.index.used > $1.index.used }
                    for start in starts.dropFirst(Self.startsPerKey) { remove(start) }
                }
                close(saving)
                saving = -1
                sweepStrays()
                evict(keeping: indexURL)
            }
        } catch {
            _ = try? locked {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                let listed = Set(entries(in: keyFolder).flatMap { Self.files($0.index) })
                for url in written where !listed.contains(url.lastPathComponent) { try? FileManager.default.removeItem(at: url) }
                if saving >= 0 {
                    close(saving)
                    saving = -1
                }
                sweepStrays()
            }
            throw error
        }
    }

    private func cutPiece(_ save: PendingSave, _ i: Int) throws -> (parts: [Data], bytes: Int64) {
        let (model, drafter) = try save.cut(save.ranges[i])
        let parts = Self.sections([model, drafter])
        return (parts, Int64(parts.reduce(Self.headerSize) { $0 + $1.count }))
    }

    private func writePiece(_ parts: [Data], to url: URL) throws {
        // A clear may have taken the folder.
        try makeFolder(url.deletingLastPathComponent())
        try write(parts, to: url)
    }

    // MARK: - Finding

    /// Whether a start of the items with this hash (`PieceHash.prefix`) is there, without reading it. With `drafter` it has to
    /// hold the drafter's part, and with `rows` its pieces the drafter's rows.
    public func hasStart(_ itemsHash: String, key: SaveKey, drafter: Bool = false, rows: Bool = false) -> Bool {
        let keyFolder = folder.appendingPathComponent(key.name, isDirectory: true)
        let url = keyFolder.appendingPathComponent("\(itemsHash).start")
        guard drafter else { return FileManager.default.fileExists(atPath: url.path) }
        guard let index = readIndex(url), hasSection(keyFolder.appendingPathComponent("\(index.point).point"), 3) else {
            return false
        }
        return !rows || index.pieces.allSatisfy { hasSection(keyFolder.appendingPathComponent("\($0).piece"), 1) }
    }

    /// Whether the chat's own save for this key is listed.
    public func hasSave(chat: UUID, key: SaveKey) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(key.name)/\(chat.uuidString).chat").path)
    }

    /// The longest usable save for `items`: the chat's own point, else a start, else (no fixed part, and only for a chat)
    /// the longest run of pieces. One known to be under `atLeast` positions is not read.
    public func find(_ items: [SavedItem], chat: UUID?, key: SaveKey, atLeast: Int = 0) -> FoundSave? {
        let keyFolder = folder.appendingPathComponent(key.name, isDirectory: true)
        func matches(_ entry: Entry) -> Bool {
            PieceHash.prefix(items, positions: entry.index.positions) == entry.index.itemsHash
        }
        var candidates: [Entry] = []
        if let chat, let index = readIndex(keyFolder.appendingPathComponent("\(chat.uuidString).chat")) {
            candidates.append(Entry(url: keyFolder.appendingPathComponent("\(chat.uuidString).chat"), index: index))
        }
        candidates += entries(in: keyFolder).filter(\.isStart)
        // Longest first; of two as long, the chat's own.
        candidates = candidates.filter { $0.index.positions >= atLeast && matches($0) }.enumerated()
            .sorted { ($1.element.index.positions, $0.offset) < ($0.element.index.positions, $1.offset) }.map(\.element)

        // A run of pieces brings no drafter state, so it has to be longer than a point to be preferred.
        let layoutURL = keyFolder.appendingPathComponent("layout")
        var run: [(hash: String, positions: Range<Int>)] = []
        // Some chat's pieces, so never for a request without one.
        if chat != nil, FileManager.default.fileExists(atPath: layoutURL.path) {
            run = Array(PieceHash.pieces(items, key: key)
                .prefix { validSize(keyFolder.appendingPathComponent("\($0.hash).piece")) != nil })
        }

        if (run.last?.positions.upperBound ?? 0) < atLeast { run = [] }
        let expected = run.last?.positions.upperBound ?? 0
        for entry in candidates where entry.index.positions >= expected {
            if let found = load(entry, in: keyFolder) { return found }
        }
        let restored = loadRun(run, items: items, in: keyFolder)
        // A damaged piece may have cut the run short of a point passed over above.
        let reached = restored?.point.positions ?? 0
        for entry in candidates where entry.index.positions < expected && entry.index.positions >= reached {
            if let found = load(entry, in: keyFolder) { return found }
        }
        guard let restored else { return nil }
        // The asking chat's own save if it has any of these pieces, else a start that has.
        let hashes = Set(restored.point.pieces)
        markUsed {
            let own = chat.flatMap { chat -> Entry? in
                let url = keyFolder.appendingPathComponent("\(chat.uuidString).chat")
                return readIndex(url).map { Entry(url: url, index: $0) }
            }
            return ([own].compactMap { $0 } + entries(in: keyFolder).filter(\.isStart))
                .first { !hashes.isDisjoint(with: $0.index.pieces) }
        }
        return restored
    }

    /// Counts a restore as use, so that eviction takes others first. `entry` is read with the folder locked: the save may
    /// have been replaced or deleted since it was chosen.
    private func markUsed(_ entry: () -> Entry?) {
        _ = try? locked {
            if var entry = entry() {
                entry.index.used = now()
                try? writeIndex(entry.index, to: entry.url)
            }
            sweepStrays()
        }
    }

    private func load(_ entry: Entry, in keyFolder: URL) -> FoundSave? {
        // The point first: it is the largest. The index names the same pieces as the point does, so all can start at once.
        let point = keyFolder.appendingPathComponent("\(entry.index.point).point")
        let read = readSideBySide([(point, 4)] + entry.index.pieces.map { (keyFolder.appendingPathComponent("\($0).piece"), 2) })
        guard let parts = read[0], let head = parts[0], let tail = parts[1], let fixed = parts[2],
              let point = try? PropertyListDecoder().decode(SavedPoint.self, from: head),
              point.pieces == entry.index.pieces else { return nil }
        var pieces: [(model: Data, drafter: Data?)] = []
        for piece in read.dropFirst() {
            guard let piece, let model = piece[0] else { return nil }
            pieces.append((model, piece[1]))
        }
        markUsed {
            readIndex(entry.url).flatMap { $0.point == entry.index.point ? Entry(url: entry.url, index: $0) : nil }
        }
        return FoundSave(point: point, pieces: pieces, tail: tail, fixed: fixed, drafterTail: parts[3], isStart: entry.isStart,
                         origin: (keyFolder, entry.url, entry.index.point))
    }

    private func loadRun(_ run: [(hash: String, positions: Range<Int>)], items: [SavedItem], in keyFolder: URL) -> FoundSave? {
        guard !run.isEmpty, let layout = read(keyFolder.appendingPathComponent("layout")) else { return nil }
        var pieces: [(model: Data, drafter: Data?)] = []
        for parts in readSideBySide(run.map { (keyFolder.appendingPathComponent("\($0.hash).piece"), 2) }) {
            guard let parts, let model = parts[0] else { break }
            pieces.append((model, parts[1]))
        }
        guard !pieces.isEmpty else { return nil }
        let positions = run[pieces.count - 1].positions.upperBound
        guard let itemsHash = PieceHash.prefix(items, positions: positions) else { return nil }
        let point = SavedPoint(itemsHash: itemsHash, positions: positions, pieces: run.prefix(pieces.count).map(\.hash),
                               layout: layout, drafterState: [])
        return FoundSave(point: point, pieces: pieces, tail: Data(), fixed: Data(), drafterTail: nil, isStart: false,
                         origin: (keyFolder, nil, ""))
    }

    // MARK: - Deleting

    /// Removes the chat's saves of every key, and refuses the ones still being written.
    public func delete(chat: UUID) {
        _ = try? locked {
            // On a full disk the mark may only fit once the files are gone; the removal never waits for it.
            let marked = markForgotten(chat)
            for keyFolder in keyFolders() {
                let url = keyFolder.appendingPathComponent("\(chat.uuidString).chat")
                if let index = readIndex(url) {
                    remove(Entry(url: url, index: index))
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            sweepStrays()
            if !marked { markForgotten(chat) }
        }
    }

    /// Removes a save that was read and can't be put back, with the files no other save lists; one that has replaced it
    /// meanwhile stays. A run of pieces has no index, so its pieces and the layout go, and the next save writes them anew.
    public func discard(_ found: FoundSave) {
        _ = try? locked {
            let origin = found.origin
            if let url = origin.index {
                if let index = readIndex(url), index.point == origin.point { remove(Entry(url: url, index: index)) }
            } else {
                for name in found.point.pieces.map({ "\($0).piece" }) + ["layout"] {
                    try? FileManager.default.removeItem(at: origin.folder.appendingPathComponent(name))
                }
            }
            sweepStrays()
        }
    }

    /// Removes what writes cut short have left. With `chats`, also the saves of every other chat that were last used before
    /// `usedBefore`, so that one made since the list was read stays. Starts stay.
    public func sweep(keeping chats: Set<UUID>? = nil, usedBefore: Date = .distantPast) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        _ = try? locked {
            if let chats {
                for entry in keyFolders().flatMap({ entries(in: $0) }) where !entry.isStart && entry.index.used < usedBefore {
                    let chat = UUID(uuidString: entry.url.deletingPathExtension().lastPathComponent)
                    if let chat, !chats.contains(chat) { remove(entry) }
                }
            }
            sweepStrays()
        }
    }

    public func clear() {
        _ = try? locked {
            let marked = markCleared()
            for keyFolder in keyFolders() { try? FileManager.default.removeItem(at: keyFolder) }
            if !marked { markCleared() }
        }
    }

    public func bytesUsed() -> Int64 {
        keyFolders().reduce(0) { $0 + bytes(of: names($1), in: $1) }
    }

    private func bytes(of names: some Sequence<String>, in keyFolder: URL) -> Int64 {
        names.reduce(0) { total, name in
            var info = stat()
            let found = stat(keyFolder.appendingPathComponent(name).path, &info) == 0
            return total + (found ? Int64(info.st_size) : 0)
        }
    }

    // MARK: - What to keep. All of these are called with the folder locked.

    @discardableResult private func markForgotten(_ chat: UUID) -> Bool {
        let forgotten = folder.appendingPathComponent("forgotten", isDirectory: true)
        try? makeFolder(forgotten)
        let mark = forgotten.appendingPathComponent(chat.uuidString)
        guard createEmpty(mark) else { return false }
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: mark.path)
        return true
    }

    /// Changes the clear mark, by renaming the one there is.
    @discardableResult private func markCleared() -> Bool {
        let mark = folder.appendingPathComponent("cleared-\(UUID().uuidString)")
        guard let old = clearMark() else { return createEmpty(mark) }
        return rename(folder.appendingPathComponent(old).path, mark.path) == 0
    }

    private func isForgotten(_ chat: UUID?) -> Bool {
        guard let chat else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("forgotten/\(chat.uuidString)").path)
    }

    private func clearMark() -> String? { names(folder).first { $0.hasPrefix("cleared-") } }

    private static func files(_ index: Index) -> [String] {
        index.pieces.map { "\($0).piece" } + ["\(index.point).point"]
    }

    /// Removes what `index` listed and no other index of its key does.
    private func removeUnlisted(by index: Index, in keyFolder: URL) {
        let listed = Set(entries(in: keyFolder).flatMap { Self.files($0.index) })
        for name in Self.files(index) where !listed.contains(name) {
            try? FileManager.default.removeItem(at: keyFolder.appendingPathComponent(name))
        }
    }

    private func remove(_ entry: Entry) {
        try? FileManager.default.removeItem(at: entry.url)
        let keyFolder = entry.url.deletingLastPathComponent()
        removeUnlisted(by: entry.index, in: keyFolder)
        // The empty folder, unless someone is writing into it.
        if entries(in: keyFolder).isEmpty, let idle = try? openLock("saving", LOCK_EX | LOCK_NB) {
            try? FileManager.default.removeItem(at: keyFolder)
            close(idle)
        }
    }

    /// Removes what writes cut short have left, key folders without a save, and old marks. Does nothing while a save is
    /// being written, whose files no index lists yet.
    private func sweepStrays() {
        for name in names(folder.appendingPathComponent("forgotten")) {
            let mark = folder.appendingPathComponent("forgotten/\(name)")
            let date = (try? FileManager.default.attributesOfItem(atPath: mark.path))?[.modificationDate] as? Date
            if let date, now().timeIntervalSince(date) > Self.tombstoneAge { try? FileManager.default.removeItem(at: mark) }
        }
        guard let idle = try? openLock("saving", LOCK_EX | LOCK_NB) else { return }
        defer { close(idle) }
        for keyFolder in keyFolders() {
            let entries = entries(in: keyFolder)
            guard !entries.isEmpty else {
                try? FileManager.default.removeItem(at: keyFolder)
                continue
            }
            let listed = Set(entries.flatMap { Self.files($0.index) })
            for name in names(keyFolder) {
                let stray = name.hasPrefix("tmp-") || ((name.hasSuffix(".piece") || name.hasSuffix(".point")) && !listed.contains(name))
                if stray { try? FileManager.default.removeItem(at: keyFolder.appendingPathComponent(name)) }
            }
        }
    }

    /// Over the limit, the chats not used for longest go first, then starts. `keeping` was just saved.
    private func evict(keeping: URL) {
        var used = listedBytes()
        guard used > limitBytes else { return }
        var others = keyFolders().flatMap { entries(in: $0) }.filter { $0.url.path != keeping.path }
        others.sort { ($0.isStart ? 1 : 0, $0.index.used) < ($1.isStart ? 1 : 0, $1.index.used) }
        for entry in others where used > limitBytes {
            remove(entry)
            used = listedBytes()
        }
    }

    /// What eviction counts: the files of the saves, and not those the next sweep takes.
    private func listedBytes() -> Int64 {
        keyFolders().reduce(0) { total, keyFolder in
            var listed: Set<String> = ["layout"]
            for entry in entries(in: keyFolder) {
                listed.insert(entry.url.lastPathComponent)
                listed.formUnion(Self.files(entry.index))
            }
            return total + bytes(of: listed, in: keyFolder)
        }
    }

    // MARK: - The folder

    private func names(_ url: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] }

    /// Only folders named like a key are ever read or removed.
    private func keyFolders() -> [URL] {
        names(folder).filter { $0.count == 64 && $0.allSatisfy(\.isHexDigit) }
            .map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    /// The indexes of a key that can be read.
    private func entries(in keyFolder: URL) -> [Entry] {
        names(keyFolder).filter { $0.hasSuffix(".chat") || $0.hasSuffix(".start") }.sorted().compactMap { name in
            let url = keyFolder.appendingPathComponent(name)
            return readIndex(url).map { Entry(url: url, index: $0) }
        }
    }

    private func makeFolder(_ url: URL) throws {
        for directory in [folder, url] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        // Leaves everything inside out of Time Machine.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var root = folder
        try root.setResourceValues(values)
    }

    private func openLock(_ name: String, _ operation: Int32) throws -> Int32 {
        let fd = open(folder.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, operation) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        // Best effort: on a full disk this can fail for a folder that is there, and deleting has to go on. Saving makes its
        // key folder itself, and fails there.
        try? makeFolder(folder)
        let fd = try openLock("lock", LOCK_EX)
        defer { close(fd) }
        return try Self.$holdsLock.withValue(true, operation: body)
    }

    // MARK: - Files

    private func createEmpty(_ url: URL) -> Bool {
        let fd = open(url.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        if fd >= 0 { close(fd) }
        return fd >= 0
    }

    /// The header and `parts`, one after another, under a temporary name; `hash` is the payload's.
    private func writeTemporary(_ parts: [Data], in directory: URL) throws -> (url: URL, hash: String) {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        let digest = hasher.finalize()
        var header = Self.magic
        withUnsafeBytes(of: Self.formatVersion.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(parts.reduce(0) { $0 + $1.count }).littleEndian) { header.append(contentsOf: $0) }
        digest.withUnsafeBytes { header.append(contentsOf: $0) }

        let url = directory.appendingPathComponent("tmp-\(UUID().uuidString)")
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            for part in [header] + parts { try file.write(contentsOf: part) }
            try file.close()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return (url, digest.hex)
    }

    private func move(_ source: URL, to destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func write(_ parts: [Data], to url: URL) throws {
        let temporary = try writeTemporary(parts, in: url.deletingLastPathComponent()).url
        do {
            try move(temporary, to: url)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func writeIndex(_ index: Index, to url: URL) throws {
        try write([try JSONEncoder().encode(index)], to: url)
    }

    private func readIndex(_ url: URL) -> Index? {
        read(url).flatMap { try? JSONDecoder().decode(Index.self, from: $0) }
    }

    /// A piece's size; nil when it has to be written: not there, or without the drafter's rows that are at hand.
    private func pieceSize(_ url: URL, drafter: Bool) -> Int64? {
        guard let size = validSize(url), !drafter || hasSection(url, 1) else { return nil }
        return size
    }

    /// Whether the file's part `index` is there, from the lengths alone.
    private func hasSection(_ url: URL, _ index: Int) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        var offset = UInt64(Self.headerSize)
        for i in 0...index {
            guard (try? file.seek(toOffset: offset)) != nil, let bytes = try? file.read(upToCount: 8), bytes.count == 8 else {
                return false
            }
            let length = Self.number(bytes, at: 0, bytes: 8)
            if i == index { return length != .max }
            // A damaged length must not overflow.
            guard length == .max || length < 1 << 40 else { return false }
            offset += 8 + (length == .max ? 0 : length)
        }
        return false
    }

    /// The payload's size when the header fits the file; the checksum is checked when the payload is read.
    private func validSize(_ url: URL) -> Int64? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: Self.headerSize), let end = try? file.seekToEnd(),
              Self.payloadLength(header, fileSize: Int(end)) != nil else { return nil }
        return Int64(end)
    }

    private static func payloadLength(_ header: Data, fileSize: Int) -> Int? {
        guard header.count >= headerSize, header.prefix(4) == magic, number(header, at: 4, bytes: 4) == UInt64(formatVersion),
              number(header, at: 8, bytes: 8) == UInt64(fileSize - headerSize) else { return nil }
        return fileSize - headerSize
    }

    private static func number(_ data: Data, at offset: Int, bytes: Int) -> UInt64 {
        data.dropFirst(offset).prefix(bytes).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    private func read(_ url: URL) -> Data? {
        mapped(url).map { Self.slice($0.file, $0.payload) }
    }

    /// The file, mapped, and where its payload is. A damaged file is removed; one that is not there is just nil.
    private func mapped(_ url: URL) -> (file: NSData, payload: Range<Int>)? {
        // Taken first: if the file is replaced before it is mapped, the number no longer matches and nothing is removed.
        var info = stat()
        guard stat(url.path, &info) == 0, let file = try? NSData(contentsOf: url, options: .mappedIfSafe) else { return nil }
        // Asks the disk for all of it now: hashing would otherwise fetch it one page fault at a time.
        madvise(UnsafeMutableRawPointer(mutating: file.bytes), file.length, MADV_WILLNEED)
        let whole = Self.slice(file, 0..<file.length)
        if Self.payloadLength(whole.prefix(Self.headerSize), fileSize: whole.count) != nil {
            let payload = Self.slice(file, Self.headerSize..<file.length)
            if Data(SHA256.hash(data: payload)) == whole.subdata(in: 16..<Self.headerSize) {
                return (file, Self.headerSize..<file.length)
            }
        }
        removeDamaged(url, inode: info.st_ino)
        return nil
    }

    /// Only the file that was read: the other process may just have renamed a good one into its place.
    private func removeDamaged(_ url: URL, inode: ino_t) {
        onStage?(.damaged)
        func remove() {
            var info = stat()
            if stat(url.path, &info) == 0, info.st_ino == inode { unlink(url.path) }
        }
        if Self.holdsLock { remove() } else { _ = try? locked { remove() } }
    }

    /// Part of `file` without a copy, counted from 0.
    private static func slice(_ file: NSData, _ range: Range<Int>) -> Data {
        guard !range.isEmpty else { return Data() }
        return Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: file.bytes + range.lowerBound), count: range.count,
                    deallocator: .custom { _, _ in _ = file })
    }

    /// Each part behind its length; all ones for a part that is not there.
    private static func sections(_ parts: [Data?]) -> [Data] {
        parts.flatMap { part -> [Data] in
            let length = part.map { UInt64($0.count) } ?? .max
            return [withUnsafeBytes(of: length.littleEndian) { Data($0) }, part ?? Data()]
        }
    }

    /// `readSections` of every file, `readsAtOnce` at a time and started in order; the results are in the files' order.
    private func readSideBySide(_ files: [(url: URL, count: Int)]) -> [[Data?]?] {
        let lock = NSLock()
        // Both only under `lock`.
        nonisolated(unsafe) var next = 0
        nonisolated(unsafe) var results = [[Data?]?](repeating: nil, count: files.count)
        DispatchQueue.concurrentPerform(iterations: min(Self.readsAtOnce, files.count)) { _ in
            while true {
                let i = lock.withLock { next += 1; return next - 1 }
                guard i < files.count else { return }
                let parts = readSections(files[i].url, count: files[i].count)
                lock.withLock { results[i] = parts }
            }
        }
        return results
    }

    private func readSections(_ url: URL, count: Int) -> [Data?]? {
        guard let (file, range) = mapped(url) else { return nil }
        var parts: [Data?] = []
        var offset = range.lowerBound
        for _ in 0..<count {
            guard range.upperBound - offset >= 8 else { return nil }
            let length = Self.number(Self.slice(file, offset..<(offset + 8)), at: 0, bytes: 8)
            offset += 8
            if length == .max {
                parts.append(nil)
                continue
            }
            guard length <= UInt64(range.upperBound - offset) else { return nil }
            let end = offset + Int(length)
            parts.append(Self.slice(file, offset..<end))
            offset = end
        }
        return offset == range.upperBound ? parts : nil
    }
}
