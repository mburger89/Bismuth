import BismuthCore
import Foundation

/// One chat's connection to Codex, over `codex app-server`. The program starts at the first message, stays for `timing.idle`
/// after a reply, and is started again for the next one, which resumes the thread. Nothing it sends is acted on beyond the
/// events.
public actor CodexConversation: AgentConversation {
    private enum Request {
        case initialize, models, skills, thread, turn(reply: Int), interrupt, limits
        case steer(CheckedContinuation<Bool, Never>)
    }

    private struct Program {
        let generation: Int
        let process: ServerProcess
        let marker: String
        let reader: Task<Void, Never>
        /// The last write; each one waits for the one before, so lines arrive in order.
        var writes: Task<Void, Never>?
        var requests = 0
        var pending: [Int: Request] = [:]
        /// Set once the thread is started or resumed.
        var thread: String?
        var models: [AgentModel] = []
        /// A turn no reply is waiting for is running.
        var lateTurn = false
        /// The user's skills have changed since this program's thread was told which to leave off.
        var stale = false
    }

    private struct Reply {
        let id: Int
        let continuation: AsyncStream<AgentEvent>.Continuation
        let message: AgentMessage
        var written = false
        var stopping = false
        /// `turn/start` has been written.
        var asked = false
        var turn: String?
        var interrupted = false
        /// The messages the turn has taken up: the reply's own, then the steered ones.
        var messages = 0
        /// Steered messages the turn hasn't taken up, and how many of them the program has said yes to.
        var steers = 0
        var accepted = 0
        /// The last item with text, and the last one with thinking and its part.
        var textItem: String?
        var thinkingPart: String?
        var streamed: Set<String> = []
        /// The searches shown, each with whether what it looks for has been sent.
        var searches: [String: Bool] = [:]
        var edits: Set<String> = []
        /// Lost connections since something last arrived.
        var lost = 0
    }

    private enum Ending { case gently, now }

    private let model: String?
    private let webSearch: Bool
    private let launcher: AgentLauncher
    private let timing: AgentTiming
    private let lineLimit: Int
    private let allowed: ToolGuard
    private var session: String?
    private let onLimits: (@Sendable (AgentLimitsReport) -> Void)?
    /// The account's limits as far as this conversation has been told.
    private var limits = CodexLimitSnapshot()
    /// The reply under way has brought figures; the account has none to read.
    private var limitsCame = false
    private var hasNoLimits = false
    private var program: Program?
    private var reply: Reply?
    private var closed = false
    private var count = 0
    private var lastLine = ContinuousClock.now
    private var running: Task<Void, Never>?
    /// The questions asked before a start, and the start that follows them.
    private var listing: Task<Void, Never>?
    /// Models that arrived after their reply had ended, for the next one.
    private var unsentModels: [AgentModel] = []
    /// Programs still being ended, by generation.
    private var endings: [Int: Task<Void, Never>] = [:]
    private var watch: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var stopTimer: Task<Void, Never>?

    /// With `onLimits`, the account's limits are asked for once per program and passed on as they change.
    public init(model: String?, session: String?, webSearch: Bool, launcher: AgentLauncher, timing: AgentTiming = .init(),
                onLimits: (@Sendable (AgentLimitsReport) -> Void)? = nil) {
        self.init(model: model, session: session, webSearch: webSearch, launcher: launcher, timing: timing,
                  lineLimit: NDJSONLineDecoder.maxLineBytes, onLimits: onLimits)
    }

    init(model: String?, session: String?, webSearch: Bool, launcher: AgentLauncher, timing: AgentTiming, lineLimit: Int,
         onLimits: (@Sendable (AgentLimitsReport) -> Void)? = nil) {
        self.onLimits = onLimits
        // A chat from before Codex reported its models has no name for one: Codex chooses.
        self.model = model?.isEmpty == false ? model : nil
        self.session = session
        self.webSearch = webSearch
        self.launcher = launcher
        self.timing = timing
        self.lineLimit = lineLimit
        allowed = ToolGuard(kind: .codex, webSearch: webSearch)
    }

    /// A conversation dropped without `close` still ends its reply, and leaves no program behind.
    deinit {
        for timer in [watch, idle, stopTimer] { timer?.cancel() }
        listing?.cancel()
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
            continuation.yield(closed ? .stopped : .failed(.other("Codex is still answering.")))
            continuation.finish()
            return stream
        }
        idle?.cancel()
        count += 1
        let id = count
        reply = Reply(id: id, continuation: continuation, message: message)
        continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { await self?.stop(reply: id) }
        }
        let previous = running
        running = Task {
            await previous?.value
            await self.run(reply: id)
        }
        return stream
    }

    public func steer(_ message: AgentMessage) async -> Bool {
        // One that could name a skill added since the thread began waits for a new program.
        guard let current = reply, !current.stopping, let turn = current.turn, let thread = program?.thread,
              program?.stale == false else { return false }
        // Counted before the write: the turn may take the message up before the request's answer is read.
        reply?.steers += 1
        return await withCheckedContinuation { steered in
            ask("turn/steer", ["threadId": .string(thread), "expectedTurnId": .string(turn),
                               "input": CodexWire.input(message)], as: .steer(steered))
        }
    }

    public func stop() async {
        if let reply { stop(reply: reply.id) }
    }

    public func close() async {
        closed = true
        if reply != nil { finish(.stopped) }
        discard(.gently)
        await running?.value
        await listing?.value
        await endPrograms()
    }

    // MARK: - A reply

    private func run(reply id: Int) async {
        // A program that is still leaving may still be writing the thread.
        await endPrograms()
        guard reply?.id == id else { return }
        // A program on a late turn would fold the message into it; one with old skills could read a new one.
        if let program, program.lateTurn || program.stale || !program.process.isRunning {
            discard(.now)
            await endPrograms()
            guard reply?.id == id else { return }
        }
        guard program != nil else { return await start(reply: id) }
        reply?.written = true
        lastLine = .now
        arm(reply: id, after: program?.thread != nil ? timing.silent : timing.starting)
        startTurn()
    }

    /// What Codex says about itself before it is started. Nil for what couldn't be read.
    fileprivate struct Answers: Sendable {
        var features: [String: String]?
        var servers: [String]?
    }

    /// Asks what Codex knows and which MCP servers the user has, in a task of its own: a conversation dropped meanwhile
    /// ends here. The one limit for starting covers this and the start of the program.
    private func start(reply id: Int) async {
        guard let path = await launcher.locate(.codex) else {
            if reply?.id == id { finish(.failed(.notInstalled)) }
            return
        }
        // Stopped or closed while looking for the program.
        guard reply?.id == id else { return }
        guard let folder = try? launcher.workFolder(.codex) else { return finish(.failed(.crashed)) }
        lastLine = .now
        arm(reply: id, after: timing.starting)
        let deadline = lastLine + timing.starting
        // Each one waits for the one before, so `close` waits for them all.
        listing = Task { [weak self, launcher, webSearch, previous = listing] in
            await previous?.value
            let answers = await Self.ask(path, webSearch: webSearch, launcher: launcher, folder: folder, deadline: deadline)
            let environment = await launcher.environment()
            await self?.listed(answers, reply: id, path: path, environment: environment, folder: folder, deadline: deadline)
        }
    }

    fileprivate static func ask(_ path: String, webSearch: Bool, launcher: AgentLauncher, folder: URL,
                                deadline: ContinuousClock.Instant) async -> Answers {
        // Each run has an environment of its own: ending one ends everything that carries its mark.
        @Sendable func output(_ arguments: [String]) async -> Data? {
            let result = await AgentProgram.run(path, arguments: arguments, environment: await launcher.environment(),
                                                currentDirectory: folder, deadline: deadline)
            return result?.status == 0 ? result?.output : nil
        }
        @Sendable func list(disabling: [String]) async -> Data? {
            await output(CodexLimits.listArguments(webSearch: webSearch, disabling: disabling))
        }
        async let featureList = output(["features", "list"])
        async let firstList = list(disabling: CodexLimits.listSwitches)
        let features = await featureList.map(CodexLimits.featureStages)
        var servers = await firstList
        // An unknown switch ends the command: ask again with those this version has.
        if let features, !CodexLimits.listSwitches.allSatisfy({ features[$0] != nil }) {
            servers = await list(disabling: CodexLimits.listSwitches.filter { features[$0] != nil })
        }
        // What else the list says is dropped here, unread.
        return Answers(features: features, servers: servers.flatMap { try? CodexLimits.serverNames(fromList: $0) })
    }

    /// Starts the program with the limits and greets it. The rest follows from what it answers.
    private func listed(_ answers: Answers, reply id: Int, path: String, environment: [String: String], folder: URL,
                        deadline: ContinuousClock.Instant) {
        guard reply?.id == id else { return }
        let late = ContinuousClock.now >= deadline
        // Without the command switches, or without the servers' names, it can't be limited: nothing is started.
        guard let features = answers.features, CodexLimits.canLimit(features) else {
            return finish(.failed(late ? .notStarting : .other(CodexLimits.cannotLimit)))
        }
        guard let servers = answers.servers else { return finish(.failed(late ? .notStarting : .crashed)) }
        do {
            try launch(path, arguments: CodexLimits.arguments(webSearch: webSearch, servers: servers, features: Set(features.keys)),
                       environment: environment, folder: folder)
        } catch ServerProcessError.notInstalled {
            return finish(.failed(.notInstalled))
        } catch {
            return finish(.failed(.crashed))
        }
        reply?.written = true
        ask("initialize", ["clientInfo": .object(["name": .string("Bismuth"), "version": .string("1")])], as: .initialize)
    }

    private func launch(_ path: String, arguments: [String], environment: [String: String], folder: URL) throws {
        let process = try ServerProcess(executable: path, arguments: arguments, environment: environment,
                                        currentDirectory: folder, processGroup: true)
        count += 1
        let generation = count
        let reader = Task { [weak self, lineLimit] in
            var lines = AgentLines(lineLimit: lineLimit)
            for await data in process.incoming {
                guard let batch = try? lines.append(data) else {
                    await self?.overflowed(generation)
                    return
                }
                if !batch.isEmpty { await self?.received(batch.map(CodexWire.decode), from: generation) }
            }
            await AgentProgram.exit(of: process, within: .milliseconds(2500))
            await self?.ended(generation)
        }
        program = Program(generation: generation, process: process, marker: environment[ProcessSweep.variable] ?? "",
                          reader: reader)
        limits = CodexLimitSnapshot()
        hasNoLimits = false
    }

    /// Writes `turn/start` once there is a thread and a reply for it.
    private func startTurn() {
        guard let current = reply, current.written, !current.asked, let thread = program?.thread else { return }
        reply?.asked = true
        limitsCame = false
        ask("turn/start", ["threadId": .string(thread), "input": CodexWire.input(current.message)], as: .turn(reply: current.id))
    }

    /// The reply's turn is known: the chat learns the thread's id before any text, and a Stop that waited goes out.
    private func began(_ turn: String) {
        guard let current = reply, current.asked, current.turn == nil, let thread = program?.thread else { return }
        reply?.turn = turn
        // Only now is there something to resume: a thread with no turn is not kept by the program.
        session = thread
        if current.stopping { return interrupt() }
        emit(.session(thread))
        if !unsentModels.isEmpty {
            emit(.models(unsentModels))
            unsentModels = []
        }
    }

    private func received(_ lines: [CodexLine], from generation: Int) {
        guard program?.generation == generation else { return }
        lastLine = .now
        for line in lines {
            // A line may have ended the program.
            guard program?.generation == generation else { return }
            switch line {
            case .response(let id, let result, let error): answered(id, result: result, error: error)
            case .request(let id): write(CodexWire.refusalLine(id: id))
            case .notification(let method, let params): notified(method, params)
            case .ignored: break
            }
        }
    }

    // MARK: - Answers to requests

    private func answered(_ id: Int, result: JSONValue, error: String?) {
        guard let request = program?.pending.removeValue(forKey: id) else { return }
        switch request {
        case .initialize:
            if let error { return refused(error) }
            write(CodexWire.notificationLine(method: "initialized"))
            ask("model/list", [:], as: .models)
            guard let folder = try? launcher.workFolder(.codex) else { return refused("") }
            // The thread waits for this: its skills are switched off with it.
            ask("skills/list", ["cwds": .array([.string(folder.path)])], as: .skills)
        case .skills:
            guard error == nil, let skills = CodexWire.skillNames(result) else {
                if reply?.stopping == true { return finish(.stopped, ending: .now) }
                return finish(.failed(.other(CodexLimits.cannotLimit)), ending: .gently)
            }
            startThread(without: skills)
        case .models:
            guard error == nil else { return }
            program?.models += CodexWire.models(result)
            if let cursor = result["nextCursor"]?.stringValue, (program?.requests ?? 0) < 10 {
                ask("model/list", ["cursor": .string(cursor)], as: .models)
            } else if let models = program?.models, !models.isEmpty {
                if reply == nil { unsentModels = models } else { emit(.models(models)) }
            }
        case .thread:
            if let error { return refused(error) }
            guard let thread = result["thread"]?["id"]?.stringValue else { return refused("") }
            program?.thread = thread
            // Started: from here only the silence limit counts.
            if let reply { arm(reply: reply.id, after: timing.silent) }
            startTurn()
            if onLimits != nil { ask("account/rateLimits/read", [:], as: .limits) }
        case .limits:
            if let error, !CodexWire.saysNoLimits(error) { return }
            // No limits to read for this account, or an answer that can't be read: only the first says anything.
            guard let read = error == nil ? CodexWire.fullLimits(result["rateLimits"]) : CodexLimitSnapshot() else { return }
            limits = read
            hasNoLimits = limits.limits.isEmpty
            onLimits?(AgentLimitsReport(limits.limits, full: true))
        case .turn(let asked):
            guard reply?.id == asked else { return }
            if let error { return refused(error) }
            if let turn = result["turn"]?["id"]?.stringValue { began(turn) }
        case .steer(let steered):
            // Before the next line, which may end the turn: a refused message is not one the turn has yet to take up.
            if error != nil { reply?.steers -= 1 } else { reply?.accepted += 1 }
            steered.resume(returning: error == nil)
        case .interrupt:
            // The turn may be over already; the stop's own limit covers the rest.
            break
        }
    }

    private func startThread(without skills: [String]) {
        guard let folder = try? launcher.workFolder(.codex) else { return refused("") }
        var params = CodexWire.threadParams(model: model, folder: folder.path)
        if !skills.isEmpty { params["config"] = CodexWire.skillsOff(skills) }
        if let session {
            params["threadId"] = .string(session)
            // The chat has its history: the thread's old items are not asked for.
            params["excludeTurns"] = .bool(true)
        }
        ask(session == nil ? "thread/start" : "thread/resume", params, as: .thread)
    }

    /// A request the reply can't go on without was turned down.
    private func refused(_ message: String) {
        if reply?.stopping == true { return finish(.stopped, ending: .now) }
        finish(.failed(CodexWire.failure(message: message)), ending: .gently)
    }

    // MARK: - Notifications

    private func notified(_ method: String, _ params: JSONValue) {
        if method == "skills/changed" { program?.stale = true }
        // About the account, not a thread.
        if method == "account/rateLimits/updated" { return updated(CodexWire.limits(params["rateLimits"])) }
        let thread = params["threadId"]?.stringValue
        // Checked before anything else, for every thread, and whether or not a reply is running.
        if method == "item/started" || method == "item/completed" {
            let item = params["item"]
            let type = item?["type"]?.stringValue ?? ""
            if type == "fileChange" {
                // The sandbox turns every edit down. One that went through anyway is no refused edit.
                if method == "item/completed", item?["status"]?.stringValue == "completed" { return forbid(type) }
            } else if !allowed.allows(type) {
                return forbid(type)
            }
        }
        // Helper threads have nothing to show.
        guard thread != nil, thread == program?.thread else { return }
        let turn = params["turn"]?["id"]?.stringValue ?? params["turnId"]?.stringValue
        if method == "turn/started", let turn {
            if reply?.asked == true, reply?.turn == nil { return began(turn) }
            if turn != reply?.turn { program?.lateTurn = true }
            return
        }
        guard let current = reply, current.asked, let turn else {
            if method == "turn/completed" { program?.lateTurn = false }
            return
        }
        guard turn == current.turn else {
            if method == "turn/completed" { program?.lateTurn = false }
            return
        }
        switch method {
        case "turn/completed": completed(params["turn"])
        case "error": lost(params)
        case "item/started": item(params["item"], done: false)
        case "item/completed": item(params["item"], done: true)
        case "item/agentMessage/delta":
            guard let id = params["itemId"]?.stringValue, let piece = params["delta"]?.stringValue else { return }
            reply?.streamed.insert(id)
            text(piece, of: id)
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            guard let id = params["itemId"]?.stringValue, let piece = params["delta"]?.stringValue else { return }
            reply?.streamed.insert(id)
            // A summary's parts are paragraphs; so are two items.
            thinking(piece, part: "\(id) \((params["summaryIndex"] ?? params["contentIndex"])?.intValue ?? 0)")
        default:
            break
        }
    }

    private func updated(_ update: CodexLimitSnapshot?) {
        guard let update else { return }
        let (changed, removed) = limits.merge(update)
        if !changed.isEmpty || !removed.isEmpty {
            limitsCame = true
            hasNoLimits = false
            onLimits?(AgentLimitsReport(changed, full: false, removed: removed))
        }
    }

    private func item(_ item: JSONValue?, done: Bool) {
        guard let current = reply, let item, let id = item["id"]?.stringValue else { return }
        reply?.lost = 0
        // What still arrives after a Stop is not shown.
        guard !current.stopping else { return }
        switch item["type"]?.stringValue {
        case "userMessage" where !done:
            reply?.messages += 1
            guard current.messages > 0, current.steers > 0, let thread = program?.thread else { return }
            // A steered message has been taken up: the chat puts it here, and the answer goes on under it.
            reply?.steers -= 1
            if current.accepted > 0 { reply?.accepted -= 1 } else { acceptOldestSteer() }
            reply?.textItem = nil
            reply?.thinkingPart = nil
            emit(.session(thread))
        case "agentMessage" where done && !current.streamed.contains(id):
            text(item["text"]?.stringValue ?? "", of: id)
        case "reasoning" where done && !current.streamed.contains(id):
            let summary = (item["summary"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "\n\n")
            thinking(summary, part: id)
        case "webSearch":
            // The query is often known only later: the search is sent at once, and once more when it can be named.
            let query = CodexWire.query(item)
            let named = current.searches[id]
            if named == nil || (named == false && !query.isEmpty) {
                reply?.searches[id] = !query.isEmpty
                emit(.toolStarted(id: id, name: "web_search", input: ["query": .string(query)]))
            }
            if done {
                // A finished one isn't sent again.
                reply?.searches[id] = true
                emit(.toolFinished(id: id, result: CodexWire.results(item), failed: false))
            }
        case "fileChange" where !current.edits.contains(id):
            reply?.edits.insert(id)
            emit(.refused(tool: "Edit"))
        default:
            break
        }
    }

    /// The turn took a message up before the program answered the request: it is accepted, and not to be sent again.
    private func acceptOldestSteer() {
        let waiting = (program?.pending ?? [:]).filter { if case .steer = $0.value { true } else { false } }
        guard let id = waiting.keys.min(), case .steer(let steered) = program?.pending.removeValue(forKey: id) else { return }
        steered.resume(returning: true)
    }

    private func text(_ piece: String, of item: String) {
        guard let current = reply, !current.stopping, !piece.isEmpty else { return }
        reply?.lost = 0
        reply?.textItem = item
        // Each item is a paragraph of its own.
        let apart = current.textItem != nil && current.textItem != item
        emit(.text(apart ? "\n\n" + piece : piece))
    }

    private func thinking(_ piece: String, part: String) {
        guard let current = reply, !current.stopping, !piece.isEmpty else { return }
        reply?.lost = 0
        reply?.thinkingPart = part
        let apart = current.thinkingPart != nil && current.thinkingPart != part
        emit(.thinking(apart ? "\n\n" + piece : piece))
    }

    private func completed(_ turn: JSONValue?) {
        guard let current = reply else { return }
        // A message the turn never took up must not be answered into nothing.
        let ending: Ending? = current.steers > 0 ? .gently : nil
        if current.stopping { return finish(.stopped, ending: ending) }
        switch turn?["status"]?.stringValue {
        case "completed": finish(.finished, ending: ending)
        case "interrupted": finish(.stopped, ending: ending)
        default:
            let error = turn?["error"]
            let failure = CodexWire.failure(message: error?["message"]?.stringValue ?? "", info: error?["codexErrorInfo"],
                                            details: error?["additionalDetails"]?.stringValue)
            // The next message gets a new program, which reads the login again.
            finish(.failed(failure), ending: failure == .notSignedIn ? .gently : ending)
        }
    }

    /// Codex tries for ever to reach a server that isn't there: after the third time in a row the reply says so.
    private func lost(_ params: JSONValue) {
        let error = params["error"]
        let words = (error?["message"]?.stringValue ?? "") + " " + (error?["additionalDetails"]?.stringValue ?? "")
        guard params["willRetry"]?.boolValue == true, CodexWire.lostConnection(words), let current = reply,
              !current.stopping else { return }
        reply?.lost += 1
        if current.lost >= 2 { finish(.failed(.offline), ending: .now) }
    }

    // MARK: - Ending a reply

    private func stop(reply id: Int) {
        guard let current = reply, current.id == id, !current.stopping else { return }
        // Nothing was asked for: a program that is still starting goes, one that has its thread stays.
        guard current.asked else { return finish(.stopped, ending: program?.thread == nil ? .now : nil) }
        reply?.stopping = true
        watch?.cancel() // from here on the stop's own limit counts
        interrupt()
        stopTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.stopTimedOut(reply: id)
        }
    }

    /// Without the turn's id yet, `began` sends it.
    private func interrupt() {
        guard let current = reply, !current.interrupted, let turn = current.turn, let thread = program?.thread else { return }
        reply?.interrupted = true
        ask("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)], as: .interrupt)
    }

    private func stopTimedOut(reply id: Int) {
        if reply?.id == id { finish(.stopped, ending: .now) }
    }

    /// Something that isn't allowed: the program is killed at once, before it does more.
    private func forbid(_ type: String) {
        AgentProgram.killGroup(of: program?.process)
        discard(.now)
        finish(.failed(.forbiddenTool(type)))
    }

    /// A line too long to take in.
    private func overflowed(_ generation: Int) {
        guard program?.generation == generation else { return }
        discard(.now)
        if reply?.written == true { finish(.failed(.crashed)) }
    }

    /// The program ended by itself, or closed its output. What it wrote to its error output is not shown.
    private func ended(_ generation: Int) {
        guard let program, program.generation == generation else { return }
        let errors = program.process.stderrTail
        discard(.now)
        // Without a message written, the reply has not used this program.
        guard let current = reply, current.written else { return }
        if current.stopping { return finish(.stopped) }
        finish(.failed(CodexWire.failure(message: errors) == .notSignedIn ? .notSignedIn : .crashed))
    }

    private func emit(_ event: AgentEvent) { reply?.continuation.yield(event) }

    /// Ends the reply with its one final event. The program stays, for `timing.idle`, unless `ending` says how to end it.
    private func finish(_ event: AgentEvent, ending: Ending? = nil) {
        guard let current = reply else { return }
        reply = nil
        watch?.cancel()
        stopTimer?.cancel()
        listing?.cancel()
        // A steer still waiting for its answer was not taken.
        for (id, request) in program?.pending ?? [:] {
            guard case .steer(let steered) = request else { continue }
            program?.pending[id] = nil
            steered.resume(returning: false)
        }
        if let ending { discard(ending) } else { closeWhenIdle() }
        var event = event
        if case .failed(.limit(let text, nil)) = event {
            event = .failed(.limit(text, reached: AgentLimits.reached(limits.limits)))
        }
        current.continuation.yield(event)
        current.continuation.finish()
        if ending == nil, current.turn != nil { readLimitsAfterReply() }
    }

    /// A turn that brought no figures is followed by one read, on the same program and waited for by nothing.
    private func readLimitsAfterReply() {
        guard !closed, onLimits != nil, !limitsCame, !hasNoLimits, let program,
              !program.pending.values.contains(where: { if case .limits = $0 { true } else { false } }) else { return }
        ask("account/rateLimits/read", [:], as: .limits)
    }

    // MARK: - Writing

    /// Writes a request and keeps what its answer is for.
    private func ask(_ method: String, _ params: [String: JSONValue], as request: Request) {
        guard var current = program else {
            if case .steer(let steered) = request { steered.resume(returning: false) }
            return
        }
        current.requests += 1
        current.pending[current.requests] = request
        program = current
        write(CodexWire.requestLine(id: current.requests, method: method, params: params))
    }

    /// Writes in the order of the calls. A failed write means the program is ending, which its reader reports.
    private func write(_ line: Data) {
        guard let current = program else { return }
        program?.writes = Task { [process = current.process, previous = current.writes] in
            await previous?.value
            try? await process.send(line)
        }
    }

    // MARK: - Timers

    private func arm(reply id: Int, after wait: Duration) {
        watch?.cancel()
        watch = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.watched(reply: id)
        }
    }

    /// No line for a while: `starting` until the thread is known, `silent` after.
    private func watched(reply id: Int) {
        guard reply?.id == id else { return }
        let started = program?.thread != nil
        let limit = started ? timing.silent : timing.starting
        let quiet = ContinuousClock.now - lastLine
        if quiet < limit { return arm(reply: id, after: limit - quiet) }
        finish(.failed(started ? .silent : .notStarting), ending: .now)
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
        for case .steer(let steered) in old.pending.values { steered.resume(returning: false) }
        let (process, marker, writes, reader) = (old.process, old.marker, old.writes, old.reader)
        let generation = old.generation
        endings[generation] = Task.detached { [weak self] in
            await AgentProgram.end(process, marker: marker, gently: ending == .gently)
            await writes?.value
            await reader.value
            await self?.forget(generation)
        }
    }

    private func forget(_ generation: Int) { endings[generation] = nil }

    private func endPrograms() async {
        for ending in Array(endings.values) { await ending.value }
    }
}

