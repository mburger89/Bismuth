import BismuthAgents
import BismuthCore
import Foundation

/// A reply from Claude or Codex. It never takes the engine's turn: the message goes to the chat's `AgentConversation` and
/// what comes back is shown. Nothing the program sends is run, opened or obeyed.
extension ChatSession {
    static let agentsOffNotice = "Claude and Codex are switched off in Settings."

    public var agentKind: AgentKind? { agent?.kind }

    /// What a command for a local model, or for its task card, answers in an agent chat; nil in a local chat.
    public var unavailableLine: String? { agent.map { "Not available in chats with \($0.kind.name)." } }

    /// What a terminal or a phone picking a local model is answered in an agent chat; nil in a local chat. The window starts
    /// a new chat instead.
    var localModelRefusal: String? {
        agent.map { "This chat belongs to \($0.kind.name). Start a new chat to use a local model." }
    }

    /// The line a message with these attachments is refused with in this chat; nil when it can go.
    func agentRefusal(for images: [ImageAttachment]) -> String? {
        guard let agent, images.contains(where: { $0.clip != nil }) else { return nil }
        return "\(agent.kind.name) can't watch videos."
    }

    /// The status line: whose chat it is, and no figures.
    static func agentStatusLine(_ agent: ChatAgent) -> ChatStatus {
        ChatStatus(modelName: agent.title + ChatStatus.separator + ChatStatus.leavesThisMac, contextPercent: nil,
                   tokensPerSecond: nil)
    }

    /// The program's session is forgotten and its conversation ends, so the next message starts over with the chat in front.
    func forgetAgentSession() {
        closeConversation()
        agent?.session = nil
    }

    /// Whether a message would reach a program now: what a retry or an edit needs before it takes the old answer away.
    var agentCanAnswer: Bool {
        guard let conversation = openConversation() else { return false }
        return !(conversation is UnavailableConversation)
    }

    /// Answers the newest user message. A program that no longer has the conversation gets it once more, as a new one.
    /// Unless the program started on everything sent, its session is forgotten, so the next message carries the whole chat.
    func runAgentReply(_ agent: ChatAgent) async {
        guard let app else { return }
        agentUntaken = true
        app.setReached(nil, of: id)
        // Claude's limits are asked again once the reply is over, which waits for nothing of it.
        defer {
            if agent.kind == .claude, app.limitsAreStale(.claude) { Task { await app.checkClaudeLimits() } }
        }
        defer {
            if agentUntaken {
                forgetAgentSession()
                app.persist(self)
            }
        }
        guard app.agentsOn else {
            log.failReply(Self.agentsOffNotice)
            return
        }
        var retried = false
        while !stopRequested {
            // Looked up each time: a message steered in before a retry is the newest, and the one before it goes in front.
            guard let now = self.agent,
                  let at = log.blocks.lastIndex(where: { if case .user = $0 { true } else { false } }),
                  case .user(_, let text, let images) = log.blocks[at] else { return }
            // Without a session the program knows nothing of the chat: a new conversation, with the chat so far in front.
            let before = now.session == nil ? Array(log.blocks[..<at]) : []
            if now.session == nil, conversationUsed { closeConversation() }
            // The one that had this session may still be leaving.
            let deadline = ContinuousClock.now + .seconds(5)
            while app.isClosingAgent(of: id), !stopRequested, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !stopRequested else { break }
            let message = await agentMessage(text, images: images, before: before)
            guard !stopRequested, let conversation = openConversation() else { break }
            let failure = await agentAnswer(message, over: conversation, as: now)
            guard let failure else { return }
            if failure == .sessionGone {
                forgetAgentSession()
                app.persist(self)
                if !retried, !stopRequested {
                    retried = true
                    // The whole chat goes again, with nothing to show until it has been read.
                    showWorking(.reading)
                    continue
                }
            }
            guard case .limit(let text, var reached) = failure else {
                log.failReply(failure.line(now.kind))
                return
            }
            // Failed before the program said which limit: a full one the app already knows of.
            reached = reached ?? AgentLimits.reached(app.limits(of: now.kind))
            log.failReply(AgentFailure.limit(text, reached: reached).line(now.kind))
            app.setReached(reached.map { ReachedLimit(kind: now.kind, limit: $0, notice: log.blocks.last?.id) }, of: id)
            return
        }
        if stopRequested { log.appendNotice(.info, stoppedNotice) }
    }

