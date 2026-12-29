import BismuthCore
import Foundation

/// What the session prints: the snapshot, then each event as it arrives. Text streams straight out with a column
/// counter; a settled block is never printed again.
extension TerminalSession {
    var renderer: BlockRenderer { BlockRenderer(width: width(), style: style, showThinking: showThinking) }

    // MARK: - Low-level output

    /// Moves off a shown prompt, so what prints next starts on a fresh line.
    private func leavePrompt() {
        if promptShown {
            output.write("\n")
            promptShown = false
        }
    }

    /// Ends a half-written streamed line and settles the block that was streaming.
    func finishLine() {
        if let current = streaming {
            streaming = nil
            if column > 0 {
                output.write("\n")
                column = 0
            }
            if !current.visible, current.summarize, let block = block(current.id) {
                rawLines(renderer.render(block, stepNumber: nil))
            }
        } else if column > 0 {
            output.write("\n")
            column = 0
        }
        leavePrompt()
    }

    /// Writes whole lines; the caller has settled any streaming.
    func rawLines(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        leavePrompt()
        output.write(lines.joined(separator: "\n") + "\n")
    }

    func printLines(_ lines: [String]) {
        finishLine()
        rawLines(lines)
    }

    func refreshPrompt() {
        guard chatID != nil, !promptShown, !holdPrompt, column == 0, streaming == nil, !flags.generating || pendingApproval != nil || flags.pausedNoticeID != nil else { return }
        output.write("> ")
        promptShown = true
    }

    /// Streamed text: wraps at the width with a column counter, and cuts a word only when the line is full.
    private func stream(_ text: String, dim: Bool) {
        let clean = Wrap.sanitized(text)
        guard !clean.isEmpty else { return }
        leavePrompt()
        let limit = max(Wrap.minimumWidth, width())
        var out = ""
        for character in clean {
            if character == "\n" {
                out.append("\n")
                column = 0
                continue
            }
            let columns = Wrap.columns(of: character)
            if column + columns > limit {
                out.append("\n")
                column = 0
                if character == " " { continue }
            }
            out.append(character)
            column += columns
        }
        output.write(dim ? style.apply(.dim, to: out) : out)
    }

    func wrapPlain(_ text: String) -> [String] {
        Wrap.sanitized(text).split(separator: "\n", omittingEmptySubsequences: false).flatMap { line -> [String] in
            let words = line.split(separator: " ").map { Wrap.Word(text: String($0), attrs: []) }
            return Wrap.fill(words, width: max(Wrap.minimumWidth, width()), first: "", rest: "", style: style)
        }
    }

    func showReplyContent(_ reply: RemoteReply) {
        switch reply {
        case .line(let text), .refused(let text): printLines(wrapPlain(text))
        case .card(let card): printLines(renderer.renderCard(card))
        case .models(let models): printLines(ListRenderer.models(models, width: width(), style: style))
        default: break
        }
    }

    func block(_ id: String) -> RemoteBlock? { mirror.blocks.last { $0.block.blockID == id } }

    // MARK: - Blocks

    private func number(_ id: String) -> Int {
        if let known = stepNumbers[id] { return known }
        let next = stepNumbers.count + 1
        stepNumbers[id] = next
        stepBlocks[next] = id
        return next
    }

    /// A block as lines; tool blocks are numbered for `/show N`.
    func render(_ block: RemoteBlock) -> [String] {
        if case .tool(let id, let record) = block.block {
            noteTool(id, record)
            let waiting = ToolSteps.waitingIDs(in: toolOrder.compactMap { key in toolRecords[key].map { .tool(id: key, record: $0) } })
            return renderer.render(block, stepNumber: number(id), waiting: waiting.contains(id))
        }
        return renderer.render(block, stepNumber: nil)
    }

    /// The whole of a block, for `/show N`: a tool's result without the 20-line cut.
    func fullLines(_ block: RemoteBlock) -> [String] {
        guard case .tool(_, let record) = block.block, let result = record.result else { return render(block) }
        let header = renderer.render(RemoteBlock(block: .tool(id: block.block.blockID, record: ToolBlockRecord(
            call: record.call, status: record.status, result: nil))), stepNumber: nil)
        let body = Wrap.sanitized(result).split(separator: "\n", omittingEmptySubsequences: false).flatMap {
            Wrap.hardSplit(String($0), columns: max(Wrap.minimumWidth, width()) - 2).map { "  " + style.apply(.dim, to: $0) }
        }
        return header + body
    }

