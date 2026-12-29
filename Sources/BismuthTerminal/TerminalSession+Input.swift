import BismuthCore
import Foundation

/// Typed lines: approvals, the terminal's own `/` commands, and sending.
extension TerminalSession {
    // MARK: - Typed lines

    func handleInput(_ line: String) async throws -> Int32? {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        if pendingApproval != nil {
            switch text {
            case "a": try await answerApproval(always: false, deny: false); return nil
            case "A": try await answerApproval(always: true, deny: false); return nil
            case "d": try await answerApproval(always: false, deny: true); return nil
            default: break
            }
        }
        guard let local = LocalCommands.parse(text) else {
            try await send(line)
            return nil
        }
        switch local {
        case .approve: try await answerApproval(always: false, deny: false)
        case .always: try await answerApproval(always: true, deny: false)
        case .deny: try await answerApproval(always: false, deny: true)
        case .stop: showReplyContent(try await request(.stop))
        case .continueReply:
            if flags.pausedNoticeID == nil {
                printLines([style.apply(.dim, to: "Nothing to continue.")])
            } else {
                showReplyContent(try await request(.continueReply))
            }
        case .rerun: showReplyContent(try await request(.rerun))
        case .edit(let replacement): try await edit(replacement)
        case .thinking(let on): showReplyContent(try await request(.thinking(on)))
        case .showThinking(let on):
            showThinking = on
            printLines([style.apply(.dim, to: on ? "Thinking text will be shown." : "Thinking will show as a word count.")])
        case .show(let number): try await showStep(number)
        case .more: try await showEarlier()
        case .attach(let path):
            pendingImages.append(Self.absolute(path))
            printLines([style.apply(.dim, to: "Will attach \(Self.absolute(path)) to your next message.")])
        case .chats:
            if let chats = try await chatList() {
                let paused = flags.pausedNoticeID != nil && pendingApproval == nil ? chatID : nil
                printLines(ListRenderer.chats(chats, width: width(), style: style, now: Date(), paused: paused))
            }
        case .open(let target):
            if try await confirmSwitch(), try await openChat(target) { try await attach() }
        case .new(let message):
            if try await confirmSwitch(), try await newChat() {
                try await attach()
                if let message { try await send(message) }
            }
        case .delete(let target): _ = try await deleteChat(target, fromShell: false)
        case .goal(let text): try await editCard(.goal(text), done: "Goal set.")
        case .now(let text): try await editCard(.now(text), done: "Now set.")
        case .next(let text): try await editCard(.next(text), done: "Next set.")
        case .plan(let steps): try await editCard(.plan(steps), done: "Plan set to \(steps.count) step\(steps.count == 1 ? "" : "s").")
        case .undoClear:
            switch try await request(.undoClearTask) {
            case .ok: say("Task card restored.")
            case let reply: showReplyContent(reply)
            }
        case .queue:
            printLines(queuedItems.isEmpty ? [style.apply(.dim, to: "Nothing is queued.")] : queueLines())
        case .steer(let number):
            if let item = queueItem(number, newest: false) { showReplyContent(try await request(.steerQueued(itemID: item.id))) }
        case .drop(let number):
            if let item = queueItem(number, newest: true) { showReplyContent(try await request(.deleteQueued(itemID: item.id))) }
        case .pull(let number): try await pull(number)
        case .model(let number): try await model(number)
        case .usage(let line): printLines([style.apply(.dim, to: line)])
        case .exit: return 0
        case .help: printLines(LocalCommands.helpLines(server: serverCommands).map { style.apply(.dim, to: $0) })
        }
        return nil
    }

    func send(_ text: String) async throws {
        // What the server stores: trimmed, a leading `//` standing for a literal `/`.
        var stored = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if stored.hasPrefix("//") { stored.removeFirst() }
        sentEchoes.append(stored)
        let reply = try await request(.send(text: text, imagePaths: pendingImages))
        sentSomething = true
        lastSendRefused = false
        replyEnded = false
        sawStop = false
        if case .ok = reply { awaitingReply = true }
        if case .queued = reply { awaitingReply = true }
        if case .ok = reply {
            pendingImages = []
            holdPrompt = true
            return
        }
        if case .queued(let id) = reply {
            if let echo = sentEchoes.lastIndex(of: stored) { sentEchoes.remove(at: echo) }
            if !pendingImages.isEmpty { ownImages[id] = pendingImages }
            pendingImages = []
            holdPrompt = true
            printLines([style.apply(.dim, to: "Queued.")])
            return
        }
        if case .refused = reply { lastSendRefused = true }
        if let echo = sentEchoes.lastIndex(of: stored) { sentEchoes.remove(at: echo) }
        let dropped = pendingImages.count
        if case .refused = reply { pendingImages = [] }  // a bad path must not block every later message
        showReplyContent(reply)
        if case .refused = reply, dropped > 0 { say("The \(dropped == 1 ? "image was" : "\(dropped) images were") not attached.") }
    }

