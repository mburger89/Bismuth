import BismuthCore
import Foundation

/// Whether a step may go on after the context was checked.
enum ContextOutcome: Equatable {
    case ready
    case stopped
    case cannotFit
}

/// A `/compact` waiting for the run it was typed in to reach a gap.
struct QueuedCompaction {
    var hint: String?
}

/// What a compaction needs from the chat, worked out off the main actor: the plan, the transcript in chunks and the card text.
struct SummaryInput: Sendable {
    var plan: CompactionPlan
    var chunks: [String]
    var droppedOldest: Bool
    var card: String?
    var previousSummary: String?
}

private enum CompactionResult {
    case done
    case stopped
    case nothingToCover
}

extension ChatSession {
    static let loopGuardNotice = "This step doesn't fit in the context even after compacting. Raise the context length or start a new chat."
    static let nothingToCompact = "Nothing to compact yet."
    /// Stands in for a step's request when a compaction is made outside a step.
    private static let noParams = GenerateParams(requestID: "", messages: [],
                                                 sampling: Sampling(temperature: 0, topP: 1, topK: 0, minP: 0), thinking: false)
    static let contextHintPrefix = "This chat keeps filling the context."

    // MARK: - /compact

    /// Compacts the chat now. Between runs this starts a run of its own (Stop works on it); during a run the request waits for
    /// the next gap between steps, or the end of the run. Returns the line to show when there is nothing to compact.
    public func compact(hint: String?) -> String? {
        // A summary is written by the local model, which an agent chat never reaches.
        if let unavailableLine { return unavailableLine }
        let cleaned = hint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let queued = QueuedCompaction(hint: cleaned?.isEmpty == false ? cleaned : nil)
        if isGenerating {
            queuedCompaction = queued
            return nil
        }
        guard hasSomethingToCompact else { return Self.nothingToCompact }
        queuedCompaction = queued
        startRun(pushes: false) { await $0.runCompactionOnly() }
        return nil
    }

    /// A quick check on the main actor: whether enough has been said and done since the last compaction that one could cover
    /// something. The planner decides for real, off the main actor.
    private var hasSomethingToCompact: Bool {
        guard let request = log.blocks.lastIndex(where: { if case .user = $0 { true } else { false } }) else { return false }
        let covered = CompactionPlanner.coveredIDs(of: newestRecord?.covered ?? [], in: log.blocks)
        var count = 0
        for (index, block) in log.blocks.enumerated() where index != request && !covered.contains(block.id) {
            switch block {
            case .user, .assistantText, .tool: count += 1
            case .thinking, .notice, .compaction: break
            }
        }
        return count >= 2
    }

    func takeQueuedCompaction() -> QueuedCompaction? {
        defer { queuedCompaction = nil }
        return queuedCompaction
    }

    /// The run that `compact` starts between runs.
    private func runCompactionOnly() async {
        defer { finishReply() }
        guard let app else { return }
        _ = await takeEngineTurn(app)
        if stopRequested { log.appendNotice(.info, stoppedNotice); return }
        guard let queued = takeQueuedCompaction() else { return }
        var scratch = ToolTurn()
        guard let model = await modelForCompaction(app, reportingFailure: true) else { return }
        var none = Self.noParams
        var noTools: [ToolSpec] = []
        let outcome = await prepareContext(turn: &scratch, tools: &noTools, trigger: .manual, hint: queued.hint, params: &none, app: app,
                                           model: model)
        if outcome == .stopped { log.appendNotice(.info, stoppedNotice) }
        await runQueuedCompactionAfterRun(app: app)
    }

