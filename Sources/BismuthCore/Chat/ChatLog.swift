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

    private var indexByID: [String: Int] = [:]
    private var counter = 0
    private var splitter = ThinkingSplitter()
    private var modelName = ""
    private var replyActive = false
    /// Id of the block currently receiving streamed text, with its kind.
    private var openBlockID: String?
    private var openIsThinking = false
    /// Index of the first block of the reply in progress.
    private var replyStart = 0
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

    public init(blocks: [ChatBlock] = []) {
        self.blocks = blocks
        for (i, block) in blocks.enumerated() { indexByID[block.id] = i }
        counter = blocks.compactMap { block in
            Int(block.id.drop(while: { !$0.isNumber }))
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
        indexByID[block.id] = blocks.count
        blocks.append(block)
        if journaling { journal.append(.appended(block)) }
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

    private mutating func dropStaleSteeredIDs() {
        if !steeredUserIDs.isEmpty { steeredUserIDs = steeredUserIDs.filter { indexByID[$0] != nil } }
    }

    /// Adds a tool block for a call the model made, queued for approval or running; returns its block id. Text that
    /// streams afterwards starts a new block.
    @discardableResult
    public mutating func appendToolCall(_ call: ToolCall) -> String {
        let id = nextID("k")
        append(.tool(id: id, record: ToolBlockRecord(call: call, status: .running)))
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
        blocks[i] = .tool(id: id, record: record)
        if journaling { journal.append(.updated(blocks[i])) }
        toolRevision += 1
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
    public mutating func beginReply(modelName: String, parser: ToolCallParser? = nil, failedBlocksAllowed: Int = 0,
                                    repeatPrime: String = "") {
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
        splitter = ThinkingSplitter(startsInThinking: false)
        replyActive = true
        openBlockID = nil
        replyStart = blocks.count
    }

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
                parser = parserSeed
                stepCalls = []
                stepMalformed = []
            }
            openBlockID = nil
            return
        case .thinking(let t): (text, isThinking) = (t, true)
        case .answer(let t):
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

    private mutating func appendStreamed(_ fed: String, isThinking: Bool) {
        let continuing = openBlockID.flatMap { id in openIsThinking == isThinking ? indexByID[id] : nil }
        if continuing == nil {
            if openedTextBlock { repeating.resetText() }
            openedTextBlock = true
        }
        var text = fed
        var drop = 0
        if let hit = repeating.text(fed) {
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
            dropStaleSteeredIDs()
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
        dropStaleSteeredIDs()
        if journaling { journal.append(.truncated(after: blockID)) }
        toolRevision += 1
        openBlockID = nil
        replyActive = false
    }

    public mutating func replaceUserText(_ blockID: String, with text: String) {
        guard let i = indexByID[blockID], case .user(_, _, let images) = blocks[i] else { return }
        blocks[i] = .user(id: blockID, text: text, images: images)
        if journaling { journal.append(.updated(blocks[i])) }
    }

    /// Records what a send carries: each image of the two newest image messages goes as an image when the model can see,
    /// every other one as text. The thumbnails' badges read it.
    public mutating func recordImageDelivery(canSee: Bool, contextLength: Int = 0,
                                             available: (ChatBlock) -> Bool = { _ in true }) {
        let covered = coveredByNewestCompaction()
        let seen = canSee ? ImagePolicy.imageMessageIndices(in: blocks, available: { !covered.contains($0.id) && available($0) },
                                                          contextLength: contextLength) : []
        for index in blocks.indices {
            guard case .user(let id, let text, var images) = blocks[index], !images.isEmpty else { continue }
            let flag = seen.contains(index)
            guard images.contains(where: { $0.sentAsImage != flag }) else { continue }
            for i in images.indices { images[i].sentAsImage = flag }
            blocks[index] = .user(id: id, text: text, images: images)
            if journaling { journal.append(.updated(blocks[index])) }
        }
    }

    public func wireMessages(systemPrompt: String) -> [WireMessage] {
        wireMessages(systemPrompt: systemPrompt, images: .textOnly(contextLength: 0))
    }

    /// The chat as the model reads it. A model that can see gets the images of the two most recent user messages that
    /// have images as `imagePaths`; every other image goes as recognised text.
    /// `pinned` is the card's pinned part; it rides in the compaction summary message, so a chat with no compaction ignores it.
    public func wireMessages(systemPrompt: String, images: ImageSendContext, pinned: String? = nil) -> [WireMessage] {
        let compaction = CompactionPlanner.newestRecord(in: blocks)
        let covered = compaction.map { CompactionPlanner.coveredIDs(of: $0.covered, in: blocks) } ?? []
        let summaryAfter = compaction?.covered.last?.last
        let clipped = Set(compaction?.clipped ?? [])
        let steps = clipped.isEmpty ? [:] : ToolSteps.numbers(in: blocks)
        let imageMessages = images.canSee
            ? ImagePolicy.imageMessageIndices(in: blocks, available: { !covered.contains($0.id) && ImagePolicy.isSendable($0, images) },
                                            contextLength: images.contextLength) : []
        var messages: [WireMessage] = []
        if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(WireMessage(role: "system", content: systemPrompt))
        }
        // The assistant message that tool blocks attach to, while only tool messages have followed it.
        var assistantIndex: Int?
        for (index, block) in blocks.enumerated() {
            if covered.contains(block.id) {
                // Skipped; the summary stands where the last covered range ends.
                if let compaction, block.id == summaryAfter { messages.append(CompactionPlanner.summaryMessage(compaction.summary, pinned: pinned)) }
                assistantIndex = nil
                continue
            }
            switch block {
            case .user(_, let text, let attachments):
                if attachments.isEmpty {
                    messages.append(WireMessage(role: "user", content: text))
                } else {
                    let seen = imageMessages.contains(index)
                    let resolved = seen ? attachments.map { ($0, images.path($0)) } : []
                    let gone = Set(resolved.filter { $0.1 == nil }.map { $0.0.id })
                    let content = ImagePolicy.userContent(text: text, images: attachments, asImages: seen,
                                                          canSee: images.canSee, contextLength: images.contextLength,
                                                          unavailable: gone)
                    messages.append(WireMessage(role: "user", content: content,
                                                imagePaths: seen ? resolved.compactMap { $0.1 } : nil))
                }
                assistantIndex = nil
            case .assistantText(_, let text, _):
                if let i = assistantIndex, i == messages.count - 1 {
                    messages[i].content += text
                } else {
                    messages.append(WireMessage(role: "assistant", content: text))
                    assistantIndex = messages.count - 1
                }
            case .tool(let toolID, let record):
                let wireCall = WireToolCall(id: record.call.id, name: record.call.name, arguments: record.call.arguments)
                if let i = assistantIndex {
                    messages[i].toolCalls = (messages[i].toolCalls ?? []) + [wireCall]
                } else {
                    messages.append(WireMessage(role: "assistant", content: "", toolCalls: [wireCall]))
                    assistantIndex = messages.count - 1
                }
                var content = Self.toolContent(record)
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
                        content += record.origin != nil
                            ? "\n[Earlier image from this tool result.]"
                            : "\n[Earlier page image from \(record.url ?? "the page").]"
                    }
                }
                messages.append(WireMessage(role: "tool", content: content, toolCallID: record.call.id,
                                            name: record.call.name, imagePaths: paths))
            case .thinking, .notice, .compaction:
                break
            }
        }
        return messages
    }

    private func coveredByNewestCompaction() -> Set<String> {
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
