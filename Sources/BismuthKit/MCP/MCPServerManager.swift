import BismuthCore
import Foundation
import Observation

public enum MCPServerStatus: Equatable, Sendable {
    case notStarted
    case starting
    case connected(tools: Int)
    case failed(String)
    case disconnected(String)
}

/// One switched-on tool of one server, with the settings that decide how it is run.
public struct MCPToolHandle: Sendable, Equatable {
    public var serverID: UUID
    public var server: String
    public var descriptor: MCPToolDescriptor
    public var outsideContent: Bool
    public var unsandboxed: Bool
    public var safe: Bool

    public init(serverID: UUID, server: String, descriptor: MCPToolDescriptor, outsideContent: Bool,
                unsandboxed: Bool, safe: Bool) {
        self.serverID = serverID
        self.server = server
        self.descriptor = descriptor
        self.outsideContent = outsideContent
        self.unsandboxed = unsandboxed
        self.safe = safe
    }
}

/// A call (or a start) ended because its server was stopped on purpose: disabled, removed, restarted, network or the
/// master switch turned off, or the app quitting.
public struct MCPServerStopped: Error, LocalizedError, Equatable {
    public var server: String
    public var errorDescription: String? { "The \(server) server was turned off." }
}

/// What is kept of a server's tool list between runs (`<data>/MCP/<name>/tools.json`).
struct MCPToolCache: Codable, Equatable, Sendable {
    var instructions: String?
    var tools: [MCPToolDescriptor]
}

/// Owns the MCP server processes and connections: starts them lazily, stops idle ones, gives up on a server that keeps
/// crashing, and follows the network and master switches. Connecting, listing, decoding and writing the cache run off
/// the main actor; only finished results are swapped in here.
@MainActor @Observable
public final class MCPServerManager {
    public private(set) var status: [UUID: MCPServerStatus] = [:]
    /// Bumps whenever the set of tools changes.
    public private(set) var revision = 0

    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let dataDirectory: URL
    @ObservationIgnored private let home: URL
    @ObservationIgnored private let idleTimeout: Duration
    @ObservationIgnored private let loginPath: @Sendable () async -> String
    @ObservationIgnored private var settings: MCPSettings
    @ObservationIgnored private var scopes: Scopes
    @ObservationIgnored private var runs: [UUID: Run] = [:]
    @ObservationIgnored private var starting: [UUID: Start] = [:]
    /// Bumped by every deliberate stop; a start that finishes under an older number is discarded.
    @ObservationIgnored private var epochs: [UUID: Int] = [:]
    @ObservationIgnored private var cache: [UUID: MCPToolCache] = [:]
    @ObservationIgnored private var cacheRead: Set<UUID> = []
    @ObservationIgnored private var exits: [UUID: [ContinuousClock.Instant]] = [:]
    /// Servers that crashed too often; they stay down until the user restarts or edits them.
    @ObservationIgnored private var blocked: Set<UUID> = []
    @ObservationIgnored private var lastStderr: [UUID: String] = [:]
    @ObservationIgnored private var plans: [UUID: MCPLaunchPlan] = [:]
    @ObservationIgnored private var shutdowns: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var quitting = false
    /// Servers with a `list_changed` refresh running; true when another notification came in meanwhile.
    @ObservationIgnored private var changeRefreshes: [UUID: Bool] = [:]

    static let crashLimit = 3
    static let crashWindow: Duration = .seconds(60)
    static let crashMessage = "Stopped after crashing 3 times in a minute."
    nonisolated static let networkOffMessage = "Network is off."
    static let stderrLimit = 64 * 1024

    public init(settings: MCPSettings, secrets: any SecretStore, dataDirectory: URL, home: URL,
                idleTimeout: Duration = .seconds(600), scopes: Scopes? = nil,
                loginPath: @escaping @Sendable () async -> String = { await LoginPath.current() }) {
        self.settings = settings
        self.secrets = secrets
        self.dataDirectory = dataDirectory
        self.home = home
        self.idleTimeout = idleTimeout
        self.scopes = scopes ?? .defaults(home: home)
        self.loginPath = loginPath
        resetStatus()
    }