    private static func isFinished(_ status: ToolStatus) -> Bool {
        switch status {
        case .awaitingApproval, .running, .waitingForBrowser: false
        default: true
        }
    }

    /// Remembers a tool block's latest record, awaiting ones too (they print no header, but later calls wait for them).
    func noteTool(_ id: String, _ record: ToolBlockRecord) {
        if toolRecords[id] == nil { toolOrder.append(id) }
        toolRecords[id] = record
    }

    private func tool(_ block: RemoteBlock, id: String, record: ToolBlockRecord) {
        // A header already printed may name less than the call does now: an agent's search learns its query late.
        let renamed = toolRecords[id].map { $0.call.arguments != record.call.arguments } ?? false
        noteTool(id, record)
        switch record.status {
        case .awaitingApproval:
            return  // the approval line says it
        case .running, .waitingForBrowser:
            guard toolPrinted[id] == nil || renamed else { return }
            toolPrinted[id] = false
            printLines(Array(render(block).prefix(1)))
        default:
            guard toolPrinted[id] != true else { return }
            let hadHeader = toolPrinted[id] != nil
            toolPrinted[id] = true
            var lines = render(block)
            if hadHeader, !renamed {
                // The header is already on screen with "running"; print how it ended and the result.
                lines.removeFirst()
                let (text, attrs) = BlockRenderer.statusText(record.status)
                lines.insert("  " + style.apply(attrs, to: text), at: 0)
            }
            printLines(lines)
        }
    }

    private func beginStreaming(_ id: String, visible: Bool, dim: Bool, summarize: Bool) {
        streaming = Streaming(id: id, visible: visible, dim: dim, summarize: summarize)
    }

    private func appended(_ block: RemoteBlock) {
        finishLine()
        switch block.block {
        case .user(_, let text, _):
            if let echo = sentEchoes.firstIndex(of: text) {
                sentEchoes.remove(at: echo)  // the terminal already echoed what was typed
            } else {
                rawLines(render(block))
            }
        case .assistant(let id, let text, _):
            beginStreaming(id, visible: true, dim: false, summarize: false)
            stream(text, dim: false)
        case .thinking(let id, let text):
            beginStreaming(id, visible: showThinking, dim: true, summarize: !showThinking)
            if showThinking { stream(text, dim: true) }
        case .tool(let id, let record):
            tool(block, id: id, record: record)
        case .notice, .compaction:
            rawLines(render(block))
        }
    }

    /// The notice only says what happened; this says that the reply waits, and what to type.
    /// Not in a one-shot run: a script reads that, and the program is gone before anything could be typed.
    static let pausedHint = "Waiting for you: /continue to go on, /stop to end, or type a message."

    // MARK: - Events