    /// Sends `message` and shows what comes back until the reply's one final event. Returns why it failed; nil when it
    /// ended any other way, which is written to the chat here.
    private func agentAnswer(_ message: AgentMessage, over conversation: any AgentConversation,
                             as agent: ChatAgent) async -> AgentFailure? {
        conversationUsed = true
        agentUntaken = true
        agentTurns = 0
        agentReplyConversation = conversation
        let events = await conversation.send(message)
        // A Stop while the message was being handed over found no reply to stop.
        if stopRequested { await conversation.stop() }
        log.beginAgentReply(modelName: agent.title)
        var rows: [AgentToolRow] = []
        var ending: AgentEvent?
        var batches = AgentBatches(events).makeAsyncIterator()
        while ending == nil, let batch = await batches.next() {
            for event in batch where ending == nil {
                switch event {
                case .finished, .stopped, .failed: ending = event
                // What another conversation took over from is no longer this chat's.
                default: if (self.conversation ?? conversation) === conversation { apply(event, to: &rows, of: agent) }
                }
            }
        }
        agentReplyConversation = nil
        // A steer under way belongs to this reply: it lands, or goes back to the queue, before the reply is over.
        await agentSteering?.value
        agentSteering = nil
        // No turn began for these: they are part of the chat all the same.
        placeHeldSteers()
        hideWorking()
        for row in rows {
            log.updateTool(row.block) { if $0.status == .running { $0.status = .stopped } }
        }
        switch ending {
        case .finished?:
            log.finishReply(nil)
        case _ where stopRequested, .stopped?:
            log.finishReply(nil)
            log.appendNotice(.info, stoppedNotice)
        case .failed(let failure)?:
            log.finishReply(nil)
            return failure
        default:
            log.finishReply(nil)
            return .crashed
        }
        return nil
    }

    private func apply(_ event: AgentEvent, to rows: inout [AgentToolRow], of agent: ChatAgent) {
        switch event {
        case .session(let session):
            // Every turn starts with this. The first is the message's own; a later one is a steered message's.
            agentTurns += 1
            if agentTurns > 1 { placeHeldSteers() }
            agentUntaken = !agentHeldSteers.isEmpty
            // Saved at once: a quit straight afterwards must not lose the program's id for the chat.
            guard self.agent?.kind == agent.kind, self.agent?.session != session else { return }
            self.agent?.session = session
            app?.persist(self)
        case .models(let models):
            if agent.kind == .codex { app?.noteCodexModels(models) }
        case .text(let piece):
            markFirstToken()
            if Self.canBeRead(piece) { hideAgentWorking() }
            log.applyAgentText(piece)
        case .thinking(let piece):
            if Self.canBeRead(piece) { hideAgentWorking() }
            log.applyAgentThinking(piece)
        case .toolStarted(let id, let name, let input):
            hideAgentWorking()
            let call = ToolCall(id: id, name: name, arguments: input)
            // Sent again while it runs, a call takes its new arguments: Codex learns late what a search looks for.
            if let row = rows.last(where: { $0.call == id }), isRunning(row.block) {
                log.updateTool(row.block) { $0.call = call }
            } else {
                rows.append(AgentToolRow(call: id, name: name, block: log.appendToolCall(call)))
            }
        case .toolFinished(let id, let result, let failed):
            guard let row = rows.last(where: { $0.call == id }) else { return }
            log.updateTool(row.block) { record in
                // A refused call stays refused.
                guard record.status == .running else { return }
                record.status = failed ? .failed : .done
                record.result = result
                record.finishedAt = Date()
            }
            showWorking(.working)
        case .refused(let tool):
            if let row = rows.last(where: { $0.name == tool }), isRunning(row.block) {
                log.updateTool(row.block) { $0.status = .denied }
            } else {
                let block = log.appendToolCall(ToolCall(id: "refused-\(rows.count)", name: tool, arguments: [:]))
                log.updateTool(block) { $0.status = .denied }
            }
        case .finished, .stopped, .failed:
            break
        }
    }

    /// Claude sends empty pieces, and Codex may open with line breaks alone: neither shows, so the working row stays.
    private static func canBeRead(_ piece: String) -> Bool { piece.contains { !$0.isWhitespace } }

    /// While a steered message waits for its turn, what still arrives is the old answer: the working row stays.
    private func hideAgentWorking() {
        if agentHeldSteers.isEmpty { hideWorking() }
    }

    private func isRunning(_ block: String) -> Bool {
        log.blocks.contains { if case .tool(block, let record) = $0 { record.status == .running } else { false } }
    }

    // MARK: - Steering

    /// Hands a message marked to steer to the running reply, after any that was marked before it.
    func steerAgent(_ id: String) {
        let previous = agentSteering
        agentSteering = Task {
            await previous?.value
            await self.sendAgentSteer(id)
        }
    }