    /// The queued message a command names (1-based; the oldest or the newest when none is given), or says why not.
    func queueItem(_ number: Int?, newest: Bool) -> RemoteQueueItem? {
        guard !queuedItems.isEmpty else {
            printLines([style.apply(.dim, to: "Nothing is queued.")])
            return nil
        }
        let n = number ?? (newest ? queuedItems.count : 1)
        guard queuedItems.indices.contains(n - 1) else {
            printLines([style.apply(.dim, to: "There is no queued message \(n).")])
            return nil
        }
        return queuedItems[n - 1]
    }

    /// Takes a queued message back. The terminal has no line editor, so the text is printed to retype, and the
    /// terminal's own images for it go back into the pending ones.
    func pull(_ number: Int?) async throws {
        guard let item = queueItem(number, newest: true) else { return }
        if item.imageCount > 0, ownImages[item.id] == nil {
            printLines([style.apply(.dim, to: "Has pictures — edit it on the Mac")])
            return
        }
        switch try await request(.takeQueued(itemID: item.id)) {
        case .takenMessage(let id, let text, _):
            printLines(["Pulled back. Your message was:"] + wrapPlain(text))
            if let images = ownImages.removeValue(forKey: id), !images.isEmpty {
                pendingImages += images
                say("Its images will attach to your next message.")
            }
            showReplyContent(try await request(.confirmTaken(itemID: id)))
        case .ok:
            printLines([style.apply(.dim, to: "That message is no longer queued.")])
        case let reply:
            showReplyContent(reply)
        }
    }

    func answerApproval(always: Bool, deny: Bool) async throws {
        guard let blockID = pendingApproval else {
            printLines([style.apply(.dim, to: "Nothing is waiting for approval.")])
            return
        }
        let reply = try await request(deny ? .deny(blockID: blockID) : .approve(blockID: blockID, always: always))
        if case .refused = reply {} else { pendingApproval = nil }
        showReplyContent(reply)
    }

    /// Edits the task card as the user, the way the panel does.
    func editCard(_ edit: CardEdit, done: String) async throws {
        switch try await request(.editCard(edit)) {
        case .ok: say(done)
        case let reply: showReplyContent(reply)
        }
    }

    /// `/model` prints the numbered list and remembers it; `/model N` switches to row N of that list.
    func model(_ number: Int?) async throws {
        guard let number else {
            switch try await request(.models) {
            case .models(let models):
                lastModels = models.rows
                printLines(ListRenderer.models(models, width: width(), style: style))
            case let reply: showReplyContent(reply)
            }
            return
        }
        guard let rows = lastModels else {
            printLines([style.apply(.dim, to: "Type /model to see the numbered list first.")])
            return
        }
        guard rows.indices.contains(number - 1) else {
            printLines([style.apply(.dim, to: "There is no model \(number); /model lists \(rows.count).")])
            return
        }
        let row = rows[number - 1]
        if let reason = row.disabledReason {
            printLines(wrapPlain("\(row.name) can't be chosen: \(reason)"))
            return
        }
        switch try await request(.model(row.id)) {
        case .ok: say("Switching to \(row.name).")
        case let reply: showReplyContent(reply)
        }
    }

    func edit(_ replacement: String?) async throws {
        guard let last = mirror.blocks.last(where: { if case .user = $0.block { true } else { false } }),
              case .user(let id, let original, _) = last.block else {
            printLines([style.apply(.dim, to: "There is no message of yours to edit.")])
            return
        }
        guard let replacement, !replacement.isEmpty else {
            printLines(["Use /edit <new text>. Your last message was:"] + wrapPlain(original))
            return
        }
        showReplyContent(try await request(.edit(blockID: id, text: replacement)))
    }

    func showStep(_ number: Int) async throws {
        guard let blockID = stepBlocks[number] else {
            printLines([style.apply(.dim, to: "There is no step \(number).")])
            return
        }
        switch try await request(.fullBlock(blockID: blockID)) {
        case .blocks(let blocks, _): printLines(blocks.flatMap { fullLines($0) })
        case let reply: showReplyContent(reply)
        }
    }

    func showEarlier() async throws {
        guard hasMoreBefore, let oldest = oldestBlockID else {
            printLines([style.apply(.dim, to: "There is nothing earlier.")])
            return
        }
        switch try await request(.olderBlocks(before: oldest, count: Self.snapshotBlocks)) {
        case .blocks(let blocks, let more):
            hasMoreBefore = more
            oldestBlockID = blocks.first?.block.blockID ?? oldest
            mirror.blocks.insert(contentsOf: blocks, at: 0)
            var lines = [style.apply(.dim, to: "── Earlier ──")]
            for block in blocks { lines += render(block) }
            if more { lines.append(style.apply(.dim, to: "… /more for earlier messages")) }
            printLines(lines)
        case let reply:
            showReplyContent(reply)
        }
    }
}
