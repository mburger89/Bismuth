import BismuthCore
import CryptoKit
import Foundation

/// What the user chose for a tool call that asked first.
enum ToolApproval: Sendable {
    case allowOnce, allowAlways, deny, stopped
    /// A queued message was chosen to steer: the call is declined and the reply moves on to that message.
    case steered
}

/// State of one user turn's tool loop, and the loop's fixed strings and limits.
struct ToolTurn {
    /// Generate steps taken so far.
    var steps = 0
    /// True once a web tool ran in this turn: shell and other non-read-only calls then ask.
    var tainted = false
    /// True when web content (and not only MCP outside content) set `tainted`; it picks the wording of the ask reason.
    var taintedByWeb = false
    /// True once a files or shell tool result is in the history or was made this turn (R20).
    var readLocalData = false
    /// Unreadable tool calls so far.
    var malformedCount = 0
    /// True from a compaction until a step's calls finish: a second compaction before then means the step cannot fit.
    var compactedSinceStep = false
    /// True once a step's full context was answered by a compaction and a retry, until a step's calls finish.
    var contextFullRetried = false
    /// True once the run's first tool call has had its chance to seed the card's goal.
    var goalSeeded = false
    /// Repeated calls and cycles of this run; a steer starts it over.
    var loopGuard = LoopGuard()
    /// Set when a call ended in a loop: the reply pauses once the step's calls are settled.
    var pauseRequested = false
    /// The pause asked for is for one page opened again and again.
    var pauseSamePage = false
    /// A digest of the picture the call just run returned, for the guard to tell two screenshots apart; nil for none.
    var imageID: String?
    /// The kept tail of a repeating text the model was cut in, for the next generate to count from (set by the text watch).
    var repeatPrime: String?

    static func stepCapNotice(_ limit: Int) -> String {
        "Stopped after \(limit) tool steps. Send a message to let it continue."
    }

    static let denied = "The user denied this tool call."

    static func malformedNotice(_ reason: String) -> String {
        "The model kept writing tool calls Bismuth couldn't read: \(reason)"
    }
}

extension ChatSession {
    /// True when the history holds a result from a tool in one of `groups`.
    func historyHasResult(from groups: Set<ToolGroup>, app: AppModel) -> Bool {
        let tools = app.tools
        return log.blocks.contains { block in
            guard case .tool(_, let record) = block, record.result != nil,
                  [.done, .failed, .blocked].contains(record.status) else { return false }
            // Names of MCP tools can change, so their records say where they came from.
            if record.origin != nil { return groups.contains(.mcp) }
            guard let group = tools.specs.first(where: { $0.name == record.call.name })?.group else { return false }
            return groups.contains(group)
        }
    }

    /// True when the history holds a page from this Mac or the local network: its address says so, or the user was asked.
    func historyHasLocalPage() -> Bool {
        log.blocks.contains { block in
            guard case .tool(_, let record) = block, record.result != nil, record.origin == nil,
                  [.done, .failed, .blocked].contains(record.status) else { return false }
            return record.userAllowed == true && record.askReason?.hasPrefix(PermissionPolicy.localReason) == true
                || record.url.flatMap { URL(string: $0) }.map(NetworkTarget.isLocalLiteral) == true
        }
    }

    /// True when the history holds a result from an MCP server that sends outside content.
    func historyHasOutsideMCPResult() -> Bool {
        log.blocks.contains { block in
            guard case .tool(_, let record) = block, record.result != nil, record.origin?.outsideContent == true,
                  [.done, .failed, .blocked].contains(record.status) else { return false }
            return true
        }
    }

    /// Settles calls that will not run: they read as stopped or not run.
    func settle(_ calls: [(blockID: String, call: ToolCall)], as status: ToolStatus) {
        for (id, _) in calls {
            log.updateTool(id) { record in
                if record.status == .running || record.status == .awaitingApproval {
                    record.status = status
                    record.result = status == .stopped ? nil : "Not run."
                }
            }
            markFinished(id)
        }
    }