    // MARK: - Reading

    /// The enabled servers' enabled tools, from the cache; none from a server that needs the network while it is off.
    /// Starts nothing.
    public func tools() -> [MCPToolHandle] {
        _ = revision
        guard settings.enabled else { return [] }
        var out: [MCPToolHandle] = []
        for config in settings.servers where isOffered(config) {
            guard let entry = cache[config.id] else { continue }
            for tool in entry.tools where !config.disabledTools.contains(tool.name) {
                out.append(MCPToolHandle(serverID: config.id, server: config.name, descriptor: tool,
                                         outsideContent: config.outsideContent,
                                         unsandboxed: config.sandbox.unsandboxed || (!scopes.sandbox && Self.isStdio(config)),
                                         safe: config.safeTools.contains(tool.name)))
            }
        }
        return out
    }

    /// Switched on, and able to run now: a server that needs the network is left out while it is off.
    private func isOffered(_ config: MCPServerConfig) -> Bool {
        config.enabled && (scopes.network || !Self.needsNetwork(config, scopes))
    }

    /// Every tool the server listed last (switched off ones too), from the cache. Starts nothing.
    public func listedTools(_ id: UUID) -> [MCPToolDescriptor] {
        _ = revision
        return cache[id]?.tools ?? []
    }

    public func instructions(_ id: UUID) -> String? {
        cache[id]?.instructions
    }

