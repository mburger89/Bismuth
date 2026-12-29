import BismuthCore
import Foundation

/// Reading the next turn's prompt in the background (hybrid GGUF models only). After a reply that made tool calls, a model
/// whose cache can only go back to a checkpoint must read the whole chat again on the user's next message, because its
/// template stops writing earlier assistant turns the way they were generated. Reading it right after the reply moves that
/// out of the wait.
///
/// What a read-ahead decision looks at: plain facts, so the rule can be tested alone.
struct ReadAheadFacts: Equatable {
    var replyFinishedNormally = false
    var toolCallsThisRun = 0
    var modelIsGGUF = false
    /// The prompt tokens of the chat's last generate (nil when unknown or after a compaction).
    var lastPromptTokens: Int?
    var queuedMessages = 0
    /// Someone holds or waits for the engine.
    var engineBusy = false
    /// The next turn would compact the chat before it sends.
    var nextTurnCompacts = false
    var lowPowerMode = false
    var thermalState: ProcessInfo.ThermalState = .nominal
}

enum ReadAheadRule {
    /// Shorter chats are cheap to read again; only longer ones are worth the GPU time.
    static let minimumPromptTokens = 2_000
    /// What a short new message adds to the next prompt when judging whether it would compact first.
    static let newMessageAllowance = 300

    /// The user's decision: allowed on battery, never in Low Power Mode, not when the Mac runs hot.
    static func shouldRead(_ f: ReadAheadFacts) -> Bool {
        f.replyFinishedNormally && f.toolCallsThisRun > 0 && f.modelIsGGUF
            && (f.lastPromptTokens ?? 0) >= minimumPromptTokens
            && f.queuedMessages == 0 && !f.engineBusy && !f.nextTurnCompacts
            && !f.lowPowerMode && f.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
}

/// The read-ahead's own text. It exists only so the engine puts its checkpoint inside the shared history, before where the
/// next message and card will go; no reply is ever made from it.
enum ReadAhead {
    static let placeholderMessage = "."
    static let placeholderCard = "[prefill]"
}

/// The read in flight: its request, its place in the turn line, and whether it was told to stop.
struct ReadAheadRun {
    let requestID: String
    let holder: UUID
    var stopAsked = false
    var task: Task<Void, Never>?
}

extension ChatSession {
    /// What the rule looks at, for the reply that just ended.
    func readAheadFacts(app: AppModel) -> ReadAheadFacts {
        var facts = ReadAheadFacts()
        facts.replyFinishedNormally = lastOutcome == .finished && !isGenerating
        facts.toolCallsThisRun = toolCallsThisRun
        // The window's model is the one that is loaded (an API client may have loaded another), and it is a GGUF.
        facts.modelIsGGUF = app.currentModel?.format == .gguf && app.loadedModelID == app.currentModel?.id
        facts.lastPromptTokens = contextUsed
        facts.queuedMessages = queue.isEmpty ? 0 : 1
        facts.engineBusy = app.turnLine.current != nil || !app.turnLine.waiting.isEmpty
            || app.loadState != .idle || app.draining || app.queuedLoad != nil
        let contextLength = app.imageContextLength
        if let used = contextUsed, contextLength > 0 {
            // The next prompt holds this one, the reply and a short new message; compaction is judged as a send judges it.
            let next = used + lastGeneratedTokens + ReadAheadRule.newMessageAllowance
            facts.nextTurnCompacts = PromptEstimate.needsCompaction(
                next + PromptEstimate.replyReserve(contextLength: contextLength), contextLength: contextLength)
        }
        facts.lowPowerMode = app.isLowPowerMode()
        facts.thermalState = app.thermalState()
        return facts
    }
}

extension AppModel {
    /// Called when a chat's run is over and nothing queued started. Starts a read of the next turn's prompt when the rule says so.
    /// True when it did: the read then says that the turn is over.
    @discardableResult
    func considerReadAhead(_ session: ChatSession) -> Bool {
        guard readAhead == nil, !isShuttingDown, session.agent == nil else { return false }
        guard ReadAheadRule.shouldRead(session.readAheadFacts(app: self)) else { return false }
        let id = UUID()
        let holder = EngineTurnLine.Holder(id: id, label: "Read-ahead", isChat: true)
        guard turnLine.takeBackground(holder, onStop: { [weak self] in self?.stopReadAhead() }) else { return false }
        session.turnOpen = false
        let chatID = session.id
        readAheadStarted += 1
        let requestID = "\(session.id.uuidString.prefix(8))-read-\(readAheadStarted)"
        readAhead = ReadAheadRun(requestID: requestID, holder: id)
        let tools = session.lastSentTools
        readAhead?.task = Task { @MainActor [weak self, weak session] in
            await self?.runReadAhead(session: session, chatID: chatID, tools: tools, requestID: requestID, holder: id)
        }
        watchPowerState()
        return true
    }

    /// Asks the read to stop; it ends by itself within about one micro-batch and gives the turn up. Never waits.
    func stopReadAhead() {
        guard var run = readAhead, !run.stopAsked else { return }
        run.stopAsked = true
        readAhead = run
        let requestID = run.requestID
        Task { await engine.cancel(requestID: requestID) }
    }

    /// Low Power Mode may turn on at any time: a read in flight stops.
    func lowPowerModeChanged() {
        if isLowPowerMode() { stopReadAhead() }
    }

    private func watchPowerState() {
        guard powerObserver == nil else { return }
        powerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lowPowerModeChanged() }
        }
    }

    private func finishReadAhead(holder: UUID) {
        readAhead = nil
        if let observer = powerObserver {
            NotificationCenter.default.removeObserver(observer)
            powerObserver = nil
        }
        turnLine.release(holder)
    }

    private func runReadAhead(session: ChatSession?, chatID: UUID, tools: [ToolSpec], requestID: String, holder: UUID) async {
        defer { finishReadAhead(holder: holder) }
        if let session { await readNextPrompt(session, tools: tools, requestID: requestID) }
        // However the read went. Said while the read still holds the engine, so it goes before the next reply's request.
        await endTurn(chatID: chatID)
    }

    private func readNextPrompt(_ session: ChatSession, tools: [ToolSpec], requestID: String) async {
        // The same builder as a real next turn, so the engine's checkpoint lands where the next turn will share the text.
        var params = await session.generateParams(requestID: requestID, tools: tools, readOnly: true)
        // A send, a switch or a quit may have come while the request was built (pictures are scaled off the main actor).
        guard readAhead?.stopAsked == false, !isShuttingDown, !isLowPowerMode() else { return }
        params.messages.append(WireMessage(role: "user", content: ReadAhead.placeholderMessage))
        params.taskCard = ReadAhead.placeholderCard
        params.prefillOnly = true
        do {
            for try await batch in await engine.generateBatches(params) { _ = batch }
        } catch {
            // Silent: the next turn then works as it does today. A dropped model or a dead helper is noted as a reply would.
            switch error as? EngineError {
            case .crashed?, .restartLimit?: engineDidStop()
            case .rpc(let rpc)? where rpc.code == EngineErrorCode.engineNeedsReload: engineDidStop()
            default: break
            }
            Self.log.debug("read-ahead ended with an error")
        }
    }
}
