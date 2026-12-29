import BismuthAgents
import BismuthCore
import Foundation

/// Where an agent's program stands.
enum AgentStatus: Equatable {
    case checking, notInstalled, notSignedIn, ready

    /// The program is there, signed in or not.
    var isInstalled: Bool { self == .notSignedIn || self == .ready }
}

extension AgentKind {
    /// Whether a message can be steered into its running reply. The one place that says so, per agent.
    var offersSteer: Bool {
        switch self {
        case .claude, .codex: true
        }
    }
}

/// A limit that turned down a chat's reply, and whose it is.
struct ReachedLimit: Equatable {
    var kind: AgentKind
    var limit: AgentLimit
    /// The block of the failure that said so.
    var notice: String? = nil
    /// Ended by a report or a sign-out: only what happened is still said, without a time.
    var over = false
}

/// Makes a chat's connection to its agent; `resume` continues `ChatAgent.session`.
typealias MakeConversation = @MainActor (ChatAgent, _ resume: Bool) -> any AgentConversation

/// Stands where no program can be started.
actor UnavailableConversation: AgentConversation {
    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent> {
        AsyncStream {
            $0.yield(.failed(.notInstalled))
            $0.finish()
        }
    }

    func steer(_ message: AgentMessage) async -> Bool { false }
    func stop() async {}
    func close() async {}
}

/// Claude and Codex: the switch, the programs and which of them a chat uses.
extension AppModel {
    /// The short names Claude Code takes, so the rows follow new releases.
    private static let claudeModels = [("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable")]

    // MARK: - The switches

    /// Off: agent replies stop, their programs end and nothing is known about them any more. Agent chats stay readable.
    func setAgentsOn(_ on: Bool) {
        guard on != agentsOn else { return }
        agentsOn = on
        saveSetting { try await $0.setAgentsOn(on) }
        if on {
            Task { await refreshAgents() }
            return
        }
        endAgentCheck()
        agentStatus = [:]
        agentLimits = [:]
        agentLimitsChecked = [:]
        agentLimitsReported = [:]
        claudeReportsUsage = false
        claudeVersionAnswered = false
        limitsAttempted = [:]
        endReached { _ in true }
        codexNotesFile = nil
        for session in liveSessions where session.agent != nil {
            session.stop()
            session.closeConversation()
        }
    }

    /// Every agent conversation ends, with any reply it is writing: the next one is made with the new choice, once the
    /// program of the old one has gone.
    func setAgentWebSearch(_ on: Bool) {
        guard on != agentWebSearch else { return }
        agentWebSearch = on
        saveSetting { try await $0.setAgentWebSearch(on) }
        for session in liveSessions where session.agent != nil {
            session.stop()
            session.closeConversation()
        }
    }

    /// Remembers the models Codex reported, for its rows.
    func noteCodexModels(_ models: [AgentModel]) {
        guard models != codexModels else { return }
        codexModels = models
        saveSetting { try await $0.setCodexModels(models) }
    }

    // MARK: - The programs

    /// Made on first need, never with the switch off.
    var agentLauncher: AgentLauncher? {
        if launcher == nil, agentsOn { launcher = makeLauncher() }
        return launcher
    }

    /// Looks for the programs and asks whether they are signed in: on opening the picker, Settings or an agent chat. Calls
    /// made while one runs join it. Does nothing with the switch off.
    func refreshAgents() async {
        guard agentsOn, !isShuttingDown else { return }
        if let agentCheck { return await agentCheck.value }
        let generation = agentCheckGeneration
        let check = Task { await checkAgents(generation) }
        agentCheck = check
        await check.value
    }

    /// Outdates a running check: what it still finds is dropped. Cancelled, it ends the program it asked, and is waited for
    /// like a closing conversation, so a quit leaves none behind.
    func endAgentCheck() {
        agentCheckGeneration += 1
        if let limits = codexLimitsCheck {
            codexLimitsCheck = nil
            isCheckingCodexLimits = false
            limits.cancel()
            trackClosing { await limits.value }
        }
        if let limits = claudeLimitsCheck {
            claudeLimitsCheck = nil
            isCheckingClaudeLimits = false
            limits.cancel()
            trackClosing { await limits.value }
        }
        if let version = claudeVersionCheck {
            claudeVersionCheck = nil
            version.cancel()
            trackClosing { await version.value }
        }
        guard let check = agentCheck else { return }
        agentCheck = nil
        check.cancel()
        trackClosing { await check.value }
    }

