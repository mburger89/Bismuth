import BismuthBrowse
import BismuthCore
import Foundation
import Observation

/// One open chat: owns the log and the UI state, streams replies through the engine, and hands the chat to the app to save after each
/// finished reply (never per token).
@MainActor @Observable
public final class ChatSession: ChatHost {
    public let id: UUID
    let createdAt: Date
    public internal(set) var log: ChatLog {
        didSet {
            refreshCardFacts()
            if log.journaling { onLogChange?() }
        }
    }
    /// Called after each change to the log while a terminal is attached (the log's journal is on); nil otherwise.
    @ObservationIgnored var onLogChange: (() -> Void)?
    /// The generate step the running reply is on (1 for the first); 0 when no reply runs. The terminal's chat list shows it.
    @ObservationIgnored private(set) var toolSteps = 0
    /// The card panel's fact rows; made again only when the log's tool blocks change.
    public private(set) var cardFacts: [CardFactRow] = []
    /// Every fact of the chat, oldest first, made with `cardFacts`; the live card shows the newest.
    @ObservationIgnored private var chatFacts: [TaskFact] = []
    /// How this run's MCP tools reach the model, chosen at the run's first step and held until it ends.
    @ObservationIgnored var currentOffer: ToolOffer?
    /// The names of the tools the latest step sent to the engine.
    @ObservationIgnored var sentToolNames: Set<String> = []
    /// Servers a `find_tools` call has started listing and that haven't finished.
    @ObservationIgnored var findRefreshing: Set<UUID> = []
    @ObservationIgnored private var factsRevision = -1
    /// The `read_file` reads made in this session that worked: the block and the file's stamp then. A read of the same part of
    /// an unchanged file gets a note saying so. Not saved; a reload starts it empty.
    @ObservationIgnored var fileReads: [RepeatRead.Key: (blockID: String, stamp: RepeatRead.Stamp)] = [:]
    /// The newest read of each file (by resolved path) that returned the whole file. Any later read of it, whatever its range,
    /// is a repeat while the file is unchanged.
    @ObservationIgnored var wholeFileReads: [String: (blockID: String, stamp: RepeatRead.Stamp)] = [:]
    public private(set) var isGenerating = false
    /// The messages waiting behind the running reply; sent as one message when it ends.
    public private(set) var queue = MessageQueue()
    /// True from Stop until the reply has settled (a load or a cancel can take a moment).
    public private(set) var isStopping = false
    /// Who started the reply that is running (or ran last): the window, or a phone connection.
    public internal(set) var startedBy: SessionHolder = .window
    /// The model that produced the latest reply in this chat; saved as the record's model.
    private(set) var lastReplyModelID: String?
    /// Why the last save failed, nil while saves work. The sidebar's warning icon reads the app's flag; this drives the notice.
    private(set) var saveFailure: String?
    @ObservationIgnored private var saveNoticeShown = false
    @ObservationIgnored private var saveNoticePending = false
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private var markedFirstToken = false
    public let ui = ChatUIState()
    /// The chat's task card and the snapshots that roll it back. Saved with the chat.
    public internal(set) var cardState = TaskCardState()
    /// The state from before the last `clearTask`, kept for the session.
    private var clearedState: TaskCardState?
    /// The state right after that clear; the undo stands only while the card is still exactly this.
    private var stateAfterClear: TaskCardState?
    /// The pinned part of the card for the newest compaction, kept until a compaction or the context length changes.
    @ObservationIgnored private var pinnedCache: (key: PinnedKey, text: String?)?

    private struct PinnedKey: Equatable {
        var compactionID: String
        var contextLength: Int
    }
    /// This chat's permission level; nil follows the global level. Saved with the chat.
    public var permissionLevel: PermissionLevel? {
        didSet { if permissionLevel != oldValue { app?.persist(self) } }
    }

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var replyTask: Task<Void, Never>?
    @ObservationIgnored var requestID: String?
    @ObservationIgnored private var requestCounter = 0
    @ObservationIgnored var stopRequested = false
    /// Tests slow the step between choosing a request id and sending it (image scaling) with this.
    @ObservationIgnored var paramsDelay: Duration?
    /// Tool calls waiting for the user, by block id.
    @ObservationIgnored var approvals: [String: CheckedContinuation<ToolApproval, Never>] = [:] {
        didSet { if approvals.isEmpty != oldValue.isEmpty { app?.approvalsChanged(id, waiting: !approvals.isEmpty) } }
    }
    /// Why the current or last run was stopped; nil while it ran to its end. The first Stop wins.
    public enum StopOrigin: Sendable { case user, modelSwitch, shutdown }
    public private(set) var lastStopOrigin: StopOrigin?
    /// The run ended because the context was full or the tool-step limit was reached (push counts it as stopped).
    @ObservationIgnored var endedOnLimit = false
    /// Whether the current run was started from a phone, decided when it started (the phone may drop its connection later).
    @ObservationIgnored private(set) var startedFromPhone = false
    /// Whether the current run's ending is pushed; a compaction on its own is not.
    @ObservationIgnored private var pushesOnEnd = true
    /// How the run that just ended is pushed; held until the queue has had its turn (no push when it starts the next reply).
    @ObservationIgnored private var pendingPush: ReplyOutcome?
    /// The notice block of the loop pause the reply is held in; nil while it runs. Changes only when a pause starts or ends.
    public internal(set) var pausedNoticeID: String?
    /// The wait of a paused reply; Continue, a steer and every stop resume it.
    @ObservationIgnored var loopPause: CheckedContinuation<LoopPauseChoice, Never>?
    /// An answer that came while the pause was between two waits; the next wait takes it.
    @ObservationIgnored var loopPauseEarly: LoopPauseChoice?
    /// The running tool, so Stop can cancel it.
    @ObservationIgnored var toolTask: Task<ToolOutput, any Error>?
    /// The tool block that is running now. Calls in one chat run one at a time, so a queue for the browser belongs to it.
    @ObservationIgnored var runningToolBlockID: String?
    /// True while this reply has given up the engine for a tool call.
    @ObservationIgnored var claimPaused = false
    /// True while the step's generate is streaming, so a steer can cut it.
    @ObservationIgnored private var streamingGenerate = false
    /// A steer asked to cut the streaming generate; it is not a Stop.
    @ObservationIgnored private var steerCutRequested = false
    /// The text watch cut the streaming generate because the model repeats itself; it is not a Stop either.
    @ObservationIgnored private var repeatCutRequested = false
    /// True once the chat is being deleted: nothing may be queued or sent from here on.
    @ObservationIgnored private var discarding = false
    /// Test hook: runs just before a call that must ask opens its approval prompt.
    @ObservationIgnored var beforeApproval: (@MainActor () -> Void)?
    /// Test hook: runs after the step is marked streaming and before the generate is asked for.
    @ObservationIgnored var beforeGenerate: (@MainActor () -> Void)?
    /// An id no other chat of the app has used for a queued message (nil without an app: the queue numbers its own).
    private func nextQueueID() -> String? { app?.nextQueueID() }
    /// This run's place in the engine turn line, and whether it has the turn now.
    @ObservationIgnored var turnID = UUID()
    @ObservationIgnored var holdsTurn = false
    /// The label of the non-chat holder (an API client) this chat waits behind; nil otherwise. The chat shows `Waiting for <client>…`.
    public var waitingFor: String? {
        guard let line = app?.turnLine, let holder = line.current, !holder.isChat,
              line.waiting.contains(where: { $0.id == turnID }) else { return nil }
        return holder.label
    }