    /// A `/compact` typed in the last moments of a run runs once the run is over.
    func runQueuedCompactionAfterRun(app: AppModel) async {
        guard let queued = takeQueuedCompaction(), !stopRequested else { return }
        if claimPaused {
            claimPaused = false
            _ = await takeEngineTurn(app, atFront: true)
        }
        guard !stopRequested, let model = await modelForCompaction(app, reportingFailure: false) else { return }
        var scratch = ToolTurn()
        var none = Self.noParams
        var noTools: [ToolSpec] = []
        let outcome = await prepareContext(turn: &scratch, tools: &noTools, trigger: .manual, hint: queued.hint, params: &none, app: app,
                                           model: model)
        if outcome == .stopped { log.appendNotice(.info, stoppedNotice) }
        await runQueuedCompactionAfterRun(app: app)
    }

    /// The chosen model with the engine ready, for a compaction that is not part of a step. Nil when it cannot be.
    private func modelForCompaction(_ app: AppModel, reportingFailure: Bool) async -> ModelEntry? {
        guard let chosen = resolvedModel(app) else {
            if reportingFailure { log.failReply("Choose a model first.") }
            return nil
        }
        if let reason = app.unavailableReason(chosen) {
            if reportingFailure { log.failReply(reason) }
            return nil
        }
        if let failure = await app.ensureLoaded(chosen, notify: self) {
            if reportingFailure { log.failReply(failure) }
            return nil
        }
        return resolvedModel(app) ?? chosen
    }

    // MARK: - Before a step

    /// Turns the outcome of `prepareContext` into what the step loop returns: nil to go on, else whether the loop continues.
    func contextEnd(_ outcome: ContextOutcome) -> Bool? {
        switch outcome {
        case .ready:
            return nil
        case .stopped:
            requestID = nil
            log.appendNotice(.info, stoppedNotice)
            return false
        case .cannotFit:
            requestID = nil
            endedOnLimit = true
            return false
        }
    }

    /// Makes sure the next generate fits, compacting first when it would not.
    ///
    /// For `.auto` the prompt is estimated first and nothing happens while it fits. `.manual` and `.contextFull` always
    /// compact. `params` is the request the step is about to send; after a compaction it is built again (except for
    /// `.contextFull`, where the step starts over). A compaction is never made twice with no step finished between them.
    func prepareContext(turn: inout ToolTurn, tools: inout [ToolSpec], trigger: CompactionTrigger, hint: String? = nil,
                        params: inout GenerateParams, app: AppModel, model: ModelEntry) async -> ContextOutcome {
        let contextLength = app.imageContextLength
        if trigger == .auto {
            guard contextLength > 0 else { return .ready }
            let estimate = await estimatePrompt(params, tools: tools, model: model, contextLength: contextLength)
            if !PromptEstimate.needsCompaction(estimate, contextLength: contextLength) { return .ready }
        }
        if trigger != .manual, turn.compactedSinceStep {
            log.appendNotice(.info, Self.loopGuardNotice)
            return .cannotFit
        }
        switch await compactNow(trigger: trigger, hint: hint, tools: tools, app: app, model: model, contextLength: contextLength) {
        case .stopped:
            return .stopped
        case .nothingToCover:
            if trigger == .manual {
                log.appendNotice(.info, Self.nothingToCompact)
                return .ready
            }
            log.appendNotice(.info, Self.loopGuardNotice)
            return .cannotFit
        case .done:
            break
        }
        if trigger != .manual { turn.compactedSinceStep = true }
        // The chat has a compaction now, so `recall` is offered from this step on (a chat with no tools offers none).
        if !tools.isEmpty, !tools.contains(where: { $0.name == Recall.spec.name }) { tools.append(Recall.spec) }
        guard trigger != .contextFull else { return .ready }
        if !params.requestID.isEmpty {
            params = await generateParams(requestID: params.requestID, tools: tools)
            if stopRequested || Task.isCancelled { return .stopped }
        }
        guard trigger == .auto else { return .ready }
        let after = await estimatePrompt(params, tools: tools, model: model, contextLength: contextLength)
        if PromptEstimate.needsCompaction(after, contextLength: contextLength) {
            log.appendNotice(.info, Self.loopGuardNotice)
            return .cannotFit
        }
        return .ready
    }

