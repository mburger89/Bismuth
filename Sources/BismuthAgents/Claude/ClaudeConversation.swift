import BismuthCore
import Foundation

/// One chat's connection to Claude Code. The program starts at the first message, stays for `timing.idle` after a reply,
/// and is started again with `--resume` for the next one. Nothing it sends is acted on beyond the events.
public actor ClaudeConversation: AgentConversation {
    private struct Program: Sendable {
        let generation: Int
        let process: ServerProcess
        let marker: String
        let reader: Task<Void, Never>
        /// True once a line has come back for a message.
        var answered = false
        /// The last write; each one waits for the one before, so lines arrive in order.
        var writes: Task<Bool, Never>?
        /// A turn no reply is waiting for is running: an added message that was taken up too late.
        var lateTurn = false
    }

    private struct Reply {
        let id: Int
        let continuation: AsyncStream<AgentEvent>.Continuation
        var written = false
        var stopping = false
        /// Added messages the program hasn't started a turn for.
        var steers = 0
        /// An answer is complete with a message still open; the program may be about to start on it.
        var settling = false
        var message = ""
        /// Messages whose text came in pieces, so their whole form is not shown again.
        var streamed: Set<String> = []
        var tools: Set<String> = []
        var errorKind: String?
        /// What turned this reply down, by the event's `rateLimitType` ("" without one): the limit, when it is a known one.
        var refusals: [String: AgentLimit?] = [:]
        var rateLimited: Bool { !refusals.isEmpty }
        /// The known limit that turned it down; with several, the one that starts again last.
        var reached: AgentLimit? {
            refusals.values.compactMap(\.self)
                .max { ($0.resetsAt ?? .distantPast, $0.name) < ($1.resetsAt ?? .distantPast, $1.name) }
        }
    }

    /// How a program is ended: `gently` leaves it half a second to leave by itself once its input is closed.
    private enum Ending { case gently, now }

    private let setup: ClaudeSetup
    private let launcher: AgentLauncher
    private let timing: AgentTiming
    private let lineLimit: Int
    private let onLimits: (@Sendable (AgentLimitsReport) -> Void)?
    private let allowed: ToolGuard
    private var session: String
    private var resume: Bool
    private var program: Program?
    private var reply: Reply?
    private var closed = false
    private var count = 0
    private var lastLine = ContinuousClock.now
    private var running: Task<Void, Never>?
    /// Programs still being ended, by generation.
    private var endings: [Int: Task<Void, Never>] = [:]
    private var watch: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var stopTimer: Task<Void, Never>?
    private var settle: Task<Void, Never>?

    /// `onLimits` gets each limit the program mentions.
    public init(setup: ClaudeSetup, launcher: AgentLauncher, timing: AgentTiming = .init(),
                onLimits: (@Sendable (AgentLimitsReport) -> Void)? = nil) {
        self.init(setup: setup, launcher: launcher, timing: timing, lineLimit: NDJSONLineDecoder.maxLineBytes,
                  onLimits: onLimits)
    }

    init(setup: ClaudeSetup, launcher: AgentLauncher, timing: AgentTiming, lineLimit: Int,
         onLimits: (@Sendable (AgentLimitsReport) -> Void)? = nil) {
        self.onLimits = onLimits
        self.setup = setup
        self.launcher = launcher
        self.timing = timing
        self.lineLimit = lineLimit
        allowed = ToolGuard(kind: .claude, webSearch: setup.webSearch)
        session = setup.session.uuidString.lowercased()
        resume = setup.resume
    }

    /// A conversation dropped without `close` still ends its reply, and leaves no program behind.
    deinit {
        for timer in [watch, idle, stopTimer, settle] { timer?.cancel() }
        reply?.continuation.yield(.stopped)
        reply?.continuation.finish()
        AgentProgram.killGroup(of: program?.process)
    }

    var programID: Int32? { program?.process.processIdentifier }
    var isReplying: Bool { reply != nil }
    var hasLateTurn: Bool { program?.lateTurn == true }
    var endingCount: Int { endings.count }

    // MARK: - AgentConversation

    public func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        if let reply, reply.stopping {
            finish(.stopped, ending: .now)
        }
        guard !closed, reply == nil else {
            continuation.yield(closed ? .stopped : .failed(.other("Claude is still answering.")))
            continuation.finish()
            return stream
        }
        idle?.cancel()
        count += 1
        let id = count
        reply = Reply(id: id, continuation: continuation)
        continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { await self?.stop(reply: id) }
        }
        let previous = running
        running = Task {
            await previous?.value
            await self.run(message, reply: id)
        }
        return stream
    }

    public func steer(_ message: AgentMessage) async -> Bool {
        guard let current = reply, current.written, !current.stopping, !current.settling,
              program?.answered == true else { return false }
        // Counted before the write, which the next result may overtake. "now" cuts the running answer.
        reply?.steers += 1
        if let sent = write(ClaudeWire.userLine(message, priority: "now")), await sent.value { return true }
        if reply?.id == current.id { reply?.steers -= 1 }
        return false
    }

    public func stop() async {
        if let reply { stop(reply: reply.id) }
    }

    public func close() async {
        closed = true
        if reply != nil { finish(.stopped) }
        discard(.gently)
        await running?.value
        await endPrograms()
    }

    // MARK: - A reply

    private func run(_ message: AgentMessage, reply id: Int) async {
        // A program that is still leaving may still be writing the session.
        await endPrograms()
        guard reply?.id == id else { return }
        // A program on a late turn could put that turn's lines into this reply, or fold the message into it.
        if let program, program.lateTurn || !program.process.isRunning {
            discard(.now)
            await endPrograms()
            guard reply?.id == id else { return }
        }
        if program == nil {
            guard let path = await launcher.locate(.claude) else {
                if reply?.id == id { finish(.failed(.notInstalled)) }
                return
            }
            let environment = await launcher.environment().merging(ClaudeSetup.environment) { _, own in own }
            // Stopped or closed while looking for the program.
            guard reply?.id == id else { return }
            do {
                try start(path, environment: environment)
            } catch ServerProcessError.notInstalled {
                finish(.failed(.notInstalled))
                return
            } catch {
                finish(.failed(.crashed))
                return
            }
        }
        guard let program else { return }
        reply?.written = true
        lastLine = .now
        arm(reply: id, after: program.answered ? timing.silent : timing.starting)
        // A failed write means the program is ending, which its reader reports.
        _ = await write(ClaudeWire.userLine(message))?.value
    }

    private func start(_ path: String, environment: [String: String]) throws {
        let process = try ServerProcess(executable: path, arguments: setup.arguments(session: session, resume: resume),
                                        environment: environment, currentDirectory: try launcher.workFolder(.claude),
                                        processGroup: true)
        count += 1
        let generation = count
        let reader = Task { [weak self, lineLimit] in
            var lines = ClaudeLineReader(lineLimit: lineLimit)
            for await data in process.incoming {
                guard let batch = try? lines.append(data) else {
                    await self?.overflowed(generation)
                    return
                }
                if !batch.isEmpty { await self?.received(batch, from: generation) }
            }
            // The error output is complete only once the exit is published.
            await AgentProgram.exit(of: process, within: .milliseconds(2500))
            await self?.ended(generation)
        }
        program = Program(generation: generation, process: process, marker: environment[ProcessSweep.variable] ?? "",
                          reader: reader)
    }

    private func received(_ lines: [ClaudeLine], from generation: Int) {
        guard program?.generation == generation else { return }
        lastLine = .now
        if let reply, reply.written, program?.answered == false {
            program?.answered = true
            arm(reply: reply.id, after: timing.silent)
        }
        for line in lines {
            // A line may have ended the program.
            guard program?.generation == generation else { return }
            handle(line)
        }
    }

    private func handle(_ line: ClaudeLine) {
        // Checked before anything else, and whether or not a reply is running.
        switch line {
        case .start(_, let tools):
            if let tool = tools.first(where: { !allowed.allows($0) }) { return forbid(tool) }
        case .toolBlock(let name):
            if !allowed.allows(name) { return forbid(name) }
        case .assistant(_, _, let parts, _):
            for case .toolUse(_, let name, _) in parts where !allowed.allows(name) { return forbid(name) }
        case .permission(let request, _):
            write(ClaudeWire.denyLine(request: request))
        case .otherRequest(let request):
            write(ClaudeWire.errorLine(request: request))
        case .rateLimit(_, _, let limit?):
            onLimits?(AgentLimitsReport([limit], full: false))
        default:
            break
        }
        guard let current = reply, current.written else { return passOver(line) }
        if current.settling, line.isOfATurn {
            // The turn for an added message: from here only the usual silence limit counts.
            reply?.settling = false
            reply?.steers -= 1
            settle?.cancel()
            lastLine = .now
            arm(reply: current.id, after: timing.silent)
        }
        let shown = !current.stopping
        switch line {
        case .start(let id, _):
            session = id
            resume = true
            if shown { emit(.session(id)) }
        case .messageStart(let id):
            reply?.message = id
        case .text(let piece):
            reply?.streamed.insert(current.message)
            if shown { emit(.text(piece)) }
        case .thinking(let piece):
            if shown { emit(.thinking(piece)) }
        case .assistant(let message, let synthetic, let parts, let error):
            if let error { reply?.errorKind = error }
            guard shown else { return }
            for part in parts {
                switch part {
                case .text(let text):
                    if !synthetic, !current.streamed.contains(message) { emit(.text(text)) }
                case .toolUse(let id, let name, let input):
                    reply?.tools.insert(id)
                    emit(.toolStarted(id: id, name: name, input: input))
                }
            }
        case .toolResults(let results):
            for result in results where shown && current.tools.contains(result.id) {
                emit(.toolFinished(id: result.id, result: result.text, failed: result.failed))
            }
        case .permission(_, let tool):
            if shown { emit(.refused(tool: tool)) }
        case .rateLimit(let rejected, let type, let limit):
            // Allowed again ends the refusal of its own type, and no other.
            if rejected == true {
                reply?.refusals.updateValue(limit, forKey: type ?? "")
            } else if rejected == false {
                reply?.refusals.removeValue(forKey: type ?? "")
            }
        case .result(let failed, let text):
            answered(failed: failed, text: text)
        case .toolBlock, .otherRequest, .ignored:
            break
        }
    }

    /// A line that belongs to no reply. A late turn runs until its result; the next message gets a new program meanwhile.
    private func passOver(_ line: ClaudeLine) {
        if line.isOfATurn { program?.lateTurn = if case .result = line { false } else { true } }
    }

    private func answered(failed: Bool, text: String) {
        guard let current = reply else { return }
        // An added message still waiting in the program must not be answered into nothing.
        let ending: Ending? = current.steers > 0 ? .gently : nil
        if current.stopping {
            finish(.stopped, ending: ending)
        } else if failed {
            let failure = ClaudeWire.failure(text: text, kind: current.errorKind, rateLimited: current.rateLimited)
            // The next message gets a new program, which reads the login again.
            finish(.failed(failure), ending: failure == .notSignedIn ? .gently : ending)
        } else if current.steers > 0 {
            reply?.settling = true
            watch?.cancel()
            settle = Task { [weak self, wait = timing.settle] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                await self?.settled(reply: current.id)
            }
        } else {
            finish(.finished)
        }
    }

    private func settled(reply id: Int) {
        if reply?.id == id, reply?.settling == true { finish(.finished) }
    }

    private func stop(reply id: Int) {
        guard let current = reply, current.id == id, !current.stopping else { return }
        if current.settling { return finish(.stopped, ending: .gently) }
        guard current.written, program != nil else { return finish(.stopped) }
        reply?.stopping = true
        watch?.cancel() // from here on the stop's own limit counts
        write(ClaudeWire.interruptLine(request: UUID().uuidString), onlyDuring: id)
        stopTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.stopTimedOut(reply: id)
        }
    }

    private func stopTimedOut(reply id: Int) {
        if reply?.id == id { finish(.stopped, ending: .now) }
    }

    /// A tool that isn't allowed: the program is killed at once, before the tool does more.
    private func forbid(_ tool: String) {
        AgentProgram.killGroup(of: program?.process)
        discard(.now)
        finish(.failed(.forbiddenTool(tool)))
    }

    /// A line too long to take in.
    private func overflowed(_ generation: Int) {
        guard program?.generation == generation else { return }
        discard(.now)
        if reply?.written == true { finish(.failed(.crashed)) }
    }

    /// The program ended by itself, or closed its output.
    private func ended(_ generation: Int) {
        guard let program, program.generation == generation else { return }
        let errors = program.process.stderrTail
        discard(.now)
        // The session was made by a program that was ended before it said so; the next one continues it.
        if errors.contains("Session ID"), errors.contains("is already in use") { resume = true }
        // Without a message written, the reply has not used this program.
        guard let current = reply, current.written else { return }
        if current.stopping { return finish(.stopped) }
        if current.settling { return finish(.finished) }
        let failure = ClaudeWire.failure(text: errors, kind: current.errorKind, rateLimited: current.rateLimited)
        // Unknown error output is not shown.
        if case .other = failure { finish(.failed(.crashed)) } else { finish(.failed(failure)) }
    }

    private func emit(_ event: AgentEvent) { reply?.continuation.yield(event) }

    /// Ends the reply with its one final event. The program stays, for `timing.idle`, unless `ending` says how to end it.
    private func finish(_ event: AgentEvent, ending: Ending? = nil) {
        guard let current = reply else { return }
        reply = nil
        watch?.cancel()
        stopTimer?.cancel()
        settle?.cancel()
        if let ending { discard(ending) } else { closeWhenIdle() }
        var event = event
        if case .failed(.limit(let text, nil)) = event, let reached = current.reached,
           !AgentLimits.current([reached]).isEmpty {
            event = .failed(.limit(text, reached: reached))
        }
        current.continuation.yield(event)
        current.continuation.finish()
    }

    /// Writes in the order of the calls. With `onlyDuring`, a line whose reply has ended before its turn is dropped.
    /// The task's value is false when the line wasn't written.
    @discardableResult
    private func write(_ line: Data, onlyDuring id: Int? = nil) -> Task<Bool, Never>? {
        guard let current = program else { return nil }
        let task = Task { [weak self, process = current.process, previous = current.writes] in
            _ = await previous?.value
            if let id, await self?.isCurrent(id) != true { return false }
            do {
                try await process.send(line)
                return true
            } catch {
                return false
            }
        }
        program?.writes = task
        return task
    }

    private func isCurrent(_ id: Int) -> Bool { reply?.id == id }

    // MARK: - Timers

    private func arm(reply id: Int, after wait: Duration) {
        watch?.cancel()
        watch = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.watched(reply: id)
        }
    }

    /// No line for a while: `starting` before the program's first one, `silent` after.
    private func watched(reply id: Int) {
        guard reply?.id == id, let program else { return }
        let limit = program.answered ? timing.silent : timing.starting
        let quiet = ContinuousClock.now - lastLine
        if quiet < limit { return arm(reply: id, after: limit - quiet) }
        finish(.failed(program.answered ? .silent : .notStarting), ending: .now)
    }

    private func closeWhenIdle() {
        idle?.cancel()
        guard let generation = program?.generation else { return }
        idle = Task { [weak self, wait = timing.idle] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.idled(generation)
        }
    }

    private func idled(_ generation: Int) {
        if reply == nil, program?.generation == generation { discard(.gently) }
    }

    // MARK: - Ending a program

    private func discard(_ ending: Ending) {
        guard let old = program else { return }
        program = nil
        idle?.cancel()
        endings[old.generation] = Task.detached { [weak self] in
            await Self.end(old, ending)
            await self?.forget(old.generation)
        }
    }

    private func forget(_ generation: Int) { endings[generation] = nil }

    private func endPrograms() async {
        for ending in Array(endings.values) { await ending.value }
    }

    /// Returns once the program, what it started and its reader are gone.
    private static func end(_ program: Program, _ ending: Ending) async {
        await AgentProgram.end(program.process, marker: program.marker, gently: ending == .gently)
        _ = await program.writes?.value
        await program.reader.value
    }
}

