import BismuthCore
import Foundation
import os

/// What the handler does; shared by every stream of a watcher. The callback reads it on the stream's queue, so it is locked.
private final class HandlerBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    func set(_ handler: @escaping @Sendable () -> Void) { lock.withLock { if $0 == nil { $0 = handler } } }
    func fire() { lock.withLock { $0 }?() }
}

/// One stream's context: the folders it watches (never changed) and the shared handler. The stream owns it (retained
/// for the stream's life, released by the context's release callback), so a late callback never sees freed memory.
private final class StreamBox: Sendable {
    let folders: Set<String>
    let handler: HandlerBox
    init(folders: Set<String>, handler: HandlerBox) {
        self.folders = folders
        self.handler = handler
    }
}

/// Watches the folders of the other apps' setups with one FSEventStream (directory-level events, 0.5 s latency, since
/// now). The stream is recursive, so only an event for a watched folder itself, or one that says events were lost
/// (dropped or must-scan), counts. It is recreated only when the folder set changes. Used from the main actor.
final class FoundFolderWatcher: @unchecked Sendable {
    private let handler = HandlerBox()
    private var stream: FSEventStreamRef?
    private(set) var watchedFolders: Set<String> = []
    private let queue = DispatchQueue(label: "bismuth.found.fsevents", qos: .utility)

    /// 1 while a stream runs, else 0.
    var streamCount: Int { stream == nil ? 0 : 1 }

    /// Sets the handler once; later calls are ignored.
    func setHandler(_ handler: @escaping @Sendable () -> Void) { self.handler.set(handler) }

    /// `folders` are resolved real paths of existing directories.
    func update(_ folders: Set<String>) {
        guard folders != watchedFolders || (stream == nil && !folders.isEmpty) else { return }
        teardown()
        watchedFolders = folders
        guard !folders.isEmpty else { return }
        let box = StreamBox(folders: folders, handler: handler)
        let retained = Unmanaged.passRetained(box).toOpaque()
        var context = FSEventStreamContext(
            version: 0, info: retained,
            retain: { info in
                guard let info else { preconditionFailure("the stream retains only the box it was given") }
                _ = Unmanaged<StreamBox>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { preconditionFailure("the stream releases only the box it was given") }
                Unmanaged<StreamBox>.fromOpaque(info).release()
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let box = Unmanaged<StreamBox>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped)
            for index in 0 ..< count {
                var path = list[index]
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                if flags[index] & lost != 0 || box.folders.contains(path) {
                    box.handler.fire()
                    return
                }
            }
        }
        let created = FSEventStreamCreate(
            nil, callback, &context, Array(folders) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes))
        Unmanaged<StreamBox>.fromOpaque(retained).release()   // the stream took its own retain (or none was made)
        guard let created else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    func stop() {
        teardown()
        watchedFolders = []
    }

    private func teardown() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { teardown() }
}

/// Everything the model keeps about found servers besides what Settings shows.
struct FoundState {
    var discoveryEnabled = true
    var started = false
    var managerLoaded = false
    /// The merged servers, before resolution problems are overlaid.
    var base: [MCPFoundServer] = []
    var candidates: [MCPFoundCandidate]?
    var lastReading: MCPDiscoveryReading?
    var resolved: [UUID: MCPTransport] = [:]
    var problems: [UUID: String] = [:]
    var task: Task<Void, Never>?
    var wantsRead = false
    var wantsResolve = false
    /// Found servers enabled when the settings loaded: the first push adopts them without starting anything.
    var adoptable: Set<UUID> = []
    var readDelay: Duration = .zero
    var watcher = FoundFolderWatcher()
}

struct FoundCopyError: LocalizedError {
    var errorDescription: String?
}

extension AppModel {
    private static let foundLog = Logger(subsystem: "app.bismuth", category: "found-mcp")

    /// The settings the manager runs with: own servers plus the resolved, enabled found ones. Never saved or logged.
    func effectiveMCP(_ settings: MCPSettings) -> MCPSettings {
        settings.effective(found: foundServers, resolved: found.resolved)
    }

    func pushToManager() {
        guard found.managerLoaded else { return }
        mcp.apply(effectiveMCP(mcpSettings), scopes: permissionSettings.scopes, adopting: found.adoptable)
        if !found.adoptable.isEmpty { found.adoptable.subtract(mcp.currentSettings.servers.map(\.id)) }
    }

    // MARK: Settings API

    public func setFoundEnabled(_ id: UUID, _ on: Bool) {
        let shown = foundServers.first { $0.id == id }?.transport
        updateFoundEntry(id) { $0.setEnabled(on, shown: shown) }
    }

    public func updateFoundEntry(_ id: UUID, _ change: @escaping (inout MCPFoundEntry) -> Void) {
        updateMCP { settings in
            guard let index = settings.found.firstIndex(where: { $0.id == id }) else { return }
            change(&settings.found[index])
        }
    }