    /// Stamps the time a call settled; a call still waiting or running is left alone.
    func markFinished(_ blockID: String) {
        log.updateTool(blockID) { record in
            switch record.status {
            case .done, .failed, .blocked, .denied, .stopped, .notRun:
                if record.finishedAt == nil { record.finishedAt = Date() }
            case .awaitingApproval, .waitingForBrowser, .running:
                break
            }
        }
    }

    /// Handles what one generate step produced: unreadable calls, then each call in order. Returns false when the turn
    /// must end (Stop, a second unreadable call, or the step cap).
    func runToolCalls(_ calls: [(blockID: String, call: ToolCall)], malformed: [String], turn: inout ToolTurn,
                      app: AppModel) async -> Bool {
        for reason in malformed {
            turn.malformedCount += 1
            if turn.malformedCount >= 2 {
                settle(calls, as: .notRun)
                log.appendNotice(.error, ToolTurn.malformedNotice(reason))
                return false
            }
        }
        if !turn.goalSeeded, let first = calls.first {
            turn.goalSeeded = true
            seedGoalFromRequest(after: first.blockID)
        }
        if !calls.isEmpty {
            // The engine is free while calls wait for approval or run.
            releaseEngineTurn(app)
            claimPaused = true
            for (index, entry) in calls.enumerated() {
                // A call the guard skips is answered in `processCall`; any other counts once it has settled.
                let key = LoopGuard.key(entry.call)
                let skipsCall = skipDecision(key, turn.loopGuard) != .run
                turn.imageID = nil
                let carryOn = await processCall(entry.blockID, entry.call, turn: &turn, app: app)
                markFinished(entry.blockID)
                if carryOn, !skipsCall { noteLoop(entry.blockID, key: key, turn: &turn, app: app) }
                // After the guard's note, so the mark note stays in front of every other note and the guard never sees it.
                if carryOn { noteContextMark(entry.blockID) }
                if carryOn {
                    // A loop pauses the reply after this step: its other calls are not run.
                    if turn.pauseRequested, index + 1 < calls.count {
                        settle(Array(calls[(index + 1)...]), as: .notRun)
                        break
                    }
                    // A steer waits for the step boundary: later calls are not run, and a running call is never cut.
                    if queue.hasSteering, index + 1 < calls.count {
                        settle(Array(calls[(index + 1)...]), as: .notRun)
                        break
                    }
                    continue
                }
                settle(Array(calls[(index + 1)...]), as: .stopped)
                return false
            }
        }
        // A step finished: compacting is allowed again, and a full context gets its one retry back.
        turn.compactedSinceStep = false
        turn.contextFullRetried = false
        app.persist(self)
        // Read every step, so a change in Settings applies from the next step of a running turn. 0 is no limit.
        if await reachedStepLimit(turn: turn, app: app) { return false }
        if turn.pauseRequested {
            turn.pauseRequested = false
            await pauseForLoop(turn: &turn, app: app)
            if stopRequested {
                log.appendNotice(.info, stoppedNotice)
                return false
            }
        }
        if claimPaused {
            claimPaused = false
            showWaitForEngine(app)
            _ = await takeEngineTurn(app, atFront: true)
        }
        return !stopRequested
    }

    /// `status` is how the repeated call ended. A page counts as opened again only where one was opened: a link that could
    /// not be followed, or a read of the page that is open, does not.
    private func askForPause(sameCall call: ToolCall, status: ToolStatus, turn: inout ToolTurn) {
        turn.pauseRequested = true
        turn.pauseSamePage = call.name == "web_open" || call.name == "web_follow" && status == .done
    }

    /// Hands a settled call to the loop guard: a repeat of an earlier result gets its note, a loop asks for the pause.
    /// Denied, not-run and stopped calls never count.
    private func noteLoop(_ blockID: String, key: LoopGuard.Key, turn: inout ToolTurn, app: AppModel) {
        guard let step = ToolSteps.number(of: blockID, in: log.blocks), let block = ToolSteps.block(step: step, in: log.blocks),
              [.done, .failed, .blocked].contains(block.record.status) else { return }
        // A call that may have changed something makes every other call's earlier result stale.
        if let spec = app.tools.tool(named: block.record.call.name)?.spec, !spec.isReadOnly {
            turn.loopGuard.changed(except: key)
        }
        switch turn.loopGuard.ran(key, result: block.record.result ?? "", image: turn.imageID,
                                  status: block.record.status, step: step) {
        case .none:
            break
        case .note(let earlier):
            // `read_file` already carries its own note for a repeat.
            guard block.record.call.name != "read_file" || RepeatRead.noteLength(in: block.record.result ?? "") == 0 else { break }
            log.updateTool(blockID) { $0.result = LoopGuard.note(step: earlier) + "\n" + ($0.result ?? "") }
        case .pause:
            turn.pauseRequested = true
        }
    }