    /// Waits for the engine turn. False when Stop withdrew the run first.
    func takeEngineTurn(_ app: AppModel, atFront: Bool = false) async -> Bool {
        guard !stopRequested else { holdsTurn = false; return false }
        let got = await app.turnLine.take(EngineTurnLine.Holder(id: turnID, label: "Chat", isChat: true), atFront: atFront)
        holdsTurn = got && app.turnLine.current?.id == turnID
        return got
    }

    /// Lets go of the engine while a tool call waits for approval or runs.
    func releaseEngineTurn(_ app: AppModel) {
        holdsTurn = false
        app.turnLine.release(turnID)
    }
    /// True while a compaction runs (its summary is being written); the status line reads "Compacting…".
    public internal(set) var isCompacting = false
    /// How far the running compaction is, 0 to 1, in steps of at least 0.01; nil when none runs.
    public internal(set) var compactionProgress: Double?
    /// How full the model's window was at the last generate, in whole percent; nil until one reports it and after a compaction.
    public internal(set) var contextPercent: Int?
    /// The last finished reply's decode speed in tokens per second; nil before the first reply of this session.
    public internal(set) var replySpeed: Int?
    /// The running reply's speed so far, over its generates.
    @ObservationIgnored var replyMeter = ReplyMeter()
    /// The status line: the chosen model's name (the title bar's), the window's fill and the reply speed.
    public var status: ChatStatus {
        ChatStatus(modelName: app?.currentModel?.displayName, contextPercent: contextPercent, tokensPerSecond: replySpeed)
    }

    /// The status line's model item does what the title bar's button does on open.
    public func openModelPicker() {
        guard let app else { return }
        app.pickerOpen = true
        Task { await app.refreshModels() }
    }
    /// The finer value behind `compactionProgress`; not observed, so a token never re-renders anything.
    @ObservationIgnored var rawCompactionProgress = 0.0
    /// What the engine reported for the last finished generate, and how many messages that prompt held.
    @ObservationIgnored var promptBaseline: (baseline: PromptBaseline, messageCount: Int)?
    /// A `/compact` typed during a run: it runs before the next generate, or right after the run.
    @ObservationIgnored var queuedCompaction: QueuedCompaction?
    /// Generates started in this session, and the generate each compaction came before (for the context hint).
    @ObservationIgnored var generateSteps = 0
    @ObservationIgnored var compactionSteps: [Int] = []
    /// Summary requests made so far; makes their request ids unique.
    @ObservationIgnored var summaryCounter = 0
    /// Used before any model is chosen (there are no per-model settings to hold the toggle yet).
    private var fallbackThinking = true
    /// The model chosen when the run started, kept until it ends so removing its place from the list does not end the run.
    @ObservationIgnored var runModel: ModelEntry?

    /// The model this run uses: the chosen one, or, once its entry left the list while it is still chosen, the one the run started with.
    func resolvedModel(_ app: AppModel) -> ModelEntry? {
        if let current = app.currentModel { return current }
        guard let kept = runModel, app.selectedModelID == kept.id else { return nil }
        return kept
    }

    /// The settings of the model this run uses (those of the kept entry too), nil with no model.
    func resolvedSettings(_ app: AppModel) -> ModelSettings? { resolvedModel(app).map(app.modelSettings(for:)) }

    init(app: AppModel) {
        id = UUID()
        createdAt = Date()
        log = ChatLog()
        self.app = app
        ui.snapshots.configure(store: app.snapshotStore, chatID: id)
        ui.images.configure(store: app.attachmentStore, chatID: id)
        configureAnswerImages(app)
    }

    init(record: ChatRecord, app: AppModel) {
        id = record.id
        createdAt = record.createdAt
        log = ChatLog(blocks: record.blocks.map(\.chatBlock))
        log.settleInterruptedTools()
        log.restoreSteered(Set(record.steeredUserIDs ?? []))
        lastReplyModelID = record.modelID
        permissionLevel = record.permissionLevel
        cardState = record.taskCard ?? TaskCardState()
        self.app = app
        refreshCardFacts()
        ui.snapshots.configure(store: app.snapshotStore, chatID: id)
        ui.images.configure(store: app.attachmentStore, chatID: id)
        configureAnswerImages(app)
    }