/// Whether Codex is signed in, asked of the program itself.
public enum CodexStatus {
    /// `codex login status`, by its exit status; nil when it can't tell within 10 s, and on the statuses a shell has for a
    /// program it couldn't run. What it says is dropped.
    public static func signedIn(launcher: AgentLauncher) async -> Bool? {
        await signedIn(launcher: launcher, limit: .seconds(10))
    }

    /// The limit covers the whole call, the search for the program included.
    static func signedIn(launcher: AgentLauncher, limit: Duration) async -> Bool? {
        let deadline = ContinuousClock.now.advanced(by: limit)
        let found = await AgentProgram.first(by: deadline) { (await launcher.locate(.codex), await launcher.environment()) }
        guard let found, let path = found.0, let folder = try? launcher.workFolder(.codex),
              let result = await AgentProgram.run(path, arguments: ["login", "status"], environment: found.1,
                                                  currentDirectory: folder, deadline: deadline),
              (0..<126).contains(result.status) else { return nil }
        return result.status == 0
    }

    /// The account's limits, asked of a program started for this alone: no thread and no turn, so nothing reaches a model.
    /// It is limited like a chat's program. Nil when it can't tell within 20 s; empty when it reports none.
    public static func limits(launcher: AgentLauncher) async -> [AgentLimit]? {
        await limits(launcher: launcher, limit: .seconds(20))
    }