/// Whether Claude Code is signed in, asked of the program itself.
public enum ClaudeStatus {
    /// `claude auth status`; nil when it can't tell within 10 s. Only `loggedIn` is read; the rest is dropped.
    public static func signedIn(launcher: AgentLauncher) async -> Bool? {
        await signedIn(launcher: launcher, limit: .seconds(10))
    }

    /// The limit covers the whole call, the search for the program included.
    static func signedIn(launcher: AgentLauncher, limit: Duration) async -> Bool? {
        struct Status: Decodable { var loggedIn: Bool }
        let deadline = ContinuousClock.now.advanced(by: limit)
        let found = await AgentProgram.first(by: deadline) { (await launcher.locate(.claude), await launcher.environment()) }
        guard let found, let path = found.0, let folder = try? launcher.workFolder(.claude),
              let result = await AgentProgram.run(path, arguments: ["auth", "status"], environment: found.1,
                                                  currentDirectory: folder, deadline: deadline) else { return nil }
        return (try? JSONDecoder().decode(Status.self, from: result.output))?.loggedIn
    }
}

/// What asking Claude Code for its limits came to.
public enum ClaudeUsage: Equatable, Sendable {
    case limits([AgentLimit])
    /// The answer named no limits at all.
    case noLimits
    case failed
    /// The message may have gone to a model: the check is not to be run again.
    case blocked
    /// This version isn't asked.
    case unsupported
}