    func handle(_ event: RemoteEvent) {
        if sentSomething, case .blockAppended(let new) = event, case .notice(_, .error, let text) = new.block {
            sawErrorNotice = true
            if text.hasPrefix(saveFailedNoticePrefix) { sawSaveNotice = true }
        }
        switch event {
        case .blockAppended(let new) where { if case .user = new.block { true } else { false } }():
            break
        case .flagsChanged, .cardChanged, .chatListChanged, .loadChanged, .queueChanged:
            break
        default:
            holdPrompt = false
        }
        switch event {
        case .blockAppended(let new):
            if block(new.block.blockID) != nil {
                handle(.blockChanged(new))
                return
            }
            mirror.apply(event)
            appended(new)
        case .textAppended(let id, let text):
            guard let current = block(id) else { return }
            mirror.apply(event)
            switch current.block {
            case .assistant:
                if streaming?.id != id {
                    finishLine()
                    beginStreaming(id, visible: true, dim: false, summarize: false)
                }
                stream(text, dim: false)
            case .thinking:
                if streaming?.id != id {
                    finishLine()
                    beginStreaming(id, visible: showThinking, dim: true, summarize: false)
                }
                if showThinking { stream(text, dim: true) }
            default: break
            }
        case .blockChanged(let changed):
            guard block(changed.block.blockID) != nil else { return }  // a block this view never had
            mirror.apply(event)
            guard case .tool(let id, let record) = changed.block else { return }
            if pendingApproval == id, record.status != .awaitingApproval { pendingApproval = nil }
            tool(changed, id: id, record: record)
        case .blocksTruncated:
            mirror.apply(event)
            if let pending = pendingApproval, block(pending) == nil { pendingApproval = nil }
            printLines([style.apply(.dim, to: "── Rewound ──")])
        case .blockRemoved(let id):
            mirror.apply(event)
            if pendingApproval == id { pendingApproval = nil }
        case .cardChanged:
            break  // `/task` shows the card when asked
        case .flagsChanged(let new):
            let wasGenerating = flags.generating
            let oldName = flags.modelName ?? modelName
            // A name that marked leaving must not outlive its chat as the fallback.
            if ChatStatus.marksLeaving(modelName) { modelName = new.modelName }
            let wasPaused = flags.pausedNoticeID != nil
            flags = new
            if new.generating { awaitingReply = false }
            if new.generating, !wasGenerating { (replyEnded, sawStop) = (false, false) }
            if new.stopping { sawStop = true }
            if wasGenerating, !new.generating { replyEnded = !sawStop }
            if !new.generating { holdPrompt = false }
            var line: String?
            if wasGenerating, !new.generating {
                holdPrompt = false
                finishLine()
                stopRequested = false
                line = statusLine()
                if let line { rawLines([line]) }
            }
            // The Mac gave the open chat to an agent, or took it back: said before anything is typed into it. With no local
            // model chosen it then sends no name.
            if line == nil, new.modelName != oldName,
               ChatStatus.marksLeaving(new.modelName) || ChatStatus.marksLeaving(oldName) {
                printLines([style.apply(.dim, to: new.modelName.map(Wrap.sanitizedLine) ?? "Local chat")])
            }
            if !finishRunAtEnd, !wasPaused, new.pausedNoticeID != nil { printLines([style.apply(.dim, to: Self.pausedHint)]) }
        case .loadChanged(let line):
            if let line { printLines([style.apply(.dim, to: Wrap.sanitizedLine(line))]) }
        case .approvalNeeded(let blockID, let tool, let arguments):
            pendingApproval = blockID
            var origin: ToolOrigin?
            if case .tool(_, let record)? = block(blockID)?.block { origin = record.origin }
            printLines([renderer.approvalLine(tool: tool, arguments: arguments, origin: origin)])
        case .chatSwitched(let id, let newTitle):
            if id == chatID { break }
            printLines(["Switched to \"\(Wrap.sanitizedLine(newTitle))\"."])
            action = .reattach
        case .queueChanged(let items):
            let changed = items != queuedItems
            setQueue(items)
            if changed, !items.isEmpty { printLines(queueLines()) }
        case .chatListChanged, .unknown:
            break
        case .fellBehind:
            printLines([style.apply(.dim, to: "fell behind, reattaching")])
            action = reconnect != nil ? .reconnect : .reattach
        }
    }

    // MARK: - Status line

    /// `model · Ctx ▇▇▇░░░░ 42% · 38 tok/s`, dim (the context part amber or red when it fills up); nil with no figures,
    /// except in a chat that leaves the Mac, which has none and is named all the same.
    /// The model name gives way first on a narrow terminal.
    func statusLine() -> String? {
        let status = ChatStatus(flags: flags, fallbackModelName: modelName)
        guard status.isMeasured || ChatStatus.marksLeaving(status.modelName) else { return nil }
        let separator = ChatStatus.separator
        var tail = ""
        if let context = status.contextText { tail += separator + context }
        if let speed = status.speedText { tail += separator + speed }
        var modelText: String?
        if let name = status.modelName {
            let clean = Wrap.sanitizedLine(name)
            modelText = Wrap.truncated(clean, to: max(4, width() - displayWidth(tail)))
        }
        // Without a model the first separator is not wanted.
        var parts: [String] = []
        if let modelText { parts.append(style.apply(.dim, to: modelText)) }
        if let context = status.contextText {
            var attrs: TextAttrs = .dim
            switch status.contextLevel {
            case .amber: attrs.insert(.yellow)
            case .red: attrs.insert(.red)
            default: break
            }
            parts.append(style.apply(attrs, to: context))
        }
        if let speed = status.speedText { parts.append(style.apply(.dim, to: speed)) }
        return parts.joined(separator: style.apply(.dim, to: separator))
    }