    /// Puts the note for a context mark just crossed in front of the first settled call's result after the crossing.
    /// A call with no result (stopped) leaves the mark for the next one.
    private func noteContextMark(_ blockID: String) {
        guard let step = ToolSteps.number(of: blockID, in: log.blocks), let block = ToolSteps.block(step: step, in: log.blocks),
              block.record.result != nil, [.done, .failed, .blocked, .denied].contains(block.record.status),
              let mark = contextMarks.crossed(percent: contextMarkPercent) else { return }
        log.updateTool(blockID) { $0.result = ContextMarks.note(mark: mark) + ($0.result ?? "") }
    }

    /// Whether this turn has used its steps. Read every step, so a change in Settings applies at once. Says so in the chat
    /// when it has, and the run ends on the limit.
    func reachedStepLimit(turn: ToolTurn, app: AppModel) async -> Bool {
        let limit = await app.currentPermissions().maxToolSteps
        guard limit > 0, turn.steps >= limit else { return false }
        log.appendNotice(.info, ToolTurn.stepCapNotice(limit))
        endedOnLimit = true
        return true
    }

    /// What the guard says about a call, except that a call whose earlier picture is no longer sent as one runs.
    private func skipDecision(_ key: LoopGuard.Key, _ guardState: LoopGuard) -> LoopGuard.Decision {
        switch guardState.decide(key) {
        case .run: .run
        case .skip(let steps), .skipAndPause(let steps): picturesGone(inSteps: steps) ? .run : guardState.decide(key)
        }
    }

    /// Whether one of these steps returned a picture that the next send will not carry as a picture: it goes as text because
    /// the pictures outgrew half the context, or a compaction covers it. Judged on the last send's image context, as
    /// `generateParams` will judge the next one; a model that cannot see has none and its results hold their text.
    private func picturesGone(inSteps steps: [Int]) -> Bool {
        guard let context = lastImageContext, context.canSee else { return false }
        let covered = log.coveredByNewestCompaction()
        let sent = ImagePolicy.imageMessageIndices(in: log.blocks, available: { !covered.contains($0.id) && ImagePolicy.isSendable($0, context) },
                                                   contextLength: context.contextLength, cost: { ImagePolicy.blockCost($0, context) })
        for step in steps {
            guard let found = ToolSteps.block(step: step, in: log.blocks), found.record.hasModelImage || found.record.hasModelClip,
                  let index = log.blocks.firstIndex(where: { $0.id == found.id }) else { continue }
            if !sent.contains(index) { return true }
        }
        return false
    }

    /// What the read-only file tools need to check a path, as the tool run will see it.
    private func readContext(settings: PermissionSettings, app: AppModel) -> ToolContext {
        let work = BismuthPaths.workDirectory(chatID: id, environment: ["BISMUTH_DATA_DIR": app.dataDirectory.path])
        return ToolContext(chatID: id, resultBudgetTokens: 1, scopes: settings.scopes, home: app.toolHome, workDirectory: work,
                           dataDirectory: app.dataDirectory,
                           videos: ToolVideos(attached: attachedVideos(), store: app.attachmentStore))
    }

