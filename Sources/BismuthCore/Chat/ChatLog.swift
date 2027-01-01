import Foundation

public struct ChatLog: Sendable, Equatable {
    public private(set) var blocks: [ChatBlock]
    /// Counts changes to the tool blocks (added, changed, settled, removed), so a reader can tell a streamed piece of text from a
    /// change that matters to the task card's facts without scanning the blocks.
    public private(set) var toolRevision = 0

    /// Whether changes are recorded for `drainChanges()`. Off by default (nothing is recorded or allocated); turning it off
    /// clears the journal. Not part of `==`.
    public var journaling = false {
        didSet { if !journaling { journal = [] } }
    }
    private var journal: [LogChange] = []
    /// Ids of user messages that were steered into a running reply. Not part of `==`.
    public private(set) var steeredUserIDs: Set<String> = []
    /// When each user message was sent and each block of reply text began, by id. Blocks loaded without one have none.
    /// Not part of `==`.
    public private(set) var times: [String: Date] = [:]
    /// How long each thinking block took, by id; set once, when it ends. Not part of `==`.
    public private(set) var thinkingSeconds: [String: Double] = [:]
    /// The clock behind `times` and `thinkingSeconds`.
    private let now: @Sendable () -> Date
    /// The thinking block still being written, and when it began.
    private var thinking: (id: String, since: Date)?
    public var thinkingSince: (id: String, since: Date)? { thinking }

    private var indexByID: [String: Int] = [:]
    private var counter = 0
    private var splitter = ThinkingSplitter()
    private var modelName = ""
    private var replyActive = false
    /// The reply in progress comes from Claude or Codex: its pieces are stored as they are (`beginAgentReply`).
    private var agentReply = false
    /// Id of the block currently receiving streamed text, with its kind.
    private var openBlockID: String?
    private var openIsThinking = false
    /// Index of the first block of the reply in progress.
    private var replyStart = 0
    /// The number of the newest reply of the chat; tool blocks made during a reply carry it (`ToolBlockRecord.reply`).
    /// On load it is the highest number in the file, so new replies number on from the saved ones.
    private var replyNumber = 0
    /// Finds tool calls in the visible text of the reply in progress; nil when no tools were offered.
    private var parser: ToolCallParser?
    private var parserSeed: ToolCallParser?
    /// Calls the reply in progress made (block id and call), and the reasons unreadable ones failed.
    private var stepCalls: [(blockID: String, call: ToolCall)] = []
    private var stepMalformed: [String] = []
    /// How many unreadable calls of the reply in progress still get a failed block (in stream order).
    private var failedBlocksAllowed = 0
    /// Watches the reply in progress for a loop; see `RepeatingText`.
    private var repeating = RepeatingText()
    private var openedTextBlock = false
    /// The reply in progress was cut by `RepeatingText`; cleared by `beginReply`. Not part of `==`.
    public private(set) var repeatCut = false
    /// After a cut: the trimmed block's last 2 x `maxStretch` scalars, or the reply's prime tail when the block was trimmed to nothing.
    public private(set) var repeatTail = ""
    /// The prime the reply in progress began with; stays the tail when a cut trims the reply's block to nothing.
    private var primeTail = ""

    /// False only when no block carries a video, so a send can skip its pass over every block for videos. It may stay true after the
    /// blocks that carried one are gone (a retry), which only costs that pass.
    public private(set) var mayHaveVideo = false

    private static func carriesVideo(_ block: ChatBlock) -> Bool {
        switch block {
        case .user(_, _, let images): images.contains { $0.clip != nil }
        case .tool(_, let record): record.hasModelClip
        default: false
        }
    }

    public init(blocks: [ChatBlock] = [], now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.blocks = blocks
        mayHaveVideo = blocks.contains(where: Self.carriesVideo)
        for (i, block) in blocks.enumerated() { indexByID[block.id] = i }
        counter = blocks.compactMap { block in
            Int(block.id.drop(while: { !$0.isNumber }))
        }.max() ?? 0
        replyNumber = blocks.compactMap { block -> Int? in
            if case .tool(_, let record) = block { record.reply } else { nil }
        }.max() ?? 0
    }