    /// The programs are asked side by side, so neither one's rows wait for the other's answer.
    private func checkAgents(_ generation: Int) async {
        defer { if generation == agentCheckGeneration { agentCheck = nil } }
        guard generation == agentCheckGeneration else { return }
        // Codex sends these with every chat, so Settings says they are there. Only that: the files are never opened. An
        // override is sent instead of the other one.
        codexNotesFile = ["AGENTS.override.md", "AGENTS.md"].first {
            FileManager.default.fileExists(atPath: toolHome.appendingPathComponent(".codex/\($0)").path)
        }
        let launcher = agentLauncher
        let checks = offeredAgents.map { kind in Task { await checkAgent(kind, launcher, generation) } }
        // Cancelling this check ends the programs both of them asked.
        await withTaskCancellationHandler {
            for check in checks { await check.value }
        } onCancel: {
            for check in checks { check.cancel() }
        }
    }

    private func checkAgent(_ kind: AgentKind, _ launcher: AgentLauncher?, _ generation: Int) async {
        guard generation == agentCheckGeneration else { return }
        // A known program keeps its rows while it is asked again.
        if agentStatus[kind] == nil { agentStatus[kind] = .checking }
        var status = AgentStatus.notInstalled
        if let launcher, await launcher.locate(kind) != nil {
            guard generation == agentCheckGeneration else { return }
            // An unclear answer counts as ready: the reply itself says when a sign-in is missing.
            let signedIn = switch kind {
            case .claude: await ClaudeStatus.signedIn(launcher: launcher)
            case .codex: await CodexStatus.signedIn(launcher: launcher)
            }
            status = signedIn == false ? .notSignedIn : .ready
        }
        guard generation == agentCheckGeneration else { return }
        agentStatus[kind] = status
        // Asked on its own, so that a slow answer delays nothing else.
        if kind == .claude {
            if status == .ready, let launcher {
                askClaudeVersion(launcher, generation)
            } else if claudeReportsUsage {
                claudeReportsUsage = false
            }
        }
        // They belonged to a sign-in that is gone.
        if status != .ready {
            if agentLimits[kind] != nil { agentLimits[kind] = nil }
            if agentLimitsChecked[kind] != nil { agentLimitsChecked[kind] = nil }
            if agentLimitsReported[kind] != nil { agentLimitsReported[kind] = nil }
            limitsAttempted[kind] = nil
            endReached { $0 == kind }
        }
    }

    // MARK: - Limits

    /// The limits that still hold, none when the program has reported none.
    func limits(of kind: AgentKind, now: Date = Date()) -> [AgentLimit] {
        AgentLimits.current(agentLimits[kind] ?? [], now: now)
    }

    /// Writes only a real change: every write tells the chat list and the chats to read again.
    func setReached(_ reached: ReachedLimit?, of chat: UUID) {
        if agentLimitsReached[chat] != reached { agentLimitsReached[chat] = reached }
    }

    private func endReached(_ kind: (AgentKind) -> Bool) {
        markOver { kind($0.kind) }
    }

    private func markOver(where over: (ReachedLimit) -> Bool) {
        for (chat, reached) in agentLimitsReached where !reached.over && over(reached) {
            agentLimitsReached[chat]?.over = true
        }
    }

    func noteLimits(_ report: AgentLimitsReport, of kind: AgentKind, at date: Date = Date()) {
        guard agentsOn else { return }
        let kept = (agentLimits[kind] ?? []).filter { !report.removed.contains($0.name) }
        let next = report.full ? report.limits : AgentLimits.merge(kept, update: report.limits)
        // Only a real change is written, as with `setReached`.
        if !AgentLimits.same(agentLimits[kind] ?? [], next) { agentLimits[kind] = next }
        if report.full { agentLimitsChecked[kind] = date }
        let figures = report.limits.filter { $0.percent != nil }
        if report.full || !figures.isEmpty {
            let known = agentLimitsReported[kind] ?? [:]
            var reported = report.full ? [:] : known
            for limit in figures {
                // Only minutes are shown: within one, nothing is written, so nothing is drawn again.
                let old = known[limit.name]
                reported[limit.name] = old.map { Self.minute($0) == Self.minute(date) } == true ? old : date
            }
            if reported != known { agentLimitsReported[kind] = reported }
        }
        // Over: a window said to be allowed again, or one a full report shows below 100 %. Codex's full report also ends
        // a window it no longer has. Claude's may leave one out, or still show the refused one, so there a figure counts
        // only for a later window.
        let over = report.limits.filter { $0.endsRejection || (report.full && ($0.percent ?? 100) < 100) }
        markOver { reached in
            guard reached.kind == kind else { return false }
            let name = reached.limit.name
            if kind == .claude {
                return over.contains {
                    $0.name == name && ($0.endsRejection || Self.isLater($0.resetsAt, than: reached.limit.resetsAt))
                }
            }
            if report.full, !report.limits.contains(where: { $0.name == name }) { return true }
            return over.contains { $0.name == name }
        }
    }