    static func limits(launcher: AgentLauncher, limit: Duration) async -> [AgentLimit]? {
        let deadline = ContinuousClock.now.advanced(by: limit)
        let found = await AgentProgram.first(by: deadline) { (await launcher.locate(.codex), await launcher.environment()) }
        guard let found, let path = found.0, let folder = try? launcher.workFolder(.codex) else { return nil }
        let answers = await CodexConversation.ask(path, webSearch: false, launcher: launcher, folder: folder, deadline: deadline)
        guard !Task.isCancelled, ContinuousClock.now < deadline,
              let features = answers.features, CodexLimits.canLimit(features), let servers = answers.servers,
              let process = try? ServerProcess(
                  executable: path,
                  arguments: CodexLimits.arguments(webSearch: false, servers: servers, features: Set(features.keys)),
                  environment: found.1, currentDirectory: folder, processGroup: true) else { return nil }
        let result = await AgentProgram.first(by: deadline) { await read(from: process) }
        await AgentProgram.end(process, marker: found.1[ProcessSweep.variable] ?? "", gently: result != nil)
        return result ?? nil
    }

    private static func read(from process: ServerProcess) async -> [AgentLimit]? {
        func ask(_ id: Int, _ method: String, _ params: [String: JSONValue]) async {
            try? await process.send(CodexWire.requestLine(id: id, method: method, params: params))
        }
        await ask(1, "initialize", ["clientInfo": .object(["name": .string("Bismuth"), "version": .string("1")])])
        var lines = AgentLines()
        for await data in process.incoming {
            guard let batch = try? lines.append(data) else { return nil }
            for line in batch.map(CodexWire.decode) {
                switch line {
                case .response(1, _, nil):
                    try? await process.send(CodexWire.notificationLine(method: "initialized"))
                    await ask(2, "account/rateLimits/read", [:])
                case .response(1, _, _): return nil
                case .response(2, let result, let error):
                    if let error { return CodexWire.saysNoLimits(error) ? [] : nil }
                    return CodexWire.fullLimits(result["rateLimits"])?.limits
                case .request(let id): try? await process.send(CodexWire.refusalLine(id: id))
                default: break
                }
            }
        }
        return nil
    }
}