    private func sendAgentSteer(_ id: String) async {
        guard let item = queue.items.first(where: { $0.id == id }), case .steering = item.state else { return }
        guard let conversation = agentReplyConversation, !stopRequested else {
            queue.unmarkSteering(id)
            queueChanged()
            return
        }
        // It may reach the program from here on, so it can't be taken back.
        agentSteerID = id
        defer { agentSteerID = nil }
        let message = await agentMessage(item.text, images: item.images, before: [])
        let turns = agentTurns
        if await conversation.steer(message) {
            agentHeldSteers.append(id)
            // Its turn may have begun while the program was still being told.
            if agentTurns > max(turns, 1) {
                placeHeldSteers()
            } else {
                agentUntaken = true
                showWorking(.working)
            }
        } else {
            queue.unmarkSteering(id)
            queueChanged()
        }
    }

    /// Puts the steered messages the program has taken into the chat, below the answer so far; the reply goes on under them.
    func placeHeldSteers() {
        let sent = agentHeldSteers.compactMap { queue.remove($0) }
        agentHeldSteers = []
        guard !sent.isEmpty else { return }
        log.finishReply(nil)
        for message in sent { log.appendUser(message.text, images: message.images, steered: true) }
        log.beginAgentReply(modelName: agent?.title ?? "")
        app?.persist(self)
        queueChanged()
    }

    // MARK: - The message

    /// `text` and its pictures as the program takes them. With `before`, the chat so far goes in front, with its newest
    /// pictures as far as one message allows.
    private func agentMessage(_ text: String, images: [ImageAttachment], before: [ChatBlock]) async -> AgentMessage {
        var pictures: [AgentPicture] = []
        var lines = text.isEmpty ? [] : [text]
        for image in images where image.clip == nil {
            if let picture = await agentPicture(image) { pictures.append(picture) } else { lines.append("[picture: \(image.name)]") }
        }
        var sending: [ImageAttachment] = []
        var earlier: [AgentPicture] = []
        for image in ChatTranscript.pictures(of: before, limit: max(0, ComposerModel.imagesPerMessage - pictures.count)) {
            guard let picture = await agentPicture(image) else { continue }
            sending.append(image)
            earlier.append(picture)
        }
        let body = lines.joined(separator: "\n")
        return AgentMessage(text: ChatTranscript.text(of: before, before: body, sending: sending),
                            pictures: earlier.reversed() + pictures)
    }

    /// The picture's scaled copy, read off the main actor; nil when its file is gone.
    private func agentPicture(_ image: ImageAttachment) async -> AgentPicture? {
        guard let store = app?.attachmentStore else { return nil }
        let original = store.url(chatID: id, file: image.file)
        return await Task.detached(priority: .userInitiated) {
            let file = (try? await ImageScaling.modelCopy(of: original)) ?? original
            guard let data = try? Data(contentsOf: file) else { return nil }
            // Intake keeps only PNG and JPEG.
            let jpeg = ["jpg", "jpeg"].contains(file.pathExtension.lowercased())
            return AgentPicture(mediaType: jpeg ? "image/jpeg" : "image/png", data: data)
        }.value
    }
}

/// A tool call of the running reply and the block that shows it.
private struct AgentToolRow {
    var call: String
    var name: String
    var block: String
}

/// A reply's events in batches, as `GenerateBatches` gives a local reply's pieces: each step hands over everything that
/// arrived since the last one, so a burst costs the main actor one hop. A single consumer.
struct AgentBatches: AsyncSequence, Sendable {
    typealias Element = [AgentEvent]

    fileprivate final class Mailbox: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [AgentEvent] = []
        func put(_ event: AgentEvent) { lock.withLock { waiting.append(event) } }
        var count: Int { lock.withLock { waiting.count } }
        func take() -> [AgentEvent] {
            lock.withLock {
                defer { waiting = [] }
                return waiting
            }
        }
    }

    private let box: Mailbox
    private let signals: AsyncStream<Void>

    init(_ events: AsyncStream<AgentEvent>) {
        let box = Mailbox()
        // One waiting signal is enough: it stands for everything in the box.
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        Task.detached(priority: .userInitiated) {
            for await event in events {
                box.put(event)
                signal.yield()
            }
            signal.finish()
        }
        self.box = box
        self.signals = signals
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(signals: signals.makeAsyncIterator(), box: box) }

    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var signals: AsyncStream<Void>.AsyncIterator
        fileprivate let box: Mailbox

        /// What has arrived and not been handed over (tests wait on it).
        var pending: Int { box.count }

        mutating func next() async -> [AgentEvent]? {
            while await signals.next() != nil {
                let batch = box.take()
                if !batch.isEmpty { return batch }
            }
            let rest = box.take()
            return rest.isEmpty ? nil : rest
        }
    }
}