    /// Clearly later: the two programs' times for one window differ by fractions of a second and more.
    private static func isLater(_ time: Date?, than other: Date?) -> Bool {
        guard let time, let other else { return false }
        return time.timeIntervalSince(other) > 60
    }

    private static func minute(_ date: Date) -> Int { Int((date.timeIntervalSinceReferenceDate / 60).rounded(.down)) }

    /// The limit that turned down the chat's last reply, until it starts again.
    func limitReached(of chat: UUID, now: Date = Date()) -> AgentLimit? {
        agentLimitsReached[chat].flatMap { $0.over ? nil : AgentLimits.current([$0.limit], now: now).first }
    }

    /// Whether the program can be asked for its limits without a reply.
    func canCheckLimits(_ kind: AgentKind) -> Bool {
        kind == .codex || claudeReportsUsage && !claudeUsageBlocked
    }

    /// Whether the settings page asks again by itself: it can be asked, no full report in the last five minutes, and no
    /// check that failed in them.
    func limitsAreStale(_ kind: AgentKind, now: Date = Date()) -> Bool {
        func old(_ date: Date?) -> Bool { date.map { abs(now.timeIntervalSince($0)) > 300 } ?? true }
        return agentsOn && agentStatus[kind] == .ready && canCheckLimits(kind) && old(agentLimitsChecked[kind])
            && old(limitsAttempted[kind])
    }

    func isCheckingLimits(_ kind: AgentKind) -> Bool {
        kind == .codex ? isCheckingCodexLimits : isCheckingClaudeLimits
    }

    func checkLimits(_ kind: AgentKind) async {
        switch kind {
        case .claude: await checkClaudeLimits()
        case .codex: await checkCodexLimits()
        }
    }

    /// Asks a Claude Code program started for this alone, never a chat's. Calls made while one runs join it. A check that
    /// can't tell leaves what was known, and one whose message may have reached a model is the last until Bismuth is
    /// restarted.
    func checkClaudeLimits() async {
        guard agentsOn, !isShuttingDown, agentStatus[.claude] == .ready, canCheckLimits(.claude) else { return }
        if let claudeLimitsCheck { return await claudeLimitsCheck.value }
        guard let launcher = agentLauncher else { return }
        isCheckingClaudeLimits = true
        limitsAttempted[.claude] = Date()
        let generation = agentCheckGeneration
        let check = Task {
            let answer = await ClaudeStatus.usage(launcher: launcher)
            // Whatever has happened meanwhile.
            if answer == .blocked { claudeUsageBlocked = true }
            guard generation == agentCheckGeneration else { return }
            claudeLimitsCheck = nil
            isCheckingClaudeLimits = false
            if answer == .unsupported { claudeReportsUsage = false }
            guard agentStatus[.claude] == .ready else { return }
            switch answer {
            case .limits(let limits): noteLimits(AgentLimitsReport(limits, full: true), of: .claude)
            // No report, or one without rows: it takes away nothing that is known.
            case .noLimits where !knowsClaudeLimits: noteLimits(AgentLimitsReport([], full: true), of: .claude)
            case .noLimits, .failed, .blocked, .unsupported: break
            }
        }
        claudeLimitsCheck = check
        await check.value
    }

    /// A figure or a refusal that still holds.
    private var knowsClaudeLimits: Bool {
        !limits(of: .claude).isEmpty || agentLimitsReached.values.contains {
            $0.kind == .claude && !$0.over && !AgentLimits.current([$0.limit]).isEmpty
        }
    }

    private func askClaudeVersion(_ launcher: AgentLauncher, _ generation: Int) {
        guard claudeVersionCheck == nil else { return }
        claudeVersionCheck = Task {
            let reports = await ClaudeStatus.reportsUsage(launcher: launcher)
            guard generation == agentCheckGeneration else { return }
            claudeVersionCheck = nil
            if !claudeVersionAnswered { claudeVersionAnswered = true }
            if claudeReportsUsage != reports { claudeReportsUsage = reports }
        }
    }

    /// Returns once a question about the installed Claude Code's version has its answer.
    func claudeVersionKnown() async { await claudeVersionCheck?.value }

    /// "Check now": asks a Codex program started for this alone. Calls made while one runs join it. A check that can't
    /// tell leaves what was known.
    func checkCodexLimits() async {
        guard agentsOn, !isShuttingDown else { return }
        if let codexLimitsCheck { return await codexLimitsCheck.value }
        guard let launcher = agentLauncher else { return }
        isCheckingCodexLimits = true
        limitsAttempted[.codex] = Date()
        let generation = agentCheckGeneration
        let check = Task {
            let limits = await CodexStatus.limits(launcher: launcher)
            guard generation == agentCheckGeneration else { return }
            codexLimitsCheck = nil
            isCheckingCodexLimits = false
            // Only a check that failed is waited out.
            guard let limits else { return }
            limitsAttempted[.codex] = nil
            noteLimits(AgentLimitsReport(limits, full: true), of: .codex)
        }
        codexLimitsCheck = check
        await check.value
    }