extension ClaudeStatus {
    /// The version `/usage` was tried with. An older one might send the command to a model as text.
    private static let usageVersion = [2, 1, 358]

    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.prefix { !$0.isWhitespace }.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }

    /// Whether `claude --version` printed a version that can be asked for its limits.
    static func reportsUsage(version: String) -> Bool {
        numbers(version).map { !$0.lexicographicallyPrecedes(usageVersion) } ?? false
    }

    private enum Version { case recent, old, unreadable }

    private struct Program: Sendable {
        var path: String
        var environment: [String: String]
        var folder: URL
        var version: Version
    }

    /// The program and its version. With `cached`, one found recent before is not asked again while the file that was
    /// found is unchanged; that file may only lead to the real program, so a check never relies on it. Nil when there is
    /// no program.
    private static func program(launcher: AgentLauncher, cached: Bool,
                                deadline: ContinuousClock.Instant) async -> Program? {
        let found = await AgentProgram.first(by: deadline) { (await launcher.locate(.claude), await launcher.environment()) }
        guard let found, let path = found.0, let folder = try? launcher.workFolder(.claude) else { return nil }
        let key = ProgramVersions.key(path)
        var version = Version.unreadable
        if cached, launcher.claudeVersions.isRecent(key) {
            version = .recent
        } else {
            if let result = await AgentProgram.run(path, arguments: ["--version"], environment: found.1,
                                                   currentDirectory: folder, deadline: deadline), result.status == 0 {
                let text = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { version = reportsUsage(version: text) ? .recent : .old }
            }
            launcher.claudeVersions.note(key, recent: version == .recent)
        }
        return Program(path: path, environment: found.1, folder: folder, version: version)
    }

    /// False only for a version that was read and can't be asked; one that can't be read is asked again by the check.
    public static func reportsUsage(launcher: AgentLauncher) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        return await program(launcher: launcher, cached: true, deadline: deadline).map { $0.version != .old } ?? false
    }

    /// The account's limits, asked with `/usage` of a program started for this alone, which answers it by itself. It is
    /// ended at once should anything else come. It has 20 s.
    public static func usage(launcher: AgentLauncher) async -> ClaudeUsage {
        await usage(launcher: launcher, limit: .seconds(20))
    }

    static func usage(launcher: AgentLauncher, limit: Duration) async -> ClaudeUsage {
        let deadline = ContinuousClock.now.advanced(by: limit)
        guard let found = await program(launcher: launcher, cached: false, deadline: deadline) else { return .failed }
        if found.version == .old { return .unsupported }
        let environment = found.environment.merging(ClaudeSetup.environment) { _, own in own }
        guard found.version == .recent, !Task.isCancelled, ContinuousClock.now < deadline,
              let process = try? ServerProcess(executable: found.path, arguments: ClaudeSetup.usageArguments,
                                               environment: environment, currentDirectory: found.folder,
                                               processGroup: true) else { return .failed }
        let seen = Seen()
        let read = await AgentProgram.first(by: deadline) { await read(from: process, seen: seen) }
        // What has been seen counts even when the check was cancelled right after it. With no answer by the deadline,
        // the command may be with a model.
        let answer: ClaudeUsage = if seen.blocked { .blocked }
            else if let read { read }
            else if Task.isCancelled || seen.answered { .failed }
            else { .blocked }
        let gently = answer != .blocked && answer != .failed
        await AgentProgram.end(process, marker: environment[ProcessSweep.variable] ?? "", gently: gently)
        return answer
    }

    /// What a check's program has said so far.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var flags = (answered: false, blocked: false)
        var answered: Bool { lock.withLock { flags.answered } }
        var blocked: Bool { lock.withLock { flags.blocked } }
        func answer() { lock.withLock { flags.answered = true } }
        func block() { lock.withLock { flags.blocked = true } }
    }

    private static func read(from process: ServerProcess, seen: Seen) async -> ClaudeUsage {
        try? await process.send(ClaudeWire.usageCommand)
        func block() -> ClaudeUsage {
            seen.block()
            return .blocked
        }
        var lines = AgentLines()
        var report: ClaudeWire.UsageReport?
        for await data in process.incoming {
            guard let batch = try? lines.append(data) else { return block() }
            for line in batch where !line.isEmpty {
                switch ClaudeWire.usage(line) {
                case .harmless: break
                case .report(let read):
                    report = read
                    seen.answer()
                case .done(let failed):
                    guard let report else { return block() }
                    if failed { return .failed }
                    switch report {
                    case .limits(let limits): return .limits(limits)
                    case .noLimits: return .noLimits
                    // Couldn't be got, or read: what is known stays.
                    case .absent, .unreadable: return .failed
                    }
                case .blocks: return block()
                }
            }
        }
        // Ended by us, or by itself.
        if Task.isCancelled { return .failed }
        return seen.answered ? .failed : block()
    }
}