    /// One reading now; returns when it has been applied.
    public func refreshFoundServers() async {
        guard found.started else { return }
        await requestFound(read: true).value
    }

    /// What "Make a copy" made: the own server, and a note when some references were left as text.
    public struct FoundCopyResult: Sendable, Equatable {
        public var id: UUID
        public var note: String?
    }

    public static let copyKeptReferencesNote =
        "Some values in this server\u{2019}s arguments come from your shell and look like keys. "
        + "The copy keeps them as references; edit the copy to fill them."

    /// Creates an own server from a found one: references filled from the login shell one at a time (the shell's value,
    /// else the reference's default, else the reference text as it was), values filled from the shell stored as
    /// secrets, key-looking references in arguments or the address left as references, the name kept. The found
    /// server is hidden while the copy exists.
    public func makeOwnCopy(ofFound id: UUID) async throws -> UUID {
        try await makeOwnCopyReport(ofFound: id).id
    }

    public func makeOwnCopyReport(ofFound id: UUID) async throws -> FoundCopyResult {
        guard let server = foundServers.first(where: { $0.id == id }),
              let entry = mcpSettings.found.first(where: { $0.id == id }) else {
            throw FoundCopyError(errorDescription: "That server is no longer found.")
        }
        let names = MCPVariables.names(in: server.transport)
        let shell = names.isEmpty ? [:] : await shellEnvironment.values(names)
        let fill = MCPVariables.fillForCopy(server.transport, shell: shell)
        let name = MCPServerConfig.normalizedName(entry.name, taken: mcpSettings.takenNames.subtracting([entry.name]))
        let config = MCPServerConfig(
            id: UUID(), name: name, transport: fill.transport, enabled: entry.enabled, outsideContent: entry.outsideContent,
            sandbox: entry.sandbox, timeoutSeconds: entry.timeoutSeconds, disabledTools: entry.disabledTools,
            safeTools: entry.safeTools)
        let imported = MCPImport.ownCopy(of: config, secretEnv: fill.secretEnvKeys, secretHeaders: fill.secretHeaderKeys)
        let result = addImportedMCPServers([imported], copiedFrom: id)   // the found server is hidden in the same edit
        guard result.added.contains(config.id) else {
            throw FoundCopyError(errorDescription: result.failure ?? "Couldn\u{2019}t make a copy.")
        }
        return FoundCopyResult(id: config.id, note: fill.keptSecretReferences ? Self.copyKeptReferencesNote : nil)
    }

    // MARK: Passes