    public static func == (lhs: ChatLog, rhs: ChatLog) -> Bool { lhs.blocks == rhs.blocks }

    private mutating func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)\(counter)"
    }

    /// The recorded changes in order; empties the journal.
    public mutating func drainChanges() -> [LogChange] {
        defer { journal = [] }
        return journal
    }

    private mutating func append(_ block: ChatBlock) {
        endThinking()
        switch block {
        case .user, .assistantText: times[block.id] = now()
        case .thinking: thinking = (block.id, now())
        default: break
        }
        indexByID[block.id] = blocks.count
        if !mayHaveVideo, Self.carriesVideo(block) { mayHaveVideo = true }
        blocks.append(block)
        if journaling { journal.append(.appended(block)) }
    }

    private mutating func endThinking() {
        guard let open = thinking else { return }
        recordThinking(open.id, since: open.since)
        thinking = nil
    }

    /// Nothing is recorded when the clock was set back meanwhile.
    private mutating func recordThinking(_ id: String, since: Date) {
        let seconds = now().timeIntervalSince(since)
        if seconds >= 0 { thinkingSeconds[id] = seconds }
    }

    /// On load: the saved times and durations. Entries that fit no block of their kind are ignored.
    public mutating func restoreTimes(_ saved: [String: Date], thinkingSeconds seconds: [String: Double]) {
        times = saved.filter { id, _ in
            switch indexByID[id].map({ blocks[$0] }) {
            case .user, .assistantText: true
            default: false
            }
        }
        thinkingSeconds = seconds.filter { id, _ in
            if case .thinking = indexByID[id].map({ blocks[$0] }) { true } else { false }
        }
    }

    /// Forgets what belonged to blocks that are gone: a later block may get the same id.
    private mutating func dropStaleBlockFacts() {
        if !steeredUserIDs.isEmpty { steeredUserIDs = steeredUserIDs.filter { indexByID[$0] != nil } }
        if !times.isEmpty { times = times.filter { indexByID[$0.key] != nil } }
        if !thinkingSeconds.isEmpty { thinkingSeconds = thinkingSeconds.filter { indexByID[$0.key] != nil } }
        if let open = thinking, indexByID[open.id] == nil { thinking = nil }
    }

    @discardableResult
    public mutating func appendUser(_ text: String, images: [ImageAttachment] = [], steered: Bool = false) -> String {
        let id = nextID("u")
        append(.user(id: id, text: text, images: images))
        if steered { steeredUserIDs.insert(id) }
        return id
    }

    /// On load: marks the user messages that were steered. Ids with no user block in the chat are ignored.
    public mutating func restoreSteered(_ ids: Set<String>) {
        steeredUserIDs = ids.filter { indexByID[$0] != nil }
    }

    /// Adds a tool block for a call the model made, queued for approval or running; returns its block id. Text that
    /// streams afterwards starts a new block.
    @discardableResult
    public mutating func appendToolCall(_ call: ToolCall) -> String {
        let id = nextID("k")
        append(.tool(id: id, record: ToolBlockRecord(call: call, status: .running, reply: replyActive ? replyNumber : nil)))
        toolRevision += 1
        openBlockID = nil
        return id
    }

    /// Changes a tool block's record in place; does nothing for an unknown id or a block that is not a tool.
    public mutating func updateTool(_ blockID: String, _ change: (inout ToolBlockRecord) -> Void) {
        guard let i = indexByID[blockID], case .tool(let id, var record) = blocks[i] else { return }
        let before = record
        change(&record)
        guard record != before else { return }
        if !mayHaveVideo, record.hasModelClip { mayHaveVideo = true }
        blocks[i] = .tool(id: id, record: record)
        if journaling { journal.append(.updated(blocks[i])) }
        toolRevision += 1
    }

    /// Collapses or shows a tool block's picture. Display only: nothing the model is sent changes, so `toolRevision` stays.
    /// Only a block with a saved picture or video frames takes it; a shown picture stores nil, never false. Returns whether anything changed.
    @discardableResult
    public mutating func setPictureHidden(_ blockID: String, _ hidden: Bool) -> Bool {
        guard let i = indexByID[blockID], case .tool(let id, var record) = blocks[i],
              record.snapshotFile != nil || record.clip != nil else { return false }
        let value: Bool? = hidden ? true : nil
        guard record.pictureHidden != value else { return false }
        record.pictureHidden = value
        blocks[i] = .tool(id: id, record: record)
        if journaling { journal.append(.updated(blocks[i])) }
        return true
    }

    /// On load: a call that was waiting or running when Bismuth closed never finished, so it becomes not run.
    public mutating func settleInterruptedTools() {
        for i in blocks.indices {
            guard case .tool(let id, var record) = blocks[i] else { continue }
            switch record.status {
            case .awaitingApproval, .waitingForBrowser, .running:
                record.status = .notRun
                record.result = "Not run (Bismuth was closed)"
                blocks[i] = .tool(id: id, record: record)
                if journaling { journal.append(.updated(blocks[i])) }
                toolRevision += 1
            default: break
            }
        }
    }

    /// What the model is told when a tool call could not be read.
    public static func unreadableCallResult(_ reason: String) -> String {
        "Error: couldn't read that tool call (\(reason)). Call the tool again with valid arguments."
    }

    /// The tool name of the stand-in block for a call that could not be read.
    public static let unreadableCallName = "tool_call"

    /// How the result of a call to a tool that doesn't exist begins.
    public static let noSuchToolPrefix = "Error: no tool named "

    /// Adds a failed tool block for a call that could not be read; its result is what the model is told.
    public mutating func appendToolFailure(_ result: String) {
        let call = ToolCall(id: "call-\(counter + 1)", name: Self.unreadableCallName, arguments: [:])
        let id = appendToolCall(call)
        updateTool(id) { $0.status = .failed; $0.result = result }
    }

    /// The calls the reply made since the last take, in order; clears them.
    public mutating func takeToolCalls() -> [(blockID: String, call: ToolCall)] {
        defer { stepCalls = [] }
        return stepCalls
    }

    /// The reasons unreadable calls failed since the last take; clears them.
    public mutating func takeMalformedReasons() -> [String] {
        defer { stepMalformed = [] }
        return stepMalformed
    }

    /// Starts a reply. With a parser, calls in the visible text become tool blocks (ids made unique within the chat).
    /// The first `failedBlocksAllowed` unreadable calls also get a failed block where they appeared in the stream.
    /// `startsInThinking` is true when the template opened `<think>` in the prompt and thinking is on: the reply has no opening tag.
    public mutating func beginReply(modelName: String, parser: ToolCallParser? = nil, failedBlocksAllowed: Int = 0,
                                    repeatPrime: String = "", startsInThinking: Bool = false) {
        repeating = RepeatingText()
        primeTail = String(repeatPrime.unicodeScalars.suffix(2 * RepeatingText.maxStretch))
        if !repeatPrime.isEmpty { repeating.prime(repeatPrime) }
        openedTextBlock = false
        repeatCut = false
        repeatTail = ""
        self.failedBlocksAllowed = failedBlocksAllowed
        self.parser = parser
        parserSeed = parser
        stepCalls = []
        stepMalformed = []
        self.modelName = modelName
        splitter = ThinkingSplitter(startsInThinking: startsInThinking)
        agentReply = false
        replyActive = true
        replyNumber += 1
        openBlockID = nil
        replyStart = blocks.count
    }

    /// Starts a reply from Claude or Codex, fed with `applyAgentText` and `applyAgentThinking` and ended with `finishReply(nil)`
    /// or `failReply`. The program sends thinking and tool calls apart from the text, so nothing in the text is read as either,
    /// and it looks after its own loops. A user stop must also call `appendNotice`, because `finishReply(nil)` adds no notice.
    public mutating func beginAgentReply(modelName: String) {
        beginReply(modelName: modelName)
        agentReply = true
    }

    public mutating func applyAgentText(_ piece: String) { applyAgent(piece, isThinking: false) }

    public mutating func applyAgentThinking(_ piece: String) { applyAgent(piece, isThinking: true) }

    private mutating func applyAgent(_ piece: String, isThinking: Bool) {
        // An empty piece would open an empty block, or close the open one.
        guard replyActive, agentReply, !piece.isEmpty else { return }
        appendStreamed(piece, isThinking: isThinking, watched: false)
    }

    /// The reply in progress is writing a tool call that no block shows yet.
    public var isWritingCall: Bool { replyActive && parser?.isInCall == true }

    public mutating func applyPiece(_ piece: String) {
        guard replyActive, !repeatCut else { return }
        let tokenLoop = repeating.piece(piece)
        for output in splitter.feed(piece) { apply(output) }
        if tokenLoop, !repeatCut { cutTokenLoop(piece) }
    }

    /// The token rule fired: the block ends in 200 copies of the piece; two stay.
    private mutating func cutTokenLoop(_ piece: String) {
        repeatCut = true
        guard let id = openBlockID, let i = indexByID[id], let text = blockText(i) else { return }
        let unit = Array(piece.unicodeScalars)
        guard !unit.isEmpty else { return }  // the loop below would never end
        let scalars = Array(text.unicodeScalars)
        var copies = 0
        while (copies + 1) * unit.count <= scalars.count,
              scalars[(scalars.count - (copies + 1) * unit.count)..<(scalars.count - copies * unit.count)].elementsEqual(unit) {
            copies += 1
        }
        trimBlock(i, scalars: max(0, copies - RepeatingText.keptRepeats) * unit.count)
    }

    private func blockText(_ i: Int) -> String? {
        switch blocks[i] {
        case .assistantText(_, let text, _), .thinking(_, let text): text
        default: nil
        }
    }

    /// Takes `scalars` off the end of a streamed block (journaled), removes a block left empty, and keeps the tail.
    private mutating func trimBlock(_ i: Int, scalars: Int) {
        var kept = ""
        switch blocks[i] {
        case .assistantText(let id, var text, let model):
            blocks[i] = .notice(id: id, kind: .info, text: "")  // so `text` is uniquely referenced: removeLast is in place
            text.unicodeScalars.removeLast(min(scalars, text.unicodeScalars.count))
            blocks[i] = .assistantText(id: id, text: text, modelName: model)
            kept = text
        case .thinking(let id, var text):
            blocks[i] = .notice(id: id, kind: .info, text: "")  // so `text` is uniquely referenced: removeLast is in place
            text.unicodeScalars.removeLast(min(scalars, text.unicodeScalars.count))
            blocks[i] = .thinking(id: id, text: text)
            kept = text
        default: return
        }
        let id = blocks[i].id
        repeatTail = kept.isEmpty ? primeTail : String(kept.unicodeScalars.suffix(2 * RepeatingText.maxStretch))
        if kept.isEmpty {
            indexByID[id] = nil
            blocks.remove(at: i)
            for j in i..<blocks.count { indexByID[blocks[j].id] = j }
            dropStaleBlockFacts()
            openBlockID = nil
            if journaling { journal.append(.removed(id: id)) }
        } else if journaling {
            journal.append(.updated(blocks[i]))
        }
    }

    private mutating func apply(_ output: ThinkingSplitter.Output) {
        guard !repeatCut else { return }
        let (text, isThinking): (String, Bool)
        switch output {
        case .reclassifyAsThinking:
            // Converted in place (ids stay); what follows the tag starts a new answer block.
            for i in replyStart..<blocks.count {
                if case .assistantText(let id, let text, _) = blocks[i] {
                    blocks[i] = .thinking(id: id, text: text)
                    if let since = times.removeValue(forKey: id) { recordThinking(id, since: since) }
                    if journaling { journal.append(.updated(blocks[i])) }
                }
            }
            // Calls found before the tag were inside thinking: they never run.
            if parser != nil {
                let kept = blocks[replyStart...].filter { if case .tool = $0 { false } else { true } }
                for block in blocks[replyStart...] {
                    indexByID[block.id] = nil
                    if journaling, case .tool = block { journal.append(.removed(id: block.id)) }
                }
                blocks.replaceSubrange(replyStart..., with: kept)
                for i in replyStart..<blocks.count { indexByID[blocks[i].id] = i }
                dropStaleBlockFacts()
                parser = parserSeed
                stepCalls = []
                stepMalformed = []
            }
            openBlockID = nil
            return
        case .thinking(let t): (text, isThinking) = (t, true)
        case .answer(let t):
            // Here, not only at the next block: a tool call shows no block until it is written whole.
            if thinking != nil { endThinking() }
            if parser != nil {
                for piece in parser?.feed(t) ?? [] { applyParsed(piece) }
                return
            }
            (text, isThinking) = (t, false)
        }
        appendStreamed(text, isThinking: isThinking)
    }

    private mutating func applyParsed(_ piece: ParsedPiece) {
        guard !repeatCut else { return }
        switch piece {
        case .text(let text): appendStreamed(text, isThinking: false)
        case .call(var call):
            call.id = "call-\(counter + 1)"
            stepCalls.append((appendToolCall(call), call))
        case .bareCall(var call):
            // The reply streamed as text, and at the end turned out to be one call: the text is retracted and the call takes
            // its place. (A reply cut off before this point keeps the JSON as text, like any cut-off reply.)
            let kept = blocks[replyStart...].filter { if case .assistantText = $0 { false } else { true } }
            for block in blocks[replyStart...] {
                indexByID[block.id] = nil
                if journaling, case .assistantText = block { journal.append(.removed(id: block.id)) }
            }
            blocks.replaceSubrange(replyStart..., with: kept)
            for i in replyStart..<blocks.count { indexByID[blocks[i].id] = i }
            dropStaleBlockFacts()
            openBlockID = nil
            call.id = "call-\(counter + 1)"
            stepCalls.append((appendToolCall(call), call))
        case .malformed(_, let reason):
            stepMalformed.append(reason)
            if failedBlocksAllowed > 0 {
                failedBlocksAllowed -= 1
                appendToolFailure(Self.unreadableCallResult(reason))
            }
        }
    }

    /// `watched` is false for an agent's reply, which `RepeatingText` never sees.
    private mutating func appendStreamed(_ fed: String, isThinking: Bool, watched: Bool = true) {
        let continuing = openBlockID.flatMap { id in openIsThinking == isThinking ? indexByID[id] : nil }
        if watched, continuing == nil {
            if openedTextBlock { repeating.resetText() }
            openedTextBlock = true
        }
        var text = fed
        var drop = 0
        if watched, let hit = repeating.text(fed) {
            text = String(fed.unicodeScalars.prefix(hit.keep))
            drop = hit.drop
            repeatCut = true
        }
        defer {
            if drop > 0, let id = openBlockID, let i = indexByID[id] { trimBlock(i, scalars: drop) }
        }
        if let i = continuing, let id = openBlockID {
            blocks[i].appendText(text)
            if journaling { journal.append(.text(id: id, appended: text)) }
            return
        }
        if isThinking {
            let id = nextID("t")
            append(.thinking(id: id, text: text))
            openBlockID = id
        } else {
            let id = nextID("a")
            append(.assistantText(id: id, text: text, modelName: modelName))
            openBlockID = id
        }
        openIsThinking = isThinking
    }

    private mutating func flushReply() {
        guard replyActive else { return }
        // After a cut, whatever the splitter and parser still hold is dropped.
        if !repeatCut {
            for output in splitter.flush() { apply(output) }
            if parser != nil { for piece in parser?.flush() ?? [] { applyParsed(piece) } }
        }
        parser = nil
        replyActive = false
        openBlockID = nil
        endThinking()
    }

    private mutating func addNotice(_ kind: NoticeKind, _ text: String) {
        append(.notice(id: nextID("n"), kind: kind, text: text))
    }

    public mutating func finishReply(_ result: GenerateResult?, stoppedText: String? = "Stopped.") {
        flushReply()
        guard let result else { return }
        switch result.stopReason {
        case .cancelled:
            if let stoppedText { addNotice(.info, stoppedText) }
        case .contextFull:
            addNotice(.error, "The conversation is longer than this model's context. "
                + "Start a new chat or raise the context length in model settings.")
        case .error:
            addNotice(.error, "The model stopped with an error.")
        case .endOfText, .maxTokens:
            break
        }
    }

    /// Adds a standalone notice between turns (for example the template-fallback info line).
    public mutating func appendNotice(_ kind: NoticeKind, _ text: String) {
        addNotice(kind, text)
    }

    /// Takes out the error notices that start with `prefix` (a save that failed and has since worked).
    public mutating func removeErrorNotices(startingWith prefix: String) {
        for i in blocks.indices.reversed() {
            guard case .notice(let id, .error, let text) = blocks[i], text.hasPrefix(prefix) else { continue }
            blocks.remove(at: i)
            indexByID[id] = nil
            for later in i..<blocks.count { indexByID[blocks[later].id] = later }
            if i < replyStart { replyStart -= 1 }
            if journaling { journal.append(.removed(id: id)) }
        }
    }

    /// Adds a compaction block at the end of the chat; returns its block id.
    @discardableResult
    public mutating func appendCompaction(_ record: CompactionRecord) -> String {
        let id = nextID("c")
        append(.compaction(id: id, record: record))
        return id
    }

    /// Removes the blocks of the reply in progress, and the calls and unreadable-call reasons it gathered.
    public mutating func discardReply() {
        if replyStart < blocks.count {
            toolRevision += 1
            for block in blocks[replyStart...] {
                indexByID[block.id] = nil
                if journaling { journal.append(.removed(id: block.id)) }
            }
            blocks.removeSubrange(replyStart...)
            dropStaleBlockFacts()
        }
        stepCalls = []
        stepMalformed = []
        parser = nil
        replyActive = false
        openBlockID = nil
    }

    public mutating func failReply(_ message: String) {
        flushReply()
        addNotice(.error, message)
    }

    public mutating func truncate(after blockID: String) {
        guard let i = indexByID[blockID], i + 1 < blocks.count else { return }
        for block in blocks[(i + 1)...] { indexByID[block.id] = nil }
        blocks.removeSubrange((i + 1)...)
        dropStaleBlockFacts()
        if journaling { journal.append(.truncated(after: blockID)) }
        toolRevision += 1
        openBlockID = nil
        replyActive = false
    }

    public mutating func replaceUserText(_ blockID: String, with text: String) {
        guard let i = indexByID[blockID], case .user(_, _, let images) = blocks[i] else { return }
        blocks[i] = .user(id: blockID, text: text, images: images)
        times[blockID] = now()   // an edited message is sent again
        if journaling { journal.append(.updated(blocks[i])) }
    }

    /// Records what a send carries: each image of the newest image messages that fit half the context goes as an image
    /// when the model can see, every other one as text. The thumbnails' badges read it. `cost` is what a block's pictures cost
    /// (``ImagePolicy/blockCost(_:_:)``).
    public mutating func recordImageDelivery(canSee: Bool, contextLength: Int = 0,
                                             available: (ChatBlock) -> Bool = { _ in true },
                                             clipSent: (ImageAttachment) -> Bool = { _ in true },
                                             cost: ((ChatBlock) -> Int)? = nil) {
        let covered = coveredByNewestCompaction()
        let seen = canSee ? ImagePolicy.imageMessageIndices(in: blocks, available: { !covered.contains($0.id) && available($0) },
                                                          contextLength: contextLength, cost: cost) : []
        for index in blocks.indices {
            guard case .user(let id, let text, var images) = blocks[index], !images.isEmpty else { continue }
            let flag = seen.contains(index)
            // A video whose frames are all gone goes as a line, even in a message that is sent.
            func flagged(_ image: ImageAttachment) -> Bool { flag && (image.clip == nil || clipSent(image)) }
            guard images.contains(where: { $0.sentAsImage != flagged($0) }) else { continue }
            for i in images.indices { images[i].sentAsImage = flagged(images[i]) }
            blocks[index] = .user(id: id, text: text, images: images)
            if journaling { journal.append(.updated(blocks[index])) }
        }
    }

    public func wireMessages(systemPrompt: String) -> [WireMessage] {
        wireMessages(systemPrompt: systemPrompt, images: .textOnly(contextLength: 0))
    }

    /// The chat as the model reads it. A model that can see gets the images of the newest messages that have images, while
    /// together they fit half the context, as `imagePaths`; every other image goes as recognised text.
    /// `pinned` is the card's pinned part; it rides in the compaction summary message, so a chat with no compaction ignores it.
    /// `systemPlainFrom` is the system message's `plainTextFrom`.
    public func wireMessages(systemPrompt: String, images: ImageSendContext, pinned: String? = nil,
                             systemPlainFrom: Int? = nil) -> [WireMessage] {
        let compaction = CompactionPlanner.newestRecord(in: blocks)
        let covered = compaction.map { CompactionPlanner.coveredIDs(of: $0.covered, in: blocks) } ?? []
        let summaryAfter = compaction?.covered.last?.last
        // A mark note was true for the stretch before the newest compaction only.
        let compactedAt = blocks.lastIndex { if case .compaction = $0 { true } else { false } }
        let clipped = Set(compaction?.clipped ?? [])
        let steps = clipped.isEmpty ? [:] : ToolSteps.numbers(in: blocks)
        let imageMessages = images.canSee
            ? ImagePolicy.imageMessageIndices(in: blocks, available: { !covered.contains($0.id) && ImagePolicy.isSendable($0, images) },
                                            contextLength: images.contextLength,
                                            cost: { ImagePolicy.blockCost($0, images) }) : []
        var messages: [WireMessage] = []
        if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(WireMessage(role: "system", content: systemPrompt, plainTextFrom: systemPlainFrom))
        }
        // The assistant message that tool blocks attach to, while only tool messages have followed it.
        var assistantIndex: Int?
        // The reply the calls in that message came from (nil: unknown, an older file, or none yet).
        var assistantReply: Int?
        // The current turn is what follows the newest user block; only its thinking goes back to the model.
        let turnStart = blocks.lastIndex { if case .user = $0 { true } else { false } } ?? -1
        // The thinking of the step in progress, for the next assistant message that step creates or extends. Thinking that
        // no message follows (a step cut after its thinking) is never sent.
        var pendingReasoning: [String] = []
        func giveReasoning(to i: Int, in messages: inout [WireMessage]) {
            guard !pendingReasoning.isEmpty else { return }
            let joined = pendingReasoning.joined(separator: "\n\n")
            messages[i].reasoningContent = messages[i].reasoningContent.map { $0 + "\n\n" + joined } ?? joined
            pendingReasoning = []
        }
        for (index, block) in blocks.enumerated() {
            if covered.contains(block.id) {
                // Skipped; the summary stands where the last covered range ends.
                if let compaction, block.id == summaryAfter { messages.append(CompactionPlanner.summaryMessage(compaction.summary, pinned: pinned)) }
                assistantIndex = nil
                assistantReply = nil
                continue
            }
            switch block {
            case .user(_, let text, let attachments):
                pendingReasoning = []
                if attachments.isEmpty {
                    messages.append(WireMessage(role: "user", content: text))
                } else {
                    let seen = imageMessages.contains(index)
                    let pictures = attachments.filter { $0.clip == nil }
                    let videos = attachments.filter { $0.clip != nil }
                    let resolved = seen ? pictures.map { ($0, images.path($0)) } : []
                    let gone = Set(resolved.filter { $0.1 == nil }.map { $0.0.id })
                    var moments: [UUID: [WireMoment]] = [:]
                    if seen { for video in videos { moments[video.id] = images.clipMoments(video.id) } }
                    let content = ImagePolicy.userContent(text: text, images: attachments, asImages: seen,
                                                          canSee: images.canSee, contextLength: images.contextLength,
                                                          unavailable: gone, momentCounts: moments.mapValues(\.count))
                    let clips = videos.compactMap { moments[$0.id] }.filter { !$0.isEmpty }
                    messages.append(WireMessage(role: "user", content: content,
                                                imagePaths: seen && !pictures.isEmpty ? resolved.compactMap { $0.1 } : nil,
                                                clips: clips.isEmpty ? nil : clips))
                }
                assistantIndex = nil
                assistantReply = nil
            case .assistantText(_, let text, _):
                if let i = assistantIndex, i == messages.count - 1 {
                    messages[i].content += text
                } else {
                    messages.append(WireMessage(role: "assistant", content: text))
                    assistantIndex = messages.count - 1
                    assistantReply = nil
                }
                giveReasoning(to: assistantIndex ?? messages.count - 1, in: &messages)
            case .tool(let toolID, let record):
                let wireCall = WireToolCall(id: record.call.id, name: record.call.name, arguments: record.call.arguments)
                // A call from another reply than the message's, with a result in between, is a later step: the model made it
                // after reading that result, so it gets a message of its own. Unmarked calls (older files) join, as they always did.
                if let i = assistantIndex, i != messages.count - 1, let was = assistantReply, let now = record.reply, was != now {
                    assistantIndex = nil
                }
                if let i = assistantIndex {
                    messages[i].toolCalls = (messages[i].toolCalls ?? []) + [wireCall]
                    if assistantReply == nil { assistantReply = record.reply }
                } else {
                    messages.append(WireMessage(role: "assistant", content: "", toolCalls: [wireCall]))
                    assistantIndex = messages.count - 1
                    assistantReply = record.reply
                }
                if let i = assistantIndex { giveReasoning(to: i, in: &messages) }
                var content = Self.toolContent(record)
                if let compactedAt, index < compactedAt { content = ContextMarks.withoutNote(content) }
                if clipped.contains(toolID), content.count > CompactionPlanner.clippedResultChars {
                    content = String(content.prefix(CompactionPlanner.clippedResultChars)) + "\n"
                        + CompactionPlanner.clipNotice(step: steps[toolID] ?? 0)
                }
                var paths: [String]?
                if record.hasModelImage, let file = record.snapshotFile {
                    if images.canSee, imageMessages.contains(index), let path = images.lookPath(file) {
                        paths = [path]
                    } else {
                        // The wrapper stays first; the line says what was there.
                        content += record.isPageLook
                            ? "\n[Earlier page image from \(record.url ?? "the page").]"
                            : "\n[Earlier image from this tool result.]"
                    }
                }
                var toolClips: [[WireMoment]]?
                if record.hasModelClip, images.canSee, imageMessages.contains(index),
                   let moments = images.toolClipMoments(record.call.id), !moments.isEmpty {
                    toolClips = [moments]
                } else if record.hasModelClip {
                    content += "\n" + ClipPolicy.earlierFramesLine
                }
                messages.append(WireMessage(role: "tool", content: content, toolCallID: record.call.id,
                                            name: record.call.name, imagePaths: paths, clips: toolClips))
            case .thinking(_, let text):
                guard index > turnStart else { break }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { break }
                // Thinking after a tool result opens the next step: its calls and text make a message of their own.
                if let i = assistantIndex, i != messages.count - 1 { assistantIndex = nil }
                pendingReasoning.append(trimmed)
            case .notice:
                // A notice ends the step in progress (a loop pause after a repeating-text cut): its thinking is never sent.
                pendingReasoning = []
            case .compaction:
                break
            }
        }
        return messages
    }

    /// The ids of the blocks the newest compaction covers; the wire skips them.
    public func coveredByNewestCompaction() -> Set<String> {
        CompactionPlanner.newestRecord(in: blocks).map { CompactionPlanner.coveredIDs(of: $0.covered, in: blocks) } ?? []
    }

    /// What the model reads as a tool's answer.
    static func toolContent(_ record: ToolBlockRecord) -> String {
        switch record.status {
        case .denied: record.result ?? "The user denied this tool call."
        case .notRun, .stopped: "Not run."
        default: record.result ?? ""
        }
    }
}