    /// One enabled server as the catalogue and `find_tools` see it. Starts nothing.
    public struct Listing: Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var note: String?
        public var instructions: String?
        /// Enabled tools in the cache.
        public var toolCount: Int
        /// False until the server's tools have been listed once (the cache is empty, not just a server with no tools).
        public var listed: Bool
    }

    /// The enabled servers, in settings order, less those that need the network while it is off; none while the master
    /// switch is off.
    public func listings() -> [Listing] {
        _ = revision
        guard settings.enabled else { return [] }
        return settings.servers.filter(isOffered).map { config in
            let entry = cache[config.id]
            let count = entry?.tools.filter { !config.disabledTools.contains($0.name) }.count ?? 0
            return Listing(id: config.id, name: config.name, note: config.note, instructions: entry?.instructions,
                           toolCount: count, listed: entry != nil)
        }
    }

    /// The process's stderr plus the lines the server wrote to stdout that were not JSON; the last 64 KB. The stdout
    /// lines are those seen when the last call or refresh ended.
    public func stderrTail(_ id: UUID) -> String {
        let run = runs[id]
        var text = run?.connection.process?.stderrTail ?? lastStderr[id] ?? ""
        if let bad = run?.badLines, !bad.isEmpty { text += (text.isEmpty ? "" : "\n") + bad.joined(separator: "\n") }
        return String(decoding: Data(text.utf8).suffix(Self.stderrLimit), as: UTF8.self)
    }

    /// The launch plan of the server's latest start (nil for HTTP servers and servers never started).
    /// How many unexpected exits count toward the crash limit now.
    func crashCount(_ id: UUID) -> Int { exits[id]?.count ?? 0 }

    func lastLaunchPlan(_ id: UUID) -> MCPLaunchPlan? { plans[id] }

    /// Whether the server has a live connection or one being started.
    public func isRunning(_ id: UUID) -> Bool { runs[id] != nil || starting[id] != nil }

    /// The settings the manager runs with.
    public var currentSettings: MCPSettings { settings }

    // MARK: - Loading

    /// Takes the settings read at launch. Starts nothing.
    public func load(_ settings: MCPSettings, scopes: Scopes) {
        guard runs.isEmpty, starting.isEmpty else { apply(settings, scopes: scopes); return }
        self.settings = settings
        self.scopes = scopes
        resetStatus()
        revision += 1
        Task { await preloadCaches() }
    }

    /// Reads every server's tool cache off the main actor and bumps `revision` when it lands. `tools()` lists nothing
    /// for a server whose cache has not been read yet; it never touches the disk.
    public func preloadCaches() async {
        let items = settings.servers.filter { !cacheRead.contains($0.id) }.map { ($0.id, cacheFile(for: $0)) }
        let loaded = await Task.detached { items.compactMap { id, file in Self.readCache(file).map { (id, $0) } } }.value
        var changed = false
        for (id, entry) in loaded where !cacheRead.contains(id) {
            cache[id] = entry
            cacheRead.insert(id)
            changed = true
        }
        if changed { revision += 1 }
    }

    // MARK: - Calls

    /// Runs one tool call. Starts the server if needed, refreshes the idle timer, applies the server's timeout. A call that
    /// meets a lost connection (an HTTP session the server forgot) fails and is not sent again: the 404 ends the whole
    /// channel, so a call the server had already accepted fails too, and a retry could run it twice. The next call starts
    /// a fresh session.
    public func call(_ handle: MCPToolHandle, arguments: [String: JSONValue]) async throws -> MCPCallResult {
        guard settings.enabled, let config = server(handle.serverID), config.enabled,
              !config.disabledTools.contains(handle.descriptor.name) else {
            throw MCPServerStopped(server: handle.server)
        }
        let run = try await ensureRunning(config.id)
        let timeout = Duration.seconds(max(1, config.timeoutSeconds))
        run.inflight += 1
        run.idleTask?.cancel()
        defer {
            run.inflight -= 1
            if !run.isDead { armIdle(run) }
        }
        let callID = UUID()
        let gate = CallGate()
        let client = run.connection.client
        let name = handle.descriptor.name
        let work = Task.detached { () -> Result<MCPCallResult, Error> in
            do { return .success(try await client.callTool(name, arguments: arguments, timeout: timeout)) }
            catch { return .failure(error) }
        }
        run.calls[callID] = RunningCall(gate: gate, work: work)
        defer { run.calls[callID] = nil }
        Task.detached { gate.finish(await work.value) }
        let outcome = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            work.cancel()
        }
        run.badLines = await client.badLines
        switch outcome {
        case .success(let result):
            return result
        case .failure(let error):
            if run.stoppedOnPurpose, !(error is MCPServerStopped) {
                if error is CancellationError, Task.isCancelled { throw error }
                throw MCPServerStopped(server: config.name)
            }
            if case MCPError.serverExited(let code, _) = error { handleExit(run, code: code) }
            if Self.isLost(error) { handleLost(run) }
            throw error
        }
    }

    // MARK: - Starting and listing

    /// Connects, lists the tools, writes the cache and bumps `revision` when the list changed.
    public func refresh(_ id: UUID) async {
        guard let config = server(id), settings.enabled, config.enabled, !quitting else { return }
        let epoch = epochs[id, default: 0]
        var listing: Run?
        do {
            let run = try await ensureRunning(id)
            listing = run
            let client = run.connection.client
            let instructions = run.connection.info.instructions
            let listed = try await client.listTools()
            // Stopped or removed meanwhile: nothing is written, so a removed server's folder stays gone.
            guard !run.stoppedOnPurpose, epochs[id, default: 0] == epoch, server(id)?.enabled == true,
                  settings.enabled else { return }
            let old = cache[id]
            let file = cacheFile(for: config)
            let entry = MCPToolCache(instructions: instructions, tools: listed)
            let changed = await Task.detached { Self.writeCache(entry, old: old, to: file) }.value
            run.badLines = await client.badLines
            guard !run.stoppedOnPurpose, server(id)?.enabled == true, settings.enabled else { return }
            cache[id] = entry
            cacheRead.insert(id)
            if changed { revision += 1 }
            status[id] = .connected(tools: entry.tools.count)
        } catch is MCPServerStopped {
            return
        } catch is CancellationError {
            return
        } catch {
            // Only the run this refresh listed on may be blamed; a newer run of the same server is not its business.
            if let listing, listing.stoppedOnPurpose { return }
            if case MCPError.serverExited(let code, _) = error, let listing { handleExit(listing, code: code) }
            if Self.isLost(error), let listing { handleLost(listing) }
            guard epochs[id, default: 0] == epoch else { return }
            switch status[id] {
            case .failed, .disconnected: return
            default: status[id] = .failed(error.localizedDescription)
            }
        }
    }

    func ensureRunning(_ id: UUID) async throws -> Run {
        guard !quitting, settings.enabled, let config = server(id), config.enabled else {
            throw MCPServerStopped(server: server(id)?.name ?? "")
        }
        if let run = runs[id] { return run }
        if blocked.contains(id) { throw MCPError.protocolError(Self.crashMessage) }
        if let start = starting[id] { return try await awaitStart(start.task, id: id, epoch: epochs[id, default: 0]) }
        if Self.needsNetwork(config, scopes), !scopes.network {
            status[id] = .disconnected(Self.networkOffMessage)
            throw MCPError.protocolError(Self.networkOffMessage)
        }
        let epoch = epochs[id, default: 0]
        let token = UUID()
        status[id] = .starting
        let secrets = secrets, home = home, data = dataDirectory, loginPath = loginPath, scopes = scopes
        let task = Task { @MainActor [weak self] () throws -> Run in
            let connection: Connection
            do {
                connection = try await Self.open(config, scopes: scopes, secrets: secrets, home: home,
                                                 dataDirectory: data, loginPath: loginPath)
            } catch {
                self?.startFailed(id, token: token, epoch: epoch, error: error)
                throw error
            }
            guard let self, self.epochs[id, default: 0] == epoch, !self.quitting else {
                await connection.shutdown(quick: self?.quitting ?? true)
                throw MCPServerStopped(server: config.name)
            }
            if self.starting[id]?.token == token { self.starting[id] = nil }
            return self.adopt(connection, config: config, epoch: epoch)
        }
        starting[id] = Start(token: token, task: task)
        return try await awaitStart(task, id: id, epoch: epoch)
    }

    /// Waits for a start. When the server was stopped on purpose meanwhile, whatever the start threw (a cancelled
    /// connect, a closed pipe) is reported as the stop.
    private func awaitStart(_ task: Task<Run, Error>, id: UUID, epoch: Int) async throws -> Run {
        do {
            let run = try await task.value
            guard epochs[id, default: 0] == epoch else { throw MCPServerStopped(server: run.name) }
            return run
        } catch {
            if epochs[id, default: 0] != epoch, !(error is MCPServerStopped) {
                throw MCPServerStopped(server: server(id)?.name ?? "")
            }
            throw error
        }
    }

    private func startFailed(_ id: UUID, token: UUID, epoch: Int, error: Error) {
        if starting[id]?.token == token { starting[id] = nil }
        guard epochs[id, default: 0] == epoch else { return }
        if case MCPError.serverExited = error, recordExit(id) { return }
        status[id] = .failed(error.localizedDescription)
    }

    private func adopt(_ connection: Connection, config: MCPServerConfig, epoch: Int) -> Run {
        let run = Run(id: config.id, name: config.name, connection: connection)
        runs[config.id] = run
        plans[config.id] = connection.plan
        if let instructions = connection.info.instructions, cache[config.id] != nil {
            cache[config.id]?.instructions = instructions
        }
        status[config.id] = .connected(tools: cache[config.id]?.tools.count ?? 0)
        let id = config.id
        Task { [weak self, weak run] in
            await connection.client.onToolsChanged {
                Task { @MainActor in
                    guard let self, let run, self.runs[id] === run else { return }
                    self.toolsChanged(id)
                }
            }
        }
        if let process = connection.process {
            run.watcher = Task { @MainActor [weak self, weak run] in
                for await code in process.exited {
                    // A broken stream closes stdin, and the server may then exit on its own: not a crash.
                    let lost = await connection.client.lostConnection
                    guard let self, let run else { return }
                    if lost { self.handleLost(run) } else { self.handleExit(run, code: code) }
                }
            }
        }
        armIdle(run)
        return run
    }

    /// A `list_changed` notification: lists the tools again, with at most one listing running and one waiting per server,
    /// so a burst of notifications costs two listings.
    private func toolsChanged(_ id: UUID) {
        guard changeRefreshes[id] == nil else { changeRefreshes[id] = true; return }
        changeRefreshes[id] = false
        Task { @MainActor [weak self] in
            var again = true
            while again {
                guard let self else { return }
                await self.refresh(id)
                again = self.changeRefreshes[id] == true
                self.changeRefreshes[id] = again ? false : nil
            }
        }
    }

    // MARK: - Stopping

    /// Stops one server and starts it again with fresh state; clears a crash block.
    public func restart(_ id: UUID) async {
        blocked.remove(id)
        exits[id] = nil
        stop(id, status: .notStarted)
        await settle()
        await refresh(id)
    }

    /// Stops one server and waits until its process is gone, leaving its settings as they are. A listing still running is
    /// cut off, so it writes nothing afterwards (a folder about to be moved or deleted stays untouched).
    public func stopAndWait(_ id: UUID) async {
        stop(id, status: .notStarted)
        await settle()
    }

    /// Stops every server (app quit). Resolves once every process is gone: stdin is closed and SIGTERM sent at once,
    /// SIGKILL a second later, and an HTTP session's DELETE waits at most a second, so this takes about a second at most.
    public func stopAll() async {
        quitting = true
        for id in Set(runs.keys).union(starting.keys) { stop(id, status: .notStarted, quick: true) }
        await settle()
    }

    /// Applies new settings and scopes: restarts a server whose config or scopes changed, stops disabled and removed
    /// ones (their calls fail at once), and follows the network and master switches.
    /// `adopting`: servers that are new to the manager but were already switched on when the app started (found servers
    /// the first reading brings in) are taken in like loaded ones: not started, cache read, nothing listed now.
    public func apply(_ new: MCPSettings, scopes newScopes: Scopes, adopting: Set<UUID> = []) {
        guard !quitting else { return }
        var adopted = false
        let before = toolSignature()
        let old = settings, oldScopes = scopes
        settings = new
        scopes = newScopes
        let oldByID = Dictionary(old.servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Set(new.servers.map(\.id))
        for id in oldByID.keys where !newIDs.contains(id) {
            stop(id, status: nil)
            status[id] = nil
            cache[id] = nil
            cacheRead.remove(id)
            blocked.remove(id)
            exits[id] = nil
            lastStderr[id] = nil
            plans[id] = nil
        }
        var refreshes: [UUID] = []
        for config in new.servers {
            let id = config.id
            let previous = oldByID[id]
            guard new.enabled, config.enabled else {
                if runs[id] != nil || starting[id] != nil { stop(id, status: .notStarted) }
                else if status[id] != .notStarted { status[id] = .notStarted }
                continue
            }
            if previous == nil, adopting.contains(id) {
                status[id] = Self.needsNetwork(config, newScopes) && !newScopes.network
                    ? .disconnected(Self.networkOffMessage) : .notStarted
                adopted = true
                continue
            }
            if previous == nil || previous?.enabled == false {
                // Added or switched on: connect, list and cache now.
                blocked.remove(id)
                exits[id] = nil
                if runs[id] != nil || starting[id] != nil { stop(id, status: .notStarted) }
                status[id] = Self.needsNetwork(config, newScopes) && !newScopes.network
                    ? .disconnected(Self.networkOffMessage) : .notStarted
                if status[id] == .notStarted { refreshes.append(id) }
                continue
            }
            let configChanged = previous.map { Self.configKey($0) != Self.configKey(config) } ?? false
            let scopesChanged = previous.map {
                Self.scopeKey($0, oldScopes) != Self.scopeKey(config, newScopes)
            } ?? false
            let wasRunning = runs[id] != nil || starting[id] != nil
            if configChanged || scopesChanged {
                if wasRunning { stop(id, status: .notStarted) }
                if configChanged { blocked.remove(id); exits[id] = nil }
                if status[id] != .notStarted, !blocked.contains(id) { status[id] = .notStarted }
                if configChanged, wasRunning { refreshes.append(id) }
            }
            if Self.needsNetwork(config, newScopes), !newScopes.network {
                if runs[id] != nil || starting[id] != nil { stop(id, status: nil) }
                status[id] = .disconnected(Self.networkOffMessage)
            } else if status[id] == .disconnected(Self.networkOffMessage) {
                status[id] = .notStarted
            }
        }
        if !new.enabled { for config in new.servers where status[config.id] != .notStarted { status[config.id] = .notStarted } }
        if toolSignature() != before || oldScopes.sandbox != newScopes.sandbox { revision += 1 }
        for id in refreshes { Task { await refresh(id) } }
        if adopted { Task { await preloadCaches() } }
    }

    private func toolSignature() -> [String] {
        guard settings.enabled else { return [] }
        return tools().map { "\($0.serverID)/\($0.descriptor.name)" }
    }

    /// Detaches a server's run and start, fails its calls and shuts its process down in the background (`quick`: see
    /// `stopAll`).
    private func stop(_ id: UUID, status newStatus: MCPServerStatus?, quick: Bool = false) {
        epochs[id, default: 0] += 1
        if let start = starting.removeValue(forKey: id) {
            start.task.cancel()
            let key = UUID()
            shutdowns[key] = Task { @MainActor [weak self] in
                _ = try? await start.task.value
                self?.shutdowns[key] = nil
            }
        }
        if let run = runs.removeValue(forKey: id) { shutDown(run, quick: quick) }
        if let newStatus { status[id] = newStatus }
    }

    private func shutDown(_ run: Run, quick: Bool = false) {
        run.stoppedOnPurpose = true
        run.idleTask?.cancel()
        run.watcher?.cancel()
        run.abortCalls()
        lastStderr[run.id] = run.connection.process?.stderrTail ?? lastStderr[run.id]
        let connection = run.connection
        let key = UUID()
        shutdowns[key] = Task { @MainActor [weak self] in
            await connection.shutdown(quick: quick)
            self?.shutdowns[key] = nil
        }
    }

    private func settle() async {
        while let task = shutdowns.values.first { await task.value; await Task.yield() }
    }

    private func armIdle(_ run: Run) {
        run.idleTask?.cancel()
        let timeout = idleTimeout
        run.idleTask = Task { @MainActor [weak self, weak run] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, let run, !run.isDead else { return }
            if run.inflight > 0 { self.armIdle(run); return }
            guard self.runs[run.id] === run else { return }
            self.runs[run.id] = nil
            self.status[run.id] = .notStarted
            self.shutDown(run)
        }
    }

    /// The server's process ended without being asked to.
    private func handleExit(_ run: Run, code: Int32) {
        guard detach(run) else { return }
        if !recordExit(run.id) { status[run.id] = .disconnected(MCPError.serverExited(code: code, stderrTail: "").errorDescription ?? "") }
    }

    /// The connection ended while the server may still run (a broken stream, an HTTP session the server forgot): the run
    /// is dropped so the next use connects afresh. Not a crash.
    private func handleLost(_ run: Run) {
        guard detach(run) else { return }
        status[run.id] = .disconnected(MCPError.connectionLost.errorDescription ?? "")
    }

    /// Takes a run that ended on its own out of service and shuts its connection down. False when it was stopped on
    /// purpose or already handled.
    private func detach(_ run: Run) -> Bool {
        guard !run.stoppedOnPurpose, !run.exitHandled else { return false }
        run.exitHandled = true
        run.idleTask?.cancel()
        run.watcher?.cancel()
        if runs[run.id] === run { runs[run.id] = nil }
        lastStderr[run.id] = run.connection.process?.stderrTail
        let connection = run.connection
        let key = UUID()
        shutdowns[key] = Task { @MainActor [weak self] in
            await connection.shutdown()
            self?.shutdowns[key] = nil
        }
        return true
    }

    /// A lost connection: the stream broke, or the HTTP server forgot the session (404).
    private static func isLost(_ error: Error) -> Bool {
        switch error as? MCPError {
        case .connectionLost?, .http(status: 404, _)?: true
        default: false
        }
    }

    /// Counts an unexpected exit. True when it was the last one allowed: the server is then marked failed.
    private func recordExit(_ id: UUID) -> Bool {
        let now = ContinuousClock.now
        var times = (exits[id] ?? []).filter { $0.advanced(by: Self.crashWindow) > now }
        times.append(now)
        exits[id] = times
        guard times.count >= Self.crashLimit else { return false }
        blocked.insert(id)
        status[id] = .failed(Self.crashMessage)
        return true
    }

    // MARK: - Helpers

    private func server(_ id: UUID) -> MCPServerConfig? { settings.servers.first { $0.id == id } }

    private func resetStatus() {
        var next: [UUID: MCPServerStatus] = [:]
        for config in settings.servers {
            next[config.id] = settings.enabled && config.enabled && Self.needsNetwork(config, scopes) && !scopes.network
                ? .disconnected(Self.networkOffMessage) : .notStarted
        }
        status = next
    }

    /// HTTP servers, and unsandboxed local servers while the global sandbox is on, can't run with the global network
    /// off. With the sandbox off the user has taken full responsibility: the switch governs HTTP servers only.
    private static func needsNetwork(_ config: MCPServerConfig, _ scopes: Scopes) -> Bool {
        if case .http = config.transport { return true }
        return config.sandbox.unsandboxed && scopes.sandbox
    }

    private static func isStdio(_ config: MCPServerConfig) -> Bool {
        if case .stdio = config.transport { return true }
        return false
    }

    private struct ConfigKey: Equatable {
        var name: String
        var transport: MCPTransport
        var sandbox: MCPSandbox
    }

    private static func configKey(_ config: MCPServerConfig) -> ConfigKey {
        ConfigKey(name: config.name, transport: config.transport, sandbox: config.sandbox)
    }

    /// The part of the global scopes a server's run depends on.
    private struct ScopeKey: Equatable {
        var readable: [String]
        var writable: [String]
        var network: Bool
        var sandbox: Bool
    }

    private static func scopeKey(_ config: MCPServerConfig, _ scopes: Scopes) -> ScopeKey {
        var sandboxedLocal = false
        var local = false
        if case .stdio = config.transport { local = true; sandboxedLocal = !config.sandbox.unsandboxed && scopes.sandbox }
        return ScopeKey(readable: sandboxedLocal ? scopes.readable : [], writable: sandboxedLocal ? scopes.writable : [],
                        network: local && !scopes.sandbox ? true : scopes.network, sandbox: local ? scopes.sandbox : true)
    }

    private func cacheFile(for config: MCPServerConfig) -> URL {
        BismuthPaths.mcpDirectory(environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
            .appendingPathComponent(config.name, isDirectory: true).appendingPathComponent("tools.json")
    }

    nonisolated private static func readCache(_ file: URL) -> MCPToolCache? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(MCPToolCache.self, from: data)
    }

    /// Writes the cache when it differs from `old`; true when it did.
    nonisolated private static func writeCache(_ entry: MCPToolCache, old: MCPToolCache?, to file: URL) -> Bool {
        let changed = entry != old
        if changed || !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(entry) { try? data.write(to: file, options: .atomic) }
        }
        return changed
    }

    // MARK: - Connections

    /// A started server: its client, process and the marker that finds its escaped children.
    struct Connection: Sendable {
        let client: MCPClient
        let process: ServerProcess?
        let marker: String?
        let info: MCPServerInfo
        let plan: MCPLaunchPlan?

        /// `quick` (app quit): SIGTERM at once rather than after a moment for a clean exit.
        func shutdown(quick: Bool = false) async {
            await client.close(quick: quick)
            if let process { await process.stop(grace: .seconds(1)) }
            if let marker { ProcessSweep.killAll(marker: marker) }
        }
    }

    /// Plans, launches and initializes one server, off the main actor.
    nonisolated private static func open(_ config: MCPServerConfig, scopes: Scopes, secrets: any SecretStore, home: URL,
                                         dataDirectory: URL, loginPath: @Sendable () async -> String) async throws -> Connection {
        switch config.transport {
        case .stdio(let stdio):
            if config.sandbox.unsandboxed, scopes.sandbox, !scopes.network { throw MCPError.protocolError(networkOffMessage) }
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: config.resolvedEnvironment(secrets),
                                          scopes: scopes, home: home, dataDirectory: dataDirectory,
                                          loginPath: await loginPath())
            let process: ServerProcess
            do {
                process = try ServerProcess(executable: plan.executable, arguments: plan.arguments,
                                            environment: plan.environment, currentDirectory: plan.workingDirectory,
                                            processGroup: true)
            } catch {
                throw MCPError.protocolError("Can't start \(stdio.command): \(error)")
            }
            let marker = plan.environment[ProcessSweep.variable]
            let client = MCPClient(channel: process, framing: .newlineDelimited)
            do {
                let info = try await client.connect()
                return Connection(client: client, process: process, marker: marker, info: info, plan: plan)
            } catch {
                await process.stop(grace: .seconds(1))
                if let marker { ProcessSweep.killAll(marker: marker) }
                throw error
            }
        case .http(let http):
            guard scopes.network else { throw MCPError.protocolError(networkOffMessage) }
            guard let url = URL(string: http.url), url.scheme != nil, url.host != nil else {
                throw MCPError.protocolError("The server address isn't valid.")
            }
            let channel = MCPHTTPChannel(url: url, headers: config.resolvedHeaders(secrets))
            let client = MCPClient(channel: channel, framing: .wholeMessages)
            let info = try await client.connect()
            return Connection(client: client, process: nil, marker: nil, info: info, plan: nil)
        }
    }

    // MARK: - Run state

    struct Start {
        let token: UUID
        let task: Task<Run, Error>
    }

    struct RunningCall {
        let gate: CallGate
        let work: Task<Result<MCPCallResult, Error>, Never>
    }

    /// One live connection. Touched on the main actor only.
    @MainActor final class Run {
        let id: UUID
        let name: String
        let connection: Connection
        var stoppedOnPurpose = false
        var exitHandled = false
        var isDead: Bool { stoppedOnPurpose || exitHandled }
        var inflight = 0
        var idleTask: Task<Void, Never>?
        var watcher: Task<Void, Never>?
        var calls: [UUID: RunningCall] = [:]
        var badLines: [String] = []

        init(id: UUID, name: String, connection: Connection) {
            self.id = id
            self.name = name
            self.connection = connection
        }

        /// Fails every call in flight at once, as turned off, and tells the server to drop them.
        func abortCalls() {
            for call in calls.values {
                call.gate.finish(.failure(MCPServerStopped(server: name)))
                call.work.cancel()
            }
        }
    }
}

/// Hands a call's outcome to its waiter once: the server's answer, or the stop that came first.
final class CallGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<MCPCallResult, Error>?
    private var waiter: CheckedContinuation<Result<MCPCallResult, Error>, Never>?

    func finish(_ result: Result<MCPCallResult, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(returning: result)
    }

    func wait() async -> Result<MCPCallResult, Error> {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome { lock.unlock(); continuation.resume(returning: outcome); return }
            waiter = continuation
            lock.unlock()
        }
    }
}