    // MARK: - The estimate

    var newestCompactionID: String? {
        for block in log.blocks.reversed() {
            if case .compaction(let id, _) = block { return id }
        }
        return nil
    }

    var newestRecord: CompactionRecord? {
        for block in log.blocks.reversed() {
            if case .compaction(_, let record) = block { return record }
        }
        return nil
    }

    /// What the engine's token count included besides the chat: the tools, the system prompt and the model.
    func promptFingerprint(tools: [ToolSpec], toolsChars: Int, model: ModelEntry) -> Int {
        let names = tools.map(\.name).joined(separator: ",") + ":\(toolsChars)"
        return PromptEstimate.fingerprint(toolsText: names, systemPrompt: effectiveSystemPrompt(app.flatMap { resolvedSettings($0) }?.systemPrompt ?? ""), modelID: model.id)
    }

    /// The tokens the prompt in `params` will take, plus room for the reply. Cheap work stays here: the engine's last count plus
    /// what was added since. A whole recount of a long chat runs off the main actor.
    private func estimatePrompt(_ params: GenerateParams, tools: [ToolSpec], model: ModelEntry, contextLength: Int) async -> Int {
        let toolsChars = PromptEstimate.toolsChars(tools)
        let fingerprint = promptFingerprint(tools: tools, toolsChars: toolsChars, model: model)
        let compactionID = newestCompactionID
        let blockCount = log.blocks.count
        let known = promptBaseline
        let messages = params.messages
        let card = params.taskCard
        var imageCosts = app?.currentImageCosts ?? ImageCosts()
        imageCosts.estimated = lastImageContext?.costs.estimated ?? [:]
        if let known, known.baseline.compactionID == compactionID, known.baseline.fingerprint == fingerprint,
           blockCount >= known.baseline.blockCount {
            return PromptEstimate.estimate(messages: messages, newMessagesFrom: known.messageCount, baseline: known.baseline,
                                           toolsChars: toolsChars, card: card, compactionID: compactionID, blockCount: blockCount,
                                           contextLength: contextLength, fingerprint: fingerprint, imageCosts: imageCosts)
        }
        return await Task.detached {
            PromptEstimate.estimate(messages: messages, newMessagesFrom: nil, baseline: nil, toolsChars: toolsChars, card: card,
                                    compactionID: compactionID, blockCount: blockCount, contextLength: contextLength,
                                    fingerprint: fingerprint, imageCosts: imageCosts)
        }.value
    }

    /// Updates the ring's and the status figures after a chat generate: the window's fill, and the reply's speed so far. Each is set
    /// only when it changes, so they redraw only when a shown value does.
    func noteStatus(_ result: GenerateResult?) {
        guard let result else { return }
        if let percent = ReplyMeter.contextPercent(promptTokens: result.promptTokens, contextLength: app?.imageContextLength ?? 0),
           percent != contextPercent {
            contextPercent = percent
        }
        if result.promptTokens > 0 {
            contextUsed = result.promptTokens
            let figure = ContextFigure(used: result.promptTokens, length: app?.imageContextLength ?? 0)
            if figure.length > 0, figure != contextFigure { contextFigure = figure }
        }
        lastGeneratedTokens = result.generatedTokens
        replyMeter.add(result)
        if let speed = replyMeter.tokensPerSecond, speed != replySpeed { replySpeed = speed }
    }

    /// Keeps what the engine counted for a finished generate, for the next estimate.
    func noteBaseline(_ result: GenerateResult?, params: GenerateParams, tools: [ToolSpec], model: ModelEntry, blockCount: Int,
                      compactionID: String?) {
        guard let result, result.stopReason == .endOfText || result.stopReason == .maxTokens, result.promptTokens > 0 else { return }
        let fingerprint = promptFingerprint(tools: tools, toolsChars: PromptEstimate.toolsChars(tools), model: model)
        let baseline = PromptBaseline(promptTokens: result.promptTokens, blockCount: blockCount, cardChars: params.taskCard?.count ?? 0,
                                      compactionID: compactionID, fingerprint: fingerprint)
        promptBaseline = (baseline, params.messages.count)
    }