    /// Decides, asks if needed and runs one call. Returns false when Stop ended the turn.
    private func processCall(_ blockID: String, _ call: ToolCall, turn: inout ToolTurn, app: AppModel) async -> Bool {
        // The third identical call with the same result is answered without running or asking; later ones also pause the reply.
        if !stopRequested {
            let key = LoopGuard.key(call)
            switch skipDecision(key, turn.loopGuard) {
            case .run:
                // The note says the result is above. A picture that goes as text or not at all (the half-context budget, a
                // compaction) is not, so that read runs again; the pause of a fourth read still holds.
                if case .skipAndPause = turn.loopGuard.decide(key) { askForPause(sameCall: call, status: turn.loopGuard.skipStatus(key), turn: &turn) }
            case .skip(let steps), .skipAndPause(let steps):
                let sameCall = if case .skipAndPause = turn.loopGuard.decide(key) { true } else { false }
                finish(blockID, turn.loopGuard.skipStatus(key), LoopGuard.skipNote(steps: steps))
                if let step = ToolSteps.number(of: blockID, in: log.blocks),
                   turn.loopGuard.skipped(key, step: step) == .pause {
                    if sameCall { askForPause(sameCall: call, status: turn.loopGuard.skipStatus(key), turn: &turn) } else { turn.pauseRequested = true }
                }
                return true
            }
        }
        if ChatTools.isChatTool(call.name) {
            if stopRequested { settle([(blockID, call)], as: .stopped); return false }
            return await runChatTool(blockID, call, app: app)
        }
        // The parser accepts any name in lookup mode: only what was sent or is a switched-on MCP tool of this run may run.
        let reachable = currentOffer?.mode != .lookup || sentToolNames.contains(call.name) || currentOffer?.mcpNames.contains(call.name) == true
        guard reachable, let tool = app.tools.tool(named: call.name) else {
            finish(blockID, .failed, FindTools.unknownName(call.name, offer: currentOffer))
            return !stopRequested
        }
        if stopRequested { settle([(blockID, call)], as: .stopped); return false }
        if let origin = tool.spec.origin {
            let stored = ToolOrigin(server: origin.server, tool: origin.tool, outsideContent: origin.outsideContent,
                                    unsandboxed: origin.unsandboxed)
            log.updateTool(blockID) { $0.origin = stored }
        }
        var settings = await app.currentPermissions()
        let level = permissionLevel ?? settings.level
        let target = tool.spec.group == .web ? await tool.targetURL(for: call) : nil
        var local = false
        if let target { local = await NetworkTarget.isLocal(target) }
        let facts = await approvalFacts(for: call, tool: tool, blockID: blockID, level: level, readLocalData: turn.readLocalData)
        var decision = PermissionPolicy.decide(tool.spec, settings: settings, level: level, tainted: turn.tainted,
                                               readLocalData: turn.readLocalData, opensLocalAddress: local,
                                               taintedByWeb: turn.taintedByWeb, quotedCall: facts.quotedCall,
                                               composedAddress: facts.composedAddress, allowedSite: facts.allowedSite,
                                               shellAllowedOnce: facts.shellAllowedOnce)
        // A video the user attached to this chat, named by its name, was given to the chat already: no question, unless the
        // user's own rule for the tool says to ask. A refusal (never, tools off) stands.
        if case .ask = decision, settings.rule(for: tool.spec) != .ask,
           WatchVideoTool.attachedVideo(for: call, in: attachedVideos()) != nil {
            decision = .run
        }
        if case .ask(let reason) = decision, call.name == "web_follow", let target {
            decision = .ask(reason: PermissionPolicy.naming(target, reason))
        }
        switch decision {
        case .deny(let reason):
            finish(blockID, .denied, reason)
            return true
        case .ask(let reason):
            // No question for a read that is certain to fail (nothing there, or refused whatever is there): it is answered
            // with the text the tool itself would give. Nothing is read, so `readLocalData` stays as it is.
            if reason == nil, level == .askFirst, !turn.tainted, settings.rule(for: tool.spec) == nil,
               tool.spec.isReadOnly, tool.spec.group == .files {
                let context = readContext(settings: settings, app: app)
                if let text = await Task.detached(operation: { ReadCheck.skipText(call, context: context) }).value {
                    if stopRequested { log.updateTool(blockID) { $0.status = .stopped }; return false }
                    finish(blockID, .failed, text)
                    return true
                }
            }
            log.updateTool(blockID) { $0.status = .awaitingApproval; $0.askReason = reason }
            app.persist(self)
            var waited = false
            beforeApproval?()
            let choice = await withCheckedContinuation { (c: CheckedContinuation<ToolApproval, Never>) in
                if stopRequested {
                    c.resume(returning: .stopped)
                } else if queue.hasSteering {
                    // A steer that came while the permissions were read waits for no answer.
                    c.resume(returning: .steered)
                } else {
                    approvals[blockID] = c
                    app.sleepGuard.approvalWaitStarted()
                    app.pushApprovalNeeded(chatID: id, blockID: blockID)
                    waited = true
                }
            }
            // Approve, deny and Stop all resume the continuation, so this is the one place a wait ends.
            if waited { app.sleepGuard.approvalWaitEnded() }
            switch choice {
            case .stopped:
                log.updateTool(blockID) { $0.status = .stopped }
                return false
            case .deny, .steered:
                finish(blockID, .denied, ToolTurn.denied)
                return true
            case .allowAlways:
                keepAllowed(blockID, app: app, alwaysAfterRead: tool.spec.group == .shell && turn.readLocalData)
                await app.addAlwaysRule(for: tool.spec)
                if stopRequested { log.updateTool(blockID) { $0.status = .stopped; $0.result = nil }; return false }
            case .allowOnce:
                keepAllowed(blockID, app: app)
            }
            // The user may have changed a scope while the prompt was open: the run uses the current ones.
            settings = await app.currentPermissions()
        case .run:
            break
        }
        return await run(tool, blockID, call, settings: settings, local: local, turn: &turn, app: app)
    }