    // MARK: - Snapshot

    func show(_ snapshot: RemoteSnapshot) {
        finishLine()
        let previous = chatID
        if snapshot.chatID != chatID {
            stepNumbers = [:]
            stepBlocks = [:]
        }
        chatID = snapshot.chatID
        title = snapshot.title
        mirror = RemoteMirror(blocks: snapshot.blocks)
        flags = snapshot.flags
        modelName = snapshot.modelName
        stopRequested = false
        toolPrinted = [:]
        toolOrder = []
        toolRecords = [:]
        sentEchoes = []
        oldestBlockID = snapshot.blocks.first?.block.blockID
        hasMoreBefore = snapshot.hasMoreBefore
        pendingApproval = nil
        // Events held while the request waited predate this snapshot; it already shows them (or they are the old
        // chat's). Typed lines and interrupts stay.
        backlog.removeAll { if case .server = $0 { true } else { false } }
        if snapshot.chatID != previous { pendingImages = []; ownImages = [:] }
        setQueue(snapshot.queue ?? [])

        var head = Wrap.sanitizedLine(snapshot.title)
        if let model = snapshot.modelName {
            let name = " · " + Wrap.sanitizedLine(model)
            // The title gives way, not the word that the chat leaves the Mac.
            if ChatStatus.marksLeaving(model) {
                head = Wrap.truncated(head, to: max(4, max(Wrap.minimumWidth, width()) - displayWidth(name)))
            }
            head += name
        }
        if snapshot.sandboxOff == true { head += " · sandbox off" }
        var lines = [style.apply(.bold, to: Wrap.truncated(head, to: max(Wrap.minimumWidth, width())))]
        if let load = snapshot.loadLine { lines.append(style.apply(.dim, to: Wrap.sanitizedLine(load))) }
        if !snapshot.card.isEmpty { lines += renderer.renderCard(snapshot.card) }
        var awaiting: (id: String, tool: String, arguments: String, origin: ToolOrigin?)?
        for block in snapshot.blocks {
            if case .tool(let id, let record) = block.block, record.status == .awaitingApproval {
                noteTool(id, record)
                awaiting = (id, record.call.name, BlockRenderer.argumentText(record.call.arguments), record.origin)
                continue
            }
            if case .tool(let id, let record) = block.block { toolPrinted[id] = Self.isFinished(record.status) }
            lines += render(block)
        }
        if snapshot.hasMoreBefore { lines.append(style.apply(.dim, to: "… /more for earlier messages")) }
        if let awaiting {
            pendingApproval = awaiting.id
            lines.append(renderer.approvalLine(tool: awaiting.tool, arguments: awaiting.arguments, origin: awaiting.origin))
        }
        if !queuedItems.isEmpty { lines += queueLines() }
        if !finishRunAtEnd, snapshot.flags.pausedNoticeID != nil { lines.append(style.apply(.dim, to: Self.pausedHint)) }
        rawLines(lines)
    }

    // MARK: - Queue

    /// Takes a new queue, forgetting the images of messages that left it.
    func setQueue(_ items: [RemoteQueueItem]) {
        queuedItems = items
        let present = Set(items.map(\.id))
        ownImages = ownImages.filter { present.contains($0.key) }
    }

    /// `Queued: 1 first · 2 second (2 images) · steering…`, wrapped to the width and dim.
    func queueLines() -> [String] {
        let parts = queuedItems.enumerated().map { index, item -> String in
            var part = "\(index + 1) " + Wrap.sanitizedLine(item.text)
            if item.imageCount > 0 { part += " (\(item.imageCount) image\(item.imageCount == 1 ? "" : "s"))" }
            switch item.state {
            case .queued: break
            case .steering: part += " · steering…"
            case .taken: part += " · editing " + (item.takenBy.map { $0 == "Terminal" ? "in Terminal" : "on \($0)" } ?? "elsewhere")
            }
            return part
        }
        return wrapPlain("Queued: " + parts.joined(separator: " · ")).map { style.apply(.dim, to: $0) }
    }
}