    private func configureAnswerImages(_ app: AppModel) {
        ui.answerImageProvider.chatID = id
        ui.answerImages.configure(loader: app.answerImageLoader, settings: { [weak app] in
            app?.permissionSettings ?? PermissionSettings.defaults(home: FileManager.default.homeDirectoryForCurrentUser)
        })
    }

    /// The running web tool queued behind another chat (or got the browser at last): its block says so.
    func browserWaiting(_ waiting: Bool) {
        guard let blockID = runningToolBlockID else { return }
        log.updateTool(blockID) { record in
            if waiting, record.status == .running { record.status = .waitingForBrowser }
            if !waiting, record.status == .waitingForBrowser { record.status = .running }
        }
    }

    // MARK: - ChatHost

    public var thinking: Bool {
        get { app?.currentSettings?.thinking ?? fallbackThinking }
        set {
            guard let app, let model = app.currentModel else { fallbackThinking = newValue; return }
            var settings = app.modelSettings(for: model)
            settings.thinking = newValue
            app.updateSettings(settings, for: model)
        }
    }

    public func send(_ text: String) { send(text, by: .window) }

    public func send(_ text: String, by holder: SessionHolder) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isGenerating, !trimmed.isEmpty else { return }
        startedBy = holder
        log.appendUser(trimmed)
        // The message is on disk before the engine is involved.
        app?.persist(self)
        startReply()
    }

    public var attachmentTarget: AttachmentTarget? {
        guard let app else { return nil }
        return AttachmentTarget(chatID: id, store: app.attachmentStore, networkAllowed: { [weak app] in
            guard let app else { return false }
            return await app.networkAllowed()
        })
    }

    /// Sends the message with its images. Returns the refusal line (and sends nothing) when the images can't fit this
    /// model's context.
    public func send(_ text: String, images: [ImageAttachment]) -> String? { send(text, images: images, by: .window) }

    public func send(_ text: String, images: [ImageAttachment], by holder: SessionHolder) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isGenerating, !trimmed.isEmpty || !images.isEmpty else { return nil }
        if !imagesFit(images) { return Self.imagesTooBig }
        startedBy = holder
        log.appendUser(trimmed, images: images)
        app?.persist(self)
        startReply()
        return nil
    }

    /// The check `send` makes: whether `images` fit the model's context.
    private func imagesFit(_ images: [ImageAttachment]) -> Bool {
        guard !images.isEmpty, let app else { return true }
        let length = app.imageContextLength
        return length <= 0 || ImagePolicy.fits(images: images, contextLength: length, canSee: app.loadedCanSeeImages)
    }

    // MARK: - Queue

    public func submit(_ text: String, images: [ImageAttachment]) -> SubmitOutcome { submit(text, images: images, by: .window) }
    public func sendQueue() -> String? { sendQueue(by: .window) }
    public func steerQueued(_ id: String) -> SteerOutcome { steerQueued(id, by: .window) }
    public func takeQueued(_ id: String) -> QueuedMessage? { takeQueued(id, by: .window, label: "") }

    static let nothingToSend = "Nothing to send."

    /// Sends the message, or queues it while a reply runs. With a queue waiting and no reply, the queued messages go first and
    /// this one last, as one message.
    public func submit(_ text: String, images: [ImageAttachment], by holder: SessionHolder) -> SubmitOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let empty = trimmed.isEmpty && images.isEmpty
        guard !discarding else { return .refused(Self.nothingToSend) }
        if isGenerating {
            guard !empty else { return .refused(Self.nothingToSend) }
            let id = queue.add(text: trimmed, images: images, holder: holder, id: nextQueueID())
            // A paused reply is waiting for the user: a message typed now steers it at once.
            if pausedNoticeID != nil { _ = steerQueued(id, by: holder) }
            return .queued(id)
        }
        guard !empty || !queue.isEmpty else { return .refused(Self.nothingToSend) }
        let batch = nextBatch()
        if batch.isEmpty {
            guard !empty else { return .refused(Self.nothingToSend) }
            if let refusal = send(trimmed, images: images, by: holder) { return .refused(refusal) }
            return .sent
        }
        // Leftovers whose pictures leave no room for this message's go on their own; the message waits behind them.
        let joinedImages = batch.flatMap(\.images) + images
        if !images.isEmpty, joinedImages.count > ComposerModel.imagesPerMessage || !imagesFit(joinedImages) {
            if let refusal = start(batch, adding: [], startedBy: holder) { return .refused(refusal) }
            return .queued(queue.add(text: trimmed, images: images, holder: holder, id: nextQueueID()))
        }
        let last = empty ? [] : [QueuedMessage(id: "", text: trimmed, images: images, state: .queued, holder: holder)]
        if let refusal = start(batch, adding: last, startedBy: holder) { return .refused(refusal) }
        return .sent
    }

    /// Sends the queued messages now as one message. Returns the refusal line (the queue stays as it was), nil when sent or
    /// when nothing was waiting (or a reply is running).
    public func sendQueue(by holder: SessionHolder) -> String? {
        guard !isGenerating else { return nil }
        let batch = nextBatch()
        guard !batch.isEmpty else { return nil }
        return start(batch, adding: [], startedBy: holder)
    }

    /// Steers with a queued message. While a reply runs it is marked to steer (the reply loop acts on that); with none running
    /// the queue is sent instead.
    public func steerQueued(_ id: String, by holder: SessionHolder) -> SteerOutcome {
        if isGenerating {
            guard queue.markSteering(id) else { return .gone }
            if pausedNoticeID != nil {
                resumeLoopPause(.steered)
            } else if !approvals.isEmpty {
                let waiting = approvals
                approvals = [:]
                for continuation in waiting.values { continuation.resume(returning: .steered) }
            } else if streamingGenerate { requestSteerCut() }
            return .steering
        }
        // A message another connection has taken is not sendable, so nothing would go.
        guard queue.items.contains(where: { item in
            if case .taken = item.state { return false }
            return item.id == id
        }) else { return .gone }
        if let refusal = sendQueue(by: holder) { return .refused(refusal) }
        return .sentQueue
    }

    /// Cuts the streaming generate so the steering message goes in at once. Not a Stop.
    private func requestSteerCut() {
        guard !steerCutRequested, let requestID, let engine = app?.engine else { return }
        steerCutRequested = true
        Task { await engine.cancel(requestID: requestID) }
    }

    /// Cancels the streaming generate at a repeat cut, as a steer cut does.
    private func requestRepeatCut() {
        guard !repeatCutRequested, let requestID, let engine = app?.engine else { return }
        repeatCutRequested = true
        Task { await engine.cancel(requestID: requestID) }
    }

    /// Removes a queued message and discards its image files. Does nothing when it is missing or taken.
    public func deleteQueued(_ id: String) {
        guard let removed = queue.remove(id) else { return }
        discard(removed.images)
        queueChanged()
    }

    /// The window's take removes the message at once, its images moving to the caller. A connection's take marks it taken
    /// (hand-off) until `confirmTaken` or `releaseTaken`.
    public func takeQueued(_ id: String, by holder: SessionHolder, label: String) -> QueuedMessage? {
        let taken: QueuedMessage?
        if holder == .window {
            taken = queue.remove(id)
        } else {
            taken = queue.markTaken(id, by: holder, label: label)
        }
        if taken != nil { queueChanged() }
        return taken
    }

    /// Removes a message its taker has sent on, and discards the Mac's copies of its images.
    public func confirmTaken(_ id: String, by holder: SessionHolder) {
        guard let removed = queue.confirmTaken(id, by: holder) else { return }
        discard(removed.images)
        queueChanged()
    }

    /// Puts everything `holder` took back in the queue.
    public func releaseTaken(by holder: SessionHolder) {
        queue.releaseTaken(by: holder)
        queueChanged()
    }

    /// Empties the queue and discards its image files (the chat is going).
    func dropQueue() {
        discarding = true
        let images = queue.items.flatMap(\.images)
        queue = MessageQueue()
        discard(images)
    }

    private func discard(_ images: [ImageAttachment]) {
        guard !images.isEmpty, let target = attachmentTarget else { return }
        for image in images { ComposerModel.discard(image, target: target) }
    }

    /// Tells the app the queue changed, so a session nobody holds can go once its queue is empty.
    private func queueChanged() { app?.queueChanged(self) }

    private func nextBatch() -> [QueuedMessage] {
        queue.nextBatch(maxImages: ComposerModel.imagesPerMessage, fits: { [self] in imagesFit($0) })
    }

    /// Sends `batch` and `extra` (the message being submitted) as one message and starts the reply. A refusal puts the batch
    /// back at the front and returns the line.
    private func start(_ batch: [QueuedMessage], adding extra: [QueuedMessage], startedBy holder: SessionHolder) -> String? {
        let (text, images) = MessageQueue.join(batch + extra)
        let tooMany = images.count > ComposerModel.imagesPerMessage
        if tooMany || !imagesFit(images) {
            queue.restoreToFront(batch)
            return tooMany ? ImageIntakeError.tooMany.userMessage : Self.imagesTooBig
        }
        startedBy = holder
        log.appendUser(text, images: images)
        app?.persist(self)
        startReply()
        queueChanged()
        return nil
    }

    /// A model switch is over: a queue its stop left behind sends now, to the model that is loaded.
    func drainAfterModelSwitch() { if !isGenerating, !queue.isEmpty { drainQueue(afterSwitch: true) } }

    /// After a run: steering messages that were never used go back first, then the queue sends as the next reply. The run's
    /// push waits for this, and goes only when no queued reply started. Nothing sends while the app shuts down or a model
    /// switch stops the run.
    private func drainQueue(afterSwitch: Bool = false) {
        queue.returnSteersToFront()
        var started = false
        let stopAllows = afterSwitch || lastStopOrigin == nil || lastStopOrigin == .user
        if !queue.isEmpty, !isGenerating, stopAllows, !discarding, app?.isShuttingDown != true {
            let batch = nextBatch()
            if let first = batch.first { started = start(batch, adding: [], startedBy: first.holder) == nil }
        }
        if !started, let outcome = pendingPush { app?.pushReplyEnded(self, outcome: outcome) }
        pendingPush = nil
        if !started { queueChanged() }
    }

    public func imageNotice() -> String? { app?.imageNotice() }

    static let imagesTooBig = "These images don't fit in this model's context. Remove some, or use a model with a longer context."

    public func stop() { stop(origin: .user) }

    public func stop(origin: StopOrigin) {
        guard isGenerating else { return }
        if !stopRequested { lastStopOrigin = origin }
        stopRequested = true
        isStopping = true
        queuedCompaction = nil
        let waiting = approvals
        approvals = [:]
        for continuation in waiting.values { continuation.resume(returning: .stopped) }
        resumeLoopPause(.stopped)
        toolTask?.cancel()
        // A chat still waiting for its turn leaves the line; one holding the engine keeps it until its generate ends.
        if !holdsTurn { app?.turnLine.withdraw(turnID) }
        if let requestID, let engine = app?.engine {
            Task { await engine.cancel(requestID: requestID) }
        }
    }

    /// Lets a call that asked first run; `always` also remembers the choice for that tool.
    public func approve(_ blockID: String, always: Bool) {
        approvals.removeValue(forKey: blockID)?.resume(returning: always ? .allowAlways : .allowOnce)
    }

    /// Refuses a call that asked first; the model is told the user denied it.
    public func deny(_ blockID: String) {
        approvals.removeValue(forKey: blockID)?.resume(returning: .deny)
    }

    public func rerunLast() { rerunLast(by: .window) }

    public func rerunLast(by holder: SessionHolder) {
        guard !isGenerating, let last = lastUserBlockID else { return }
        startedBy = holder
        log.truncate(after: last)
        promptBaseline = nil
        rollBackCard()
        app?.persist(self)
        startReply()
    }

    public func edit(_ userBlockID: String, newText: String) { edit(userBlockID, newText: newText, by: .window) }

    public func edit(_ userBlockID: String, newText: String, by holder: SessionHolder) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isGenerating, !trimmed.isEmpty else { return }
        startedBy = holder
        log.replaceUserText(userBlockID, with: trimmed)
        log.truncate(after: userBlockID)
        promptBaseline = nil
        rollBackCard()
        app?.persist(self)
        startReply()
    }

    // MARK: - Task card

    private func refreshCardFacts() {
        guard log.toolRevision != factsRevision else { return }
        factsRevision = log.toolRevision
        chatFacts = TaskFacts.facts(from: log.blocks, covering: nil)
        let rows = CardFactRows.rows(facts: chatFacts)
        if rows != cardFacts { cardFacts = rows }
    }

    /// Brings the card back to its state at the last block still in the chat.
    private func rollBackCard() {
        guard !cardState.history.isEmpty else { return }
        cardState.rollBack(keeping: Set(log.blocks.map(\.id)))
    }

    public func updateCard(_ change: (inout TaskCard) -> Void) {
        let before = cardState.current
        var card = before
        change(&card)
        guard card != before else { return }
        func owned(_ line: CardLine?, _ old: CardLine?) -> CardLine? {
            guard var line, line != old else { return line }
            line.by = .user
            return line
        }
        card.goal = owned(card.goal, before.goal)
        card.now = owned(card.now, before.now)
        card.next = owned(card.next, before.next)
        if card.plan != before.plan { card.planBy = .user }
        card.decisions = card.decisions.map { owned($0, before.decisions.contains($0) ? $0 : nil) ?? $0 }
        card.updatedAt = Date()
        card.updatedBy = .user
        cardState.record(card, after: log.blocks.last?.id)
        app?.persist(self)
    }

    public func clearTask() {
        guard !cardState.current.isEmpty else { return }
        clearedState = cardState.clear(after: log.blocks.last?.id)
        stateAfterClear = cardState
        app?.persist(self)
    }

    public func undoClearTask() {
        guard canUndoClearTask, let state = clearedState else { return }
        cardState = state
        clearedState = nil
        stateAfterClear = nil
        rollBackCard()
        app?.persist(self)
    }

    /// True until the card changes again after the clear (a model update, a user edit, or a rollback past the clear):
    /// restoring then would discard those changes.
    public var canUndoClearTask: Bool { clearedState != nil && cardState == stateAfterClear }

    /// The card's pinned part: the record of the compacted steps and the earlier goals, from the card as it stood when the newest
    /// compaction was made. Nil without a compaction. It is built once per compaction, so it never changes between compactions.
    private func pinnedText(contextLength: Int) -> String? {
        guard case .compaction(let compactionID, let record)? = log.blocks.last(where: { if case .compaction = $0 { true } else { false } })
        else { return nil }
        let key = PinnedKey(compactionID: compactionID, contextLength: contextLength)
        if let cache = pinnedCache, cache.key == key { return cache.text }
        var position: [String: Int] = [:]
        for (index, block) in log.blocks.enumerated() { position[block.id] = index }
        let at = position[compactionID] ?? log.blocks.count
        // The newest snapshot taken before the compaction block.
        let card = cardState.history.last { snapshot in
            guard let id = snapshot.afterBlockID else { return true }
            return (position[id] ?? Int.max) < at
        }?.card ?? TaskCard()
        let facts = TaskFacts.facts(from: log.blocks, covering: record.covered)
        let text = TaskCardRenderer.renderPinned(card, facts: facts, contextLength: contextLength,
                                                 toolsInUse: MCPToolsInUse.names(log.blocks, ranges: record.covered, inside: true))
        pinnedCache = (key, text)
        return text
    }

    // MARK: - Replies

    private var lastUserBlockID: String? {
        for block in log.blocks.reversed() { if case .user(let id, _, _) = block { return id } }
        return nil
    }

    /// Stops a running reply and waits until it has ended, its partial text kept.
    func stopAndWait(origin: StopOrigin = .user) async {
        stop(origin: origin)
        await replyTask?.value
    }

    func saveSucceeded() {
        saveFailure = nil
        saveNoticeShown = false
        saveNoticePending = false
    }

    /// A save failed: the chat stays open, and the chat says so (once per streak of failures; held until a running reply ends).
    func saveFailed(reason: String) {
        saveFailure = reason
        guard !saveNoticeShown else { return }
        saveNoticeShown = true
        if isGenerating { saveNoticePending = true } else { appendSaveNotice() }
    }

    private func appendSaveNotice() {
        guard let reason = saveFailure else { return }
        log.appendNotice(.error, "Couldn't save this chat: \(reason). It's still open \u{2014} try again or check disk space.")
    }

    func noteTemplateFallback() {
        log.appendNotice(.info, "This model's chat format isn't recognised; using a generic one.")
    }

    /// What `chat.generate` is sent: the system prompt first (when set), then the whole history, with this model's sampling.
    /// Images of a model that can see go as scaled copies, made here off the main actor before the messages are built.
    func generateParams(requestID: String, tools: [ToolSpec] = []) async -> GenerateParams {
        if let delay = paramsDelay { try? await Task.sleep(for: delay) }
        let s = app.flatMap { resolvedSettings($0) } ?? ModelSettings.defaults(for: nil)
        let length = app?.imageContextLength ?? 0
        let canSee = app?.loadedCanSeeImages ?? false
        let (paths, lookPaths): ([UUID: String], [String: String]) = canSee
            ? await Self.resolveImages(blocks: log.blocks, length: length, chatID: id,
                                       attachments: app?.attachmentStore, snapshots: app?.snapshotStore)
            : ([:], [:])
        let resolvedPaths = paths
        let resolvedLooks = lookPaths
        let context = ImageSendContext(canSee: canSee, contextLength: length, path: { resolvedPaths[$0.id] },
                                       lookPath: { resolvedLooks[$0] })
        // The badges on the thumbnails say what this send carries.
        log.recordImageDelivery(canSee: canSee, contextLength: length, available: { ImagePolicy.isSendable($0, context) })
        let contextLength = length
        return GenerateParams(requestID: requestID,
                              messages: log.wireMessages(systemPrompt: effectiveSystemPrompt(s.systemPrompt), images: context,
                                                         pinned: pinnedText(contextLength: contextLength)),
                              sampling: s.sampling, thinking: s.thinking,
                              tools: tools.isEmpty ? nil : tools, toolGrammar: tools.isEmpty ? nil : true,
                              taskCard: liveCardText(contextLength: contextLength),
                              grammarToolNames: lookupGrammarNames(tools))
    }

    /// The live card as the next step sends it.
    func liveCardText(contextLength: Int) -> String? {
        TaskCardRenderer.renderLive(cardState.current, contextLength: contextLength, toolCallsThisRun: toolCallsThisRun,
                                    recent: chatFacts, toolsInUse: liveToolsInUse)
    }

    /// In lookup mode, the MCP tools used or looked up in the part of the chat that is still shown in full.
    private var liveToolsInUse: [String] {
        guard currentOffer?.mode == .lookup else { return [] }
        if let record = newestRecord {
            return MCPToolsInUse.names(log.blocks, ranges: record.covered, inside: false)
        }
        return MCPToolsInUse.names(log.blocks)
    }

    /// In lookup mode the grammar also accepts every switched-on MCP tool's name, so the model can call one it didn't look up.
    private func lookupGrammarNames(_ tools: [ToolSpec]) -> [String]? {
        guard !tools.isEmpty, let offer = currentOffer, offer.mode == .lookup else { return nil }
        return offer.mcpSpecs.map(\.name)
    }

    /// Tool calls made since the newest user message: the current run's.
    var toolCallsThisRun: Int {
        var count = 0
        for block in log.blocks.reversed() {
            switch block {
            case .user(let id, _, _): if !log.steeredUserIDs.contains(id) { return count }
            case .tool: count += 1
            default: break
            }
        }
        return count
    }

    /// Finds the file each image of the two newest sendable messages goes as, off the main actor: a scaled copy, or the
    /// original when it fits. Nothing resolves for an image whose files are gone. Returns user-image paths by ID and
    /// look-image paths by snapshot file name.
    private nonisolated static func resolveImages(blocks: [ChatBlock], length: Int, chatID: UUID,
                                                  attachments: AttachmentStore?, snapshots: SnapshotStore?) async
        -> ([UUID: String], [String: String]) {
        let fm = FileManager.default
        var paths: [UUID: String] = [:]
        var lookPaths: [String: String] = [:]
        // Newest first, until two messages have an image that can be sent: a message whose files are gone takes no slot.
        var taken = 0
        for block in blocks.reversed() where taken < ImagePolicy.imageMessageCount {
            switch block {
            case .user(_, _, let images) where !images.isEmpty:
                guard let attachments else { continue }
                var any = false
                for image in images {
                    let original = attachments.url(chatID: chatID, file: image.file)
                    let side = ImagePolicy.sendLongestSide(image, contextLength: length)
                    let copy = try? await ImageScaling.modelCopy(of: original, longestSide: side)
                    // The copy, or the original when it fits; nothing when both are gone.
                    if let found = [copy, original].compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0.path) }) {
                        paths[image.id] = found.path
                        any = true
                    }
                }
                if any { taken += 1 }
            case .tool(_, let record) where record.hasModelImage:
                guard let snapshots, let file = record.snapshotFile else { continue }
                let original = snapshots.url(chatID: chatID, file: file)
                guard fm.fileExists(atPath: original.path) else { continue }
                var path = original.path
                if let (w, h) = ImageScaling.displayedPixelSize(of: original) {
                    let probe = ImageAttachment(name: "", file: file, pixelWidth: w, pixelHeight: h, byteCount: 0)
                    let side = ImagePolicy.sendLongestSide(probe, contextLength: length)
                    if let copy = try? await ImageScaling.modelCopy(of: original, longestSide: side),
                       fm.fileExists(atPath: copy.path) { path = copy.path }
                }
                lookPaths[file] = path
                taken += 1
            default: break
            }
        }
        return (paths, lookPaths)
    }

    private func startReply() { startRun { await $0.runReply() } }

    /// Starts a run (a reply, or a compaction on its own): the chat is generating until `body` returns.
    func startRun(pushes: Bool = true, _ body: @escaping @MainActor (ChatSession) async -> Void) {
        isGenerating = true
        replyMeter = ReplyMeter()
        runModel = app?.currentModel
        stopRequested = false
        isStopping = false
        lastStopOrigin = nil
        endedOnLimit = false
        pushesOnEnd = pushes
        if case .connection(let connection) = startedBy { startedFromPhone = app?.phoneProbe?.isPhoneConnection(connection) ?? false } else { startedFromPhone = false }
        turnID = UUID()
        holdsTurn = false
        app?.replyStarted(id)
        startAutosave()
        replyTask = Task { [weak self] in
            guard let self else { return }
            await body(self)
            drainQueue()
        }
    }

    /// What a stopped run says: why, when a model switch stopped it (one notice, written with the run's end).
    var stoppedNotice: String {
        lastStopOrigin == .modelSwitch ? AppModel.modelChangedNotice : "Stopped."
    }

    func finishReply() {
        if markedFirstToken { FrameMarkers.shared.mark(FrameMarker.replyEnd) }
        markedFirstToken = false
        isGenerating = false
        isStopping = false
        runModel = nil
        currentOffer = nil
        toolSteps = 0
        autosave?.cancel()
        autosave = nil
        requestID = nil
        replyTask = nil
        claimPaused = false
        holdsTurn = false
        app?.turnLine.withdraw(turnID)
        approvals = [:]
        resumeLoopPause(.stopped)
        if pausedNoticeID != nil { pausedNoticeID = nil }
        // Decided before the save notice below, which is an error notice that says nothing about the reply.
        var endedWithError = false
        if case .notice(_, .error, _)? = log.blocks.last { endedWithError = true }
        let outcome = ReplyOutcome.map(stopOrigin: lastStopOrigin, hitLimit: endedOnLimit, endedWithError: endedWithError)
        if saveNoticePending {
            saveNoticePending = false
            appendSaveNotice()
        }
        if let app {
            app.replyEnded(id)
            // The push waits for the queue: no "finished" push when the queue starts the next reply.
            pendingPush = pushesOnEnd ? outcome : nil
            app.persist(self)
        }
    }

    /// While a reply streams, the partial text is saved about every 2 s (never per token; the app coalesces and writes off-main).
    private func startAutosave() {
        autosave?.cancel()
        let interval = app?.autosaveInterval ?? .seconds(2)
        autosave = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.app?.persist(self)
            }
        }
    }

    private func runReply() async {
        defer { finishReply() }
        guard let app else { return }
        _ = await takeEngineTurn(app)
        // Web text already in the history keeps the chat tainted across messages (ruling R19).
        var turn = ToolTurn()
        turn.taintedByWeb = historyHasResult(from: [.web], app: app)
        turn.tainted = turn.taintedByWeb || historyHasOutsideMCPResult()
        turn.readLocalData = historyHasResult(from: [.files, .shell, .mcp], app: app)
        while await runStep(turn: &turn, app: app) {}
        await runQueuedCompactionAfterRun(app: app)
    }

    /// One generate and, when it made tool calls, their runs. Returns true when the loop goes on with another generate.
    /// The model is resolved again for every step, so a switch made meanwhile applies to the next generate.
    private func runStep(turn: inout ToolTurn, app: AppModel) async -> Bool {
        turn.steps += 1
        toolSteps = turn.steps
        let settings = await app.currentPermissions()
        let level = permissionLevel ?? settings.level
        if stopRequested {
            log.appendNotice(.info, stoppedNotice)
            return false
        }
        // A steer starts the reply over as far as loops go: the guard's counts and the text prime are dropped.
        if appendSteers() {
            turn.loopGuard = LoopGuard()
            turn.repeatPrime = nil
        }
        guard let chosen = resolvedModel(app) else {
            log.failReply("Choose a model first.")
            return false
        }
        if let reason = app.unavailableReason(chosen) {
            log.failReply(reason)
            return false
        }
        if let failure = await app.ensureLoaded(chosen, notify: self) {
            log.failReply(failure)
            return false
        }
        // A switch may have changed the model while this waited: the reply uses whatever ended up loaded.
        let model = resolvedModel(app) ?? chosen
        if stopRequested {
            log.appendNotice(.info, stoppedNotice)
            return false
        }
        // The first step of a run decides how the MCP tools are offered; the run keeps that choice and those specs, less
        // any tool switched off since.
        if currentOffer == nil {
            currentOffer = makeOffer(app: app, settings: settings, level: level)
        } else {
            currentOffer?.keepOnly(Set(app.tools.specs.lazy.filter { $0.group == .mcp }.map(\.name)))
        }
        let offer = currentOffer ?? .none
        let builtins = PermissionPolicy.offeredTools(app.tools.specs.filter { $0.group != .mcp }, settings: settings, level: level,
                                                     canSeeImages: app.loadedCanSeeImages)
        let offered = builtins + (offer.mode == .direct ? offer.mcpSpecs : [])
        var sent = ChatTools.specs(offered: offered, hasCompaction: log.blocks.contains { if case .compaction = $0 { true } else { false } },
                                   findTools: offer.mode == .lookup)
        requestCounter += 1
        let request = "\(id.uuidString.prefix(8))-\(requestCounter)"
        requestID = request
        var params = await generateParams(requestID: request, tools: sent)
        // A Stop during the scaling above had no request to cancel at the engine yet: it ends the reply here.
        if stopRequested || Task.isCancelled {
            requestID = nil
            log.appendNotice(.info, stoppedNotice)
            return false
        }
        generateSteps += 1
        // A `/compact` typed during the run goes first, then the check that this step fits.
        if let queued = takeQueuedCompaction() {
            let outcome = await prepareContext(turn: &turn, tools: &sent, trigger: .manual, hint: queued.hint, params: &params,
                                               app: app, model: model)
            if let ended = contextEnd(outcome) { return ended }
        }
        let outcome = await prepareContext(turn: &turn, tools: &sent, trigger: .auto, params: &params, app: app, model: model)
        if let ended = contextEnd(outcome) { return ended }
        // `recall` joins the list with the first compaction; the parser must know it too.
        sentToolNames = Set(sent.map(\.name))
        // The parser knows every switched-on MCP tool, so a call to one the model didn't look up still parses and coerces.
        let parser = sent.isEmpty ? nil : ToolCallParser(format: app.loadedToolFormat,
                                                         specs: offer.mode == .lookup ? sent + offer.mcpSpecs : sent,
                                                         acceptsUnknownNames: offer.mode == .lookup)
        // A steer that came while the model loaded, the context was prepared or the parameters were built goes in first: no
        // reply starts that the steering message would only cut. The step is taken again, and does not count twice.
        if queue.hasSteering, !stopRequested, !Task.isCancelled {
            requestID = nil
            turn.steps -= 1
            toolSteps = turn.steps
            return true
        }
        let blocksSent = log.blocks.count
        let compactionSent = newestCompactionID
        log.beginReply(modelName: model.displayName, parser: parser,
                       failedBlocksAllowed: max(0, 1 - turn.malformedCount), repeatPrime: turn.repeatPrime ?? "")
        turn.repeatPrime = nil
        lastReplyModelID = model.id
        var result: GenerateResult?
        var failed = false
        steerCutRequested = false
        repeatCutRequested = false
        streamingGenerate = true
        beforeGenerate?()
        do {
            var sawEvent = false
            for try await event in await app.engine.generate(params) {
                // A cut asked for before the engine knew the request may have been lost: ask again, now that it runs.
                if !sawEvent {
                    sawEvent = true
                    if steerCutRequested || repeatCutRequested, let requestID { Task { await app.engine.cancel(requestID: requestID) } }
                }
                // A steer that came before the stream did cuts it with its first event.
                if queue.hasSteering { requestSteerCut() }
                switch event {
                case .text(let piece):
                    if !markedFirstToken { markedFirstToken = true; FrameMarkers.shared.mark(FrameMarker.replyStart) }
                    log.applyPiece(piece)
                    if log.repeatCut { requestRepeatCut() }
                case .finished(let finished): result = finished
                }
            }
            log.finishReply(result, stoppedText: (steerCutRequested || repeatCutRequested) && !stopRequested ? nil : stoppedNotice)
            noteBaseline(result, params: params, tools: sent, model: model, blockCount: blocksSent, compactionID: compactionSent)
            noteStatus(result)
        } catch {
            // The projector failed to load on the first image: the model is text-only now, and with no Stop pending
            // the images go as recognised text, on one retry (which cannot meet this error again).
            if case .rpc(let rpc)? = error as? EngineError, rpc.code == EngineErrorCode.projectorLoadFailed {
                app.projectorFailedToLoad()
                if stopRequested {
                    log.finishReply(nil)
                    log.appendNotice(.info, stoppedNotice)
                } else {
                    log.finishReply(nil)
                    log.appendNotice(.info, "This model's image support couldn't be loaded, so the images went as text.")
                    requestID = nil
                    streamingGenerate = false
                    steerCutRequested = false
                    repeatCutRequested = false
                    _ = log.takeToolCalls()
                    _ = log.takeMalformedReasons()
                    return true
                }
            } else {
                failed = true
                fail(error, app: app)
            }
        }
        requestID = nil
        streamingGenerate = false
        let cut = steerCutRequested
        let repeatCut = repeatCutRequested || log.repeatCut
        steerCutRequested = false
        repeatCutRequested = false
        // A steer cut the step: whatever calls it had are not run, and the loop goes on to the steering message. The step
        // limit still applies; the steering message then waits and goes after the run.
        // If the steering message was deleted or taken after the cut, the next step generates again with nothing new; that is
        // harmless, and the model continues from the partial text.
        if cut, !failed {
            settle(log.takeToolCalls(), as: stopRequested ? .stopped : .notRun)
            _ = log.takeMalformedReasons()
            if stopRequested { return false }
            return !(await reachedStepLimit(turn: turn, app: app))
        }
        // The model repeats itself: the generate's calls are not run, and the reply pauses for the user. A steer cut came first.
        if repeatCut, !failed {
            settle(log.takeToolCalls(), as: stopRequested ? .stopped : .notRun)
            _ = log.takeMalformedReasons()
            if stopRequested { return false }
            turn.repeatPrime = log.repeatTail
            if await reachedStepLimit(turn: turn, app: app) { return false }
            await pauseForLoop(turn: &turn, app: app)
            if stopRequested {
                log.appendNotice(.info, stoppedNotice)
                return false
            }
            return true
        }
        // The context was full although the estimate said it fit: compact and take this step again, once.
        if result?.stopReason == .contextFull, !stopRequested, !turn.contextFullRetried {
            log.discardReply()
            let outcome = await prepareContext(turn: &turn, tools: &sent, trigger: .contextFull, params: &params, app: app, model: model)
            if let ended = contextEnd(outcome) { return ended }
            turn.contextFullRetried = true
            // The retry is the same step: it does not count toward the step limit.
            turn.steps -= 1
            toolSteps = turn.steps
            return true
        }
        if result?.stopReason == .contextFull { endedOnLimit = true }
        let calls = log.takeToolCalls()
        let malformed = log.takeMalformedReasons()
        // A reply that ended any way but normally (error, Stop, full context) runs nothing.
        guard let result, result.stopReason == .endOfText || result.stopReason == .maxTokens, !stopRequested else {
            settle(calls, as: stopRequested ? .stopped : .notRun)
            return false
        }
        // A steer always cuts a streaming step, so none is left pending here: a reply with no calls is the final answer.
        guard !calls.isEmpty || !malformed.isEmpty else { return false }
        return await runToolCalls(calls, malformed: malformed, turn: &turn, app: app)
    }

    static let steerImagesDontFit = "Its pictures don't fit in this reply; it stays queued."

    /// Puts the steering messages into the chat as one message. Images that don't fit send them back to wait in the queue.
    @discardableResult
    func appendSteers() -> Bool {
        guard !stopRequested, queue.hasSteering else { return false }
        var appended = false
        let steers = queue.takeSteers()
        let (text, images) = MessageQueue.join(steers)
        if images.count > ComposerModel.imagesPerMessage || !imagesFit(images) {
            queue.restoreToFront(steers)
            ui.composer.showError(Self.steerImagesDontFit)
        } else {
            log.appendUser(text, images: images, steered: true)
            app?.persist(self)
            appended = true
        }
        queueChanged()
        return appended
    }

    private func fail(_ error: any Error, app: AppModel) {
        switch error as? EngineError {
        case .crashed(let reason)?:
            app.engineDidStop()
            let why = reason.isEmpty ? "unexpectedly" : reason
            log.failReply("The engine stopped: \(why). Send again to restart it.")
        case .stopped?:
            log.finishReply(nil)
        case .restartLimit?:
            app.engineDidStop()
            log.failReply("The engine keeps stopping. Bismuth will try again in a few minutes; check the model file or settings meanwhile.")
        case .rpc(let rpc)?:
            log.failReply("The model couldn't answer: \(rpc.message)")
        default:
            log.failReply("The reply failed: \(error)")
        }
    }
}