    /// Saved with the chat: later questions look for it.
    private func keepAllowed(_ blockID: String, app: AppModel, alwaysAfterRead: Bool = false) {
        log.updateTool(blockID) {
            $0.userAllowed = true
            if alwaysAfterRead { $0.userAllowedAlways = true }
        }
        app.persist(self)
    }

    /// The note for a read of a file this session already read, unchanged since: after a read that returned the whole file,
    /// any range; otherwise the same range. "" when it is new, the file changed, or the earlier read is no longer in the chat.
    /// Remembers this read for the next one.
    func repeatReadNote(_ probe: (key: RepeatRead.Key, stamp: RepeatRead.Stamp), blockID: String, result: String) -> String {
        defer {
            fileReads[probe.key] = (blockID, probe.stamp)
            if RepeatRead.isWholeFile(result: result, offset: probe.key.offset) {
                wholeFileReads[probe.key.path] = (blockID, probe.stamp)
            }
        }
        for earlier in [wholeFileReads[probe.key.path], fileReads[probe.key]].compactMap({ $0 }) where earlier.stamp == probe.stamp {
            if let step = doneReadStep(earlier.blockID) { return RepeatRead.note(step: step) + "\n" }
        }
        return ""
    }

    /// The step number of a finished `read_file` block still in the chat.
    private func doneReadStep(_ blockID: String) -> Int? {
        var step = 0
        for case .tool(let id, let record) in log.blocks {
            step += 1
            guard id == blockID else { continue }
            return record.call.name == "read_file" && record.status == .done ? step : nil
        }
        return nil
    }