    /// What the next prompt carries besides the chat, as the planner counts it: the tools (with `recall`, offered from the
    /// compaction on), the system prompt with the catalogue, and the live card.
    func fixedPromptTokens(tools: [ToolSpec], systemPrompt: String, contextLength: Int) -> Int {
        let sentTools = tools.isEmpty || tools.contains(where: { $0.name == Recall.spec.name }) ? tools : tools + [Recall.spec]
        return PromptEstimate.fixedTokens(
            toolsChars: PromptEstimate.toolsChars(sentTools), systemPrompt: effectiveSystemPrompt(systemPrompt),
            cardChars: liveCardText(contextLength: contextLength)?.count ?? 0)
    }

    // MARK: - Compacting

    /// Plans, writes the summary and appends the compaction block. Nothing is kept when Stop comes first.
    private func compactNow(trigger: CompactionTrigger, hint: String?, tools: [ToolSpec], app: AppModel, model: ModelEntry,
                            contextLength: Int) async -> CompactionResult {
        isCompacting = true
        // The bar says what goes on.
        hideWorking()
        rawCompactionProgress = 0
        compactionProgress = 0
        let mainRequest = requestID
        defer {
            isCompacting = false
            compactionProgress = nil
            requestID = mainRequest
        }
        let settings = resolvedSettings(app) ?? ModelSettings.defaults(for: nil)
        let length = contextLength > 0 ? contextLength : settings.contextLength
        let blocks = log.blocks
        let card = cardState.current
        // What the next prompt carries besides the chat: the tools (with `recall`, offered from the compaction on), the system
        // prompt and the live card. The planner keeps the prompt after the compaction under its target with these counted.
        let fixed = fixedPromptTokens(tools: tools, systemPrompt: settings.systemPrompt, contextLength: length)
        let pictures = await plannerPictureCost(app: app)
        let input = await Task.detached {
            Self.summaryInput(blocks: blocks, card: card, contextLength: length, fixedTokens: fixed, pictureCost: pictures)
        }.value
        if stopRequested { return .stopped }
        guard let input else { return .nothingToCover }

        let cap = CompactionPlanner.summaryCapTokens(contextLength: length)
        var summary = input.previousSummary
        var failed = input.chunks.isEmpty
        var droppedLoad = false
        let pieces = Double(max(1, input.chunks.count))
        for (done, chunk) in input.chunks.enumerated() {
            if stopRequested { return .stopped }
            summaryCounter += 1
            let request = "\(id.uuidString.prefix(8))-c\(summaryCounter)"
            requestID = request
            let messages = SummaryRequest.messages(chunk: chunk, previousSummary: summary, card: input.card, hint: hint,
                                                   capTokens: cap, droppedOldest: input.droppedOldest)
            let params = SummaryRequest.params(requestID: request, messages: messages, base: settings.sampling, contextLength: length)
            var raw = ""
            var finished: GenerateResult?
            do {
                for try await batch in await app.engine.generateBatches(params) {
                    for event in batch {
                        switch event {
                        case .text(let piece):
                            raw += piece
                            let written = Double(CompactionPlanner.tokens(chars: raw.utf8.count)) / Double(max(1, cap))
                            noteCompactionProgress((Double(done) + min(1, written)) / pieces)
                        case .finished(let result): finished = result
                        }
                    }
                }
            } catch {
                if stopRequested { return .stopped }
                if case .rpc(let rpc)? = error as? EngineError, rpc.code == EngineErrorCode.engineNeedsReload {
                    app.engineDidStop()
                    droppedLoad = true
                }
                failed = true
                break
            }
            if stopRequested { return .stopped }
            guard let finished, finished.stopReason == .endOfText || finished.stopReason == .maxTokens,
                  let accepted = SummaryRequest.accept(raw, capTokens: cap) else {
                failed = true
                break
            }
            summary = accepted
            noteCompactionProgress(Double(done + 1) / pieces)
        }

        // The engine dropped the broken load: load the model again here, so the step that follows does not meet the error.
        if droppedLoad { _ = await app.ensureLoaded(model, notify: self) }

        let record = CompactionRecord(summary: failed ? SummaryRequest.failedSummary(keeping: summary) : (summary ?? SummaryRequest.standIn),
                                      summarySkipped: failed, covered: input.plan.covered, clipped: input.plan.clipped,
                                      coveredSteps: input.plan.coveredSteps, trigger: trigger, hint: hint,
                                      modelName: model.displayName, at: Date())
        log.appendCompaction(record)
        promptBaseline = nil
        app.persist(self)
        noteCompaction(model: model, app: app)
        if contextPercent != nil { contextPercent = nil }
        contextUsed = nil
        contextFigure = nil
        contextMarks.reset()
        return .done
    }