    /// Joins the running pass or starts one. A request made while a pass runs makes it go round again.
    @discardableResult
    func requestFound(read: Bool) -> Task<Void, Never> {
        if read { found.wantsRead = true }
        found.wantsResolve = true
        if let task = found.task { return task }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            while found.wantsRead || found.wantsResolve {
                let doRead = found.wantsRead
                found.wantsRead = false
                found.wantsResolve = false
                await foundPass(read: doRead)
            }
            found.task = nil
        }
        found.task = task
        return task
    }

    private nonisolated static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func foundPass(read: Bool) async {
        guard found.discoveryEnabled, found.started, !isShuttingDown else { return }
        guard mcpSettings.findInOtherApps else { clearFound(); return }
        // "Use MCP servers" off: no readings and no stream until it is switched on again (which asks for one reading).
        guard mcpSettings.enabled else { found.watcher.stop(); return }
        if read {
            let delay = found.readDelay
            if delay > .zero { try? await Task.sleep(for: delay) }
            let home = toolHome, previous = found.lastReading
            let (reading, folders) = await Task.detached(priority: .utility) { () -> (MCPDiscoveryReading, Set<String>) in
                let reading = MCPDiscovery.read(home: home, previous: previous)
                var folders = Set<String>()
                for url in reading.watched {
                    var isDirectory: ObjCBool = false
                    // `reading.watched` holds only folders that passed the protected-places walk, so this never follows a
                    // link into a protected folder. `realpath`, not `resolvingSymlinksInPath` (which turns /private/var into /var): FSEvents reports real paths.
                    let path = Self.realPath(url.path)
                    if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                        folders.insert(path)
                    }
                }
                return (reading, folders)
            }.value
            guard mcpSettings.findInOtherApps, !isShuttingDown else { clearFound(); return }
            guard mcpSettings.enabled else { return }
            found.lastReading = reading
            foundUnreadableFiles = reading.unreadable
            found.watcher.setHandler { [weak self] in Task { @MainActor in self?.foundFolderChanged() } }
            found.watcher.update(folders)
            Self.foundLog.debug("found: \(reading.candidates.count) candidates, \(folders.count) folders watched")
            if found.candidates != reading.candidates {
                found.candidates = reading.candidates
                remergeFound()
            }
        }
        await resolveFound()
        announceFoundServers()
    }

    private func foundFolderChanged() {
        guard found.started, mcpSettings.findInOtherApps, mcpSettings.enabled, !isShuttingDown else { return }
        requestFound(read: true)
    }

    /// Merges the last candidates with the own servers and entries; new entries are added to the settings. A server
    /// whose setup changed goes off here, before anything of it is filled or handed to the manager.
    func remergeFound() {
        guard let candidates = found.candidates else { return }
        let merged = MCPFoundMerge.merge(candidates, own: mcpSettings.servers, entries: mcpSettings.found)
        var entries = merged.entries
        let changed = MCPFoundMerge.checkApproved(merged.servers, entries: &entries)
        found.base = merged.servers
        for id in changed { found.resolved[id] = nil }
        if entries != mcpSettings.found { updateMCP { $0.found = entries } }
        rebuildFoundServers()
        if !changed.isEmpty { pushToManager() }   // a running one stops now
    }

    private func rebuildFoundServers() {
        let ids = Set(found.base.map(\.id))
        found.resolved = found.resolved.filter { ids.contains($0.key) }
        found.problems = found.problems.filter { ids.contains($0.key) }
        let next = found.base.map { server -> MCPFoundServer in
            var copy = server
            if let problem = found.problems[server.id] { copy.problem = problem }
            return copy
        }
        if next != foundServers { foundServers = next }
    }

    /// Fills the references of enabled found servers from the login shell; a failure becomes the server's problem.
    private func resolveFound() async {
        let targets = found.base.compactMap { server -> (UUID, MCPTransport)? in
            guard server.problem == nil, mcpSettings.found.first(where: { $0.id == server.id })?.enabled == true
            else { return nil }
            return (server.id, server.transport)
        }
        var resolved: [UUID: MCPTransport] = [:]
        var problems: [UUID: String] = [:]
        for (id, transport) in targets {
            let names = MCPVariables.names(in: transport)
            let environment = names.isEmpty ? [:] : await shellEnvironment.values(names)
            switch MCPVariables.expand(transport, environment: environment) {
            case .success(let filled): resolved[id] = filled
            case .failure(let problem): problems[id] = problem.message
            }
        }
        guard mcpSettings.findInOtherApps, !isShuttingDown else { return }
        let stillOn = Set(found.base.map(\.id)).filter { id in mcpSettings.found.first { $0.id == id }?.enabled == true }
        found.resolved = resolved.filter { stillOn.contains($0.key) }
        found.problems = problems.filter { stillOn.contains($0.key) }
        rebuildFoundServers()
        pushToManager()
    }

    func clearFound() {
        found.watcher.stop()
        found.base = []
        found.candidates = nil
        found.lastReading = nil
        found.resolved = [:]
        found.problems = [:]
        foundUnreadableFiles = []
        if !foundServers.isEmpty { foundServers = [] }
        pushToManager()
    }

    /// Shutdown: no more watching or readings, and the list is cleared so the manager lets go of found servers.
    func stopFoundServers() {
        found.task?.cancel()
        clearFound()
    }

    /// Tells the app about servers not announced yet and marks them announced. Nothing is marked while the callback
    /// is missing or either switch is off.
    func announceFoundServers() {
        guard let announce = announceFound, mcpSettings.enabled, mcpSettings.findInOtherApps else { return }
        let fresh = foundServers.filter { server in mcpSettings.found.first { $0.id == server.id }?.announced == false }
        guard !fresh.isEmpty else { return }
        announce(fresh)
        let ids = Set(fresh.map(\.id))
        updateMCP { settings in
            for index in settings.found.indices where ids.contains(settings.found[index].id) {
                settings.found[index].announced = true
            }
        }
    }

    /// What an MCP settings edit means for found servers.
    func foundSettingsChanged(old: MCPSettings, new: MCPSettings) {
        guard found.started, found.discoveryEnabled else { return }
        if old.findInOtherApps != new.findInOtherApps {
            if new.findInOtherApps { requestFound(read: true) } else { clearFound() }
            return
        }
        guard new.findInOtherApps else { return }
        if old.servers != new.servers {
            let before = Set(found.base.map(\.id))
            remergeFound()
            if Set(found.base.map(\.id)) != before { requestFound(read: false) }
        }
        let enabledBefore = Set(old.found.filter(\.enabled).map(\.id)), enabledNow = Set(new.found.filter(\.enabled).map(\.id))
        if enabledBefore != enabledNow {
            found.adoptable.subtract(enabledNow.subtracting(enabledBefore))   // switched on now: connects now
            requestFound(read: false)
        }
        if old.enabled != new.enabled {
            if new.enabled {
                requestFound(read: true)   // one reading, and the stream again
                announceFoundServers()
            } else {
                found.watcher.stop()
            }
        }
    }
}