    private func finish(_ blockID: String, _ status: ToolStatus, _ result: String) {
        log.updateTool(blockID) { $0.status = status; $0.result = result }
        app?.persist(self)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The videos the user attached to this chat, oldest first, as `watch_video` may find them by name. Only the user's own
    /// attachments count, each with the path stored for it.
    func attachedVideos() -> [AttachedVideo] {
        var found: [AttachedVideo] = []
        for case .user(_, _, let images) in log.blocks {
            for image in images {
                guard let clip = image.clip else { continue }
                found.append(AttachedVideo(name: image.name, seconds: clip.seconds, width: clip.pixelWidth ?? image.pixelWidth,
                                           height: clip.pixelHeight ?? image.pixelHeight, sourcePath: clip.sourcePath))
            }
        }
        return found
    }

    /// Runs the tool off the main actor; a Stop cancels its task.
    private func run(_ tool: any BismuthTool, _ blockID: String, _ call: ToolCall, settings: PermissionSettings, local: Bool,
                     turn: inout ToolTurn, app: AppModel) async -> Bool {
        // Stop may have landed during an await since the decision; nothing may start after it.
        if stopRequested {
            log.updateTool(blockID) { $0.status = .stopped; $0.result = nil }
            return false
        }
        log.updateTool(blockID) { $0.status = .running }
        let work = BismuthPaths.workDirectory(chatID: id, environment: ["BISMUTH_DATA_DIR": app.dataDirectory.path])
        // The shell tool creates the folder on first use, inside its detached run.
        let store = app.snapshotStore
        let chatID = id
        let images = ToolImages(canSee: app.loadedCanSeeImages) { data, fileExtension in
            let file = try store.save(data, chatID: chatID, blockID: "read-\(UUID().uuidString)", fileExtension: fileExtension)
            return store.url(chatID: chatID, file: file)
        }
        var made = ToolContext(chatID: id, resultBudgetTokens: toolResultBudgetTokens(contextLength: app.loadedContextLength),
                               scopes: settings.scopes, home: app.toolHome, workDirectory: work,
                               dataDirectory: app.dataDirectory, images: images,
                               videos: ToolVideos(attached: attachedVideos(), store: app.attachmentStore))
        made.approvedLocal = local
        let context = made
        let task = Task.detached { try await tool.run(call, context: context) }
        toolTask = task
        runningToolBlockID = blockID
        defer { toolTask = nil; runningToolBlockID = nil }
        var stopped = false
        do {
            let out = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            var text = out.text
            // A picture is handed over afresh each time: no repeat-read note, and the read is not remembered for one.
            let hasPicture = out.imageForModel != nil || out.imageShown != nil
            if call.name == "read_file", !out.isError, out.blockedReason == nil, !stopRequested, !hasPicture,
               let probe = await Task.detached(operation: { RepeatRead.probe(call, context: context) }).value {
                text = repeatReadNote(probe, blockID: blockID, result: out.text) + text
            }
            if let jpeg = out.snapshot {
                turn.imageID = Self.digest(jpeg)
            } else if let file = out.imageForModel {
                let bytes = await Task.detached { try? Data(contentsOf: file) }.value
                turn.imageID = bytes.map(Self.digest) ?? file.lastPathComponent
            }
            var snapshotFile: String?
            if let image = out.imageForModel ?? out.imageShown, !stopRequested {
                snapshotFile = image.lastPathComponent
            } else if let jpeg = out.snapshot, !stopRequested {
                snapshotFile = await app.saveSnapshot(jpeg, chatID: id, blockID: blockID)
            }
            // A Stop that landed as the frames were saved: they are not kept.
            var keptClip = out.clipForModel
            if stopRequested, let clip = keptClip {
                let store = app.attachmentStore, chat = id
                Task.detached { for file in clip.frameFiles { try? FileManager.default.removeItem(at: store.url(chatID: chat, file: file)) } }
                keptClip = nil
            }
            log.updateTool(blockID) { [text, keptClip] record in
                record.result = text
                record.clip = (out.isError || out.blockedReason != nil) ? nil : keptClip
                record.url = out.url
                record.snapshotFile = snapshotFile
                if snapshotFile != nil || record.clip != nil, toolPicturesStartHidden == true { record.pictureHidden = true }
                if out.imageForModel != nil, snapshotFile != nil { record.modelImage = true }
                record.status = out.blockedReason != nil ? .blocked : (out.isError ? .failed : .done)
            }
        } catch is CancellationError {
            stopped = true
            log.updateTool(blockID) { $0.status = .stopped }
        } catch {
            log.updateTool(blockID) { $0.status = .failed; $0.result = "\(error.localizedDescription)" }
        }
        if !stopped, tool.spec.group == .web { turn.tainted = true; turn.taintedByWeb = true }
        if !stopped, tool.spec.origin?.outsideContent == true { turn.tainted = true }
        // A page from this Mac or the home network is local data too.
        if !stopped, tool.spec.group != .web || local || historyHasLocalPage() { turn.readLocalData = true }
        app.persist(self)
        return !stopped && !stopRequested
    }
}