    /// Takes the compaction's finer progress: it never goes back, and the observed value moves only when it gained 0.01.
    private func noteCompactionProgress(_ value: Double) {
        rawCompactionProgress = max(rawCompactionProgress, min(1, value))
        if rawCompactionProgress - (compactionProgress ?? 0) >= 0.01 || (rawCompactionProgress >= 1 && compactionProgress != 1) {
            compactionProgress = rawCompactionProgress
        }
    }

    /// The plan and what the summary request is built from. A pure function of the chat, run off the main actor.
    nonisolated private static func summaryInput(blocks: [ChatBlock], card: TaskCard, contextLength: Int,
                                                 fixedTokens: Int, pictureCost: ((ChatBlock) -> Int)? = nil) -> SummaryInput? {
        guard let plan = CompactionPlanner.plan(blocks: blocks, contextLength: contextLength, fixedTokens: fixedTokens,
                                                pictureCost: pictureCost) else { return nil }
        let (chunks, dropped) = SummaryRequest.transcript(blocks: blocks, coveredIDs: plan.coveredIDs, contextLength: contextLength)
        // The card as it will stand after this compaction: the live part and the pinned part, which together fit the budget the
        // chunk size was worked out for.
        let facts = TaskFacts.facts(from: blocks, covering: plan.covered)
        let parts = [TaskCardRenderer.renderLive(card, contextLength: contextLength),
                     TaskCardRenderer.renderPinned(card, facts: facts, contextLength: contextLength,
                                                  toolsInUse: MCPToolsInUse.names(blocks, ranges: plan.covered, inside: true))].compactMap { $0 }
        var previous: String?
        for block in blocks.reversed() {
            if case .compaction(_, let record) = block {
                previous = SummaryRequest.withoutStandIn(record.summary)
                break
            }
        }
        return SummaryInput(plan: plan, chunks: chunks, droppedOldest: dropped,
                            card: parts.isEmpty ? nil : parts.joined(separator: "\n"), previousSummary: previous)
    }

    // MARK: - The context hint

    /// After the third compaction in ten steps, says once that a longer context would fit, when it would.
    private func noteCompaction(model: ModelEntry, app: AppModel) {
        compactionSteps.append(generateSteps)
        compactionSteps = compactionSteps.filter { $0 > generateSteps - 10 }
        guard compactionSteps.count >= 3,
              !log.blocks.contains(where: { if case .notice(_, _, let text) = $0 { text.hasPrefix(Self.contextHintPrefix) } else { false } }),
              app.longerContextFits(model) else { return }
        log.appendNotice(.info, "\(Self.contextHintPrefix) \(model.displayName) has room for a longer one — raise it in model settings.")
    }
}