    // MARK: - Choosing

    /// The picker's online rows: the installed agents' models, none with the switch off.
    var agentRows: [ChatAgent] {
        guard agentsOn else { return [] }
        return offeredAgents.filter { agentStatus[$0]?.isInstalled == true }.flatMap { kind in
            switch kind {
            case .claude: Self.claudeModels.map { ChatAgent(kind: kind, model: $0.0, modelName: $0.1) }
            case .codex: codexRows
            }
        }
    }

    /// The models Codex reported. One plain row, where Codex chooses by itself, stands for them until it has, and stays
    /// above them while the open chat is on that choice: which model that is isn't known, so none of theirs is ticked.
    private var codexRows: [ChatAgent] {
        let models = codexModels.map { ChatAgent(kind: .codex, model: $0.id, modelName: $0.name) }
        let onItsOwn = current?.agent.map { $0.kind == .codex && $0.model.isEmpty } ?? false
        return models.isEmpty || onItsOwn ? [ChatAgent(kind: .codex, model: "", modelName: "")] + models : models
    }

    /// A tap on an online row. An unused chat takes the agent and a chat of the same agent goes on with the new model;
    /// anything else starts a new chat, which takes the unsent text and pictures.
    func choose(_ agent: ChatAgent) {
        guard agentsOn, let session = current else { return }
        pickerOpen = false
        if session.isUnused {
            session.setAgent(agent)
        } else if let now = session.agent, now.kind == agent.kind {
            guard now.model != agent.model else { return }
            var next = agent
            next.session = now.session
            session.setAgent(next)
        } else {
            moveToNewChat(agent)
        }
    }

    /// A local model was chosen: the window leaves an agent chat, the same way.
    func leaveAgentChat() {
        guard let session = current, session.agent != nil else { return }
        if session.isUnused { session.setAgent(nil) } else { moveToNewChat(nil) }
    }

    private func moveToNewChat(_ agent: ChatAgent?) {
        guard let old = current else { return }
        let fresh = newSession(by: .window)
        fresh.agent = agent
        // Open before the files move: a chat that is not open gets a draft row.
        current = fresh
        fresh.takeDraft(from: old)
        release(old.id, by: .window)
    }

    // MARK: - Conversations

    /// The real programs.
    func programConversation(_ agent: ChatAgent, resume: Bool) -> any AgentConversation {
        guard let agentLauncher else { return UnavailableConversation() }
        let kind = agent.kind
        // The main queue keeps the reports in the order they were made.
        let onLimits: @Sendable (AgentLimitsReport) -> Void = { [weak self] report in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteLimits(report, of: kind) } }
        }
        switch kind {
        case .claude:
            let session = agent.session.flatMap(UUID.init(uuidString:))
            let setup = ClaudeSetup(model: agent.model, session: session ?? UUID(), resume: resume && session != nil,
                                    webSearch: agentWebSearch)
            return ClaudeConversation(setup: setup, launcher: agentLauncher, onLimits: onLimits)
        case .codex:
            // The session is Codex's own name for the thread. Without a model, Codex chooses.
            return CodexConversation(model: agent.model, session: resume ? agent.session : nil, webSearch: agentWebSearch,
                                     launcher: agentLauncher, onLimits: onLimits)
        }
    }

    /// Closes a chat's conversation on its own; the task returns once the program is gone.
    @discardableResult
    func closeAgent(_ conversation: any AgentConversation, of chat: UUID) -> Task<Void, Never> {
        closingAgentChats[chat, default: 0] += 1
        return trackClosing { [self] in
            await conversation.close()
            closingAgentChats[chat, default: 1] -= 1
            if closingAgentChats[chat] == 0 { closingAgentChats[chat] = nil }
        }
    }

    /// Whether a program of this chat is still leaving.
    func isClosingAgent(of chat: UUID) -> Bool { closingAgentChats[chat] != nil }

    @discardableResult
    private func trackClosing(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            await work()
            closingConversations[id] = nil
        }
        closingConversations[id] = task
        return task
    }

    /// Waits for every close under way, up to `deadline` (a quit must not hang on a program).
    func waitForClosedConversations(until deadline: ContinuousClock.Instant? = nil) async {
        while !closingConversations.isEmpty, deadline.map({ ContinuousClock.now < $0 }) ?? true {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
