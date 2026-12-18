# Queued Messages and Steering Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** While a reply runs, Send queues the message in a per-chat queue above the prompt box; each queued message can be
steered into the running reply, deleted, or pulled back to edit; the queue sends itself when the reply ends — the same on
the Mac window, the iPhone app and the terminal attach.

**Architecture:** The queue lives on the Mac's `ChatSession` (a pure `MessageQueue` value plus session methods). The reply
loop takes steered messages at step boundaries (cutting a streaming generate without counting it as Stop). The window
composer, the control server (phone and terminal) and the phone app are views of that one queue; the wire protocol goes
to version 3 with new requests, a reply, a snapshot field and a `queueChanged` event.

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, BismuthWire package (shared with the phone), SwiftUI (phone,
repo `~/Developer/BismuthMobile`).

**Spec:** `docs/superpowers/specs/2026-12-18-queued-messages-design.md` (approved 2026-12-18).

## Global Constraints

- No text added to the model's prompt. A queued or steered message is a plain user message; several join with `"\n\n"`.
  `NoContentSteeringTests` must pass unchanged (no allowlist edits).
- `ComposerKeystrokeCostTests` budget 47 element requests per keystroke holds, with an empty queue and with a non-empty
  one.
- `RemoteProtocol.version = 3`; `RemoteProtocol.phoneVersions = 2...3`. A version-2 phone keeps today's behaviour (send
  during a reply refused with `ControlServer.stillRunning`, no queue shown).
- Images per message: `ComposerModel.imagesPerMessage` (8).
- Copy, verbatim: `Steer`, `Send`, `Steering…`, `Sent while working`, `Editing on iPhone`, `Editing in Terminal`,
  `Nothing is running; sending the queue.`, `Has pictures — edit it on the Mac`, `Queued.`
- Taker labels: phone connections `iPhone`, terminal connections `Terminal`.
- Tests never touch the real engine, home folder, Keychain or zsh: fake engine as `ToolTurnTests`/`ChatSessionTests` do,
  temp dirs, `MemorySecretStore`, `ScriptedPtySpawner`.
- Builds and tests through the lock, with ≥ 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter <X>`.
- Worktrees: `~/Developer/worktrees/bismuth/queue-<n>`; the phone in `~/Developer/worktrees/bismuthmobile/queue-8` with
  `BISMUTH_WIRE_PATH` pointing at the feature branch's `Packages/BismuthWire`.
- Feature branch `feat/queued` from master `f4f7754`; phone branch `feat/queued` in BismuthMobile.
- No bare `git stash`; never commit `.superpowers/`; MetalUI gaps go to the MetalUI session, not worked around.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 Terminal pull-back prints the text.** The terminal reads cooked-mode lines (`Console.readLoop`), with no line
  editor to pre-fill. `/pull` takes the message out of the queue and prints it ("Pulled back. Your message was:" plus the
  wrapped text), like `/edit` shows the last message; the terminal's own images go back to its pending images.
- **R2 Steered marks live beside the log.** `ChatLog.steeredUserIDs` (persisted as `ChatRecord.steeredUserIDs`, sent as
  `RemoteBlock.steered`) instead of a new field on `.user`, so no pattern match on `.user` changes.
- **R3 One request for send-or-queue.** `send`/`sendImages` stay; a v3 client gets `.queued(itemID:)` when the Mac queued it.
- **R4 A steer whose images don't fit the context** goes back to `.queued` and is sent when the reply ends (where the
  normal refusal shows).
- **R5 A steer pending when a final answer ends normally** continues the reply with it (one more step), rather than ending
  and starting a new reply.

## Review Focus

1. Two devices act on one queued message at the same moment (Steer on the phone, × on the Mac; take versus steer) →
   exactly one effect, never sent twice, no crash. *Test in Task 2 and Task 3.*
2. Stop (or the step limit) right after Steer, before the next step → the steered message goes back to the queue's front
   and is sent when the reply ends. *Test in Task 4.*
3. Steer lands just as the generate finishes normally with tool calls → none of that generate's calls run; the reply
   continues with the message. *Test in Task 4.*
4. The user switches chats, or the last holder lets go of the chat, while it has a queue → the session stays live and the
   queue sends when the reply ends. *Test in Task 3.*
5. The chat is deleted while its queue holds images → queue dropped, image files removed, nothing sent. *Test in Task 3.*

---

### Task 1: Wire protocol v3

**Files:**
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift`
- Modify: `Packages/BismuthWire/Sources/BismuthWire/ChatRecord.swift`
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/QueueWireTests.swift` (create; match the package's test folder name)

**Interfaces — Produces:**
```swift
public enum QueueItemState: String, Codable, Sendable { case queued, steering, taken }
public struct RemoteQueueItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String; public var text: String; public var imageCount: Int
    public var state: QueueItemState; public var takenBy: String?   // "iPhone" / "Terminal" when taken
}
// RemoteRequest, new cases (v3):
case steerQueued(itemID: String), deleteQueued(itemID: String), takeQueued(itemID: String), confirmTaken(itemID: String)
// RemoteReply, new cases (add to knownCases):
case queued(itemID: String)
case takenMessage(itemID: String, text: String, imageCount: Int)
// RemoteEvent, new case (add to knownCases):
case queueChanged([RemoteQueueItem])
// RemoteSnapshot: public var queue: [RemoteQueueItem]?   (init parameter defaulting to nil)
// RemoteBlock:    public var steered: Bool?             (init parameter defaulting to nil)
// ChatRecord:     public var steeredUserIDs: [String]?  (absent in older files)
// RemoteFlags:    public var compactionProgress: Double? (0…1 while compacting; init parameter defaulting to nil)
RemoteProtocol.version = 3; RemoteProtocol.phoneVersions = 2...3
```

- [ ] **Step 1: Write failing tests** — `queueItemRoundTrips`, `newRequestsRoundTrip` (each of the four), `queuedAndTakenRepliesRoundTrip`,
  `queueChangedEventRoundTrips`, `snapshotWithoutQueueDecodesAsNil` (a v2 snapshot JSON → `queue == nil`),
  `remoteBlockWithoutSteeredDecodesAsNil`, `flagsWithoutProgressDecodeAsNil`, `recordWithoutSteeredIDsDecodes` (an existing record JSON → `steeredUserIDs == nil`),
  `versionsAre3And2to3` (`#expect(RemoteProtocol.version == 3)`, `#expect(RemoteProtocol.phoneVersions == 2...3)`),
  `negotiateV2PhoneWithV3MacPicks2` (`negotiate(phone: 2...2, mac: 2...3) == .success(2)`).
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire` (through the lock) — expect compile failures.
- [ ] **Step 3: Implement** the types and cases above; extend `knownCases` sets; keep `RemoteRequest` non-tolerant.
- [ ] **Step 4: Run** the wire tests, then the whole Mac suite's compile (`swift build`, through the lock): existing
  exhaustive switches over `RemoteReply`/`RemoteEvent`/`RemoteRequest` get the minimal case added (no behaviour; later
  tasks fill them in). Expected: PASS / builds.
- [ ] **Step 5: Commit** `Wire v3: queue items, requests, replies and event`.

### Task 2: Steered marks in the log, and the MessageQueue value

**Files:**
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift`
- Create: `Sources/BismuthKit/App/MessageQueue.swift`
- Test: `Tests/BismuthCoreTests/ChatLogSteeredTests.swift`, `Tests/BismuthKitTests/MessageQueueTests.swift`

**Interfaces — Produces:**
```swift
// ChatLog
public private(set) var steeredUserIDs: Set<String>
public mutating func appendUser(_ text: String, images: [ImageAttachment] = [], steered: Bool = false) -> String
public mutating func restoreSteered(_ ids: Set<String>)                 // used when loading a record
public mutating func finishReply(_ result: GenerateResult?, stoppedText: String? = "Stopped.")  // nil: no notice on .cancelled
// truncate/remove paths drop ids that no longer exist.

// MessageQueue.swift (BismuthKit)
public enum QueueState: Equatable, Sendable { case queued, steering(order: Int), taken(by: SessionHolder, label: String) }
public struct QueuedMessage: Identifiable, Equatable, Sendable {
    public let id: String            // "q1", "q2", … unique within the session
    public var text: String
    public var images: [ImageAttachment]
    public var state: QueueState
    public let holder: SessionHolder // who queued it
}
public struct MessageQueue: Equatable, Sendable {
    public private(set) var items: [QueuedMessage]
    public var isEmpty: Bool
    public var hasSteering: Bool
    public mutating func add(text: String, images: [ImageAttachment], holder: SessionHolder) -> String
    public mutating func remove(_ id: String) -> QueuedMessage?                       // nil when missing or taken
    public mutating func markSteering(_ id: String) -> Bool                          // only from .queued
    public mutating func takeSteers() -> [QueuedMessage]                             // removes .steering, in steer order
    public mutating func returnSteersToFront()                                       // .steering → .queued, moved to front, steer order
    public mutating func markTaken(_ id: String, by: SessionHolder, label: String) -> QueuedMessage?  // from .queued or .steering
    public mutating func confirmTaken(_ id: String, by: SessionHolder) -> QueuedMessage?             // removes; only the taker
    public mutating func releaseTaken(by: SessionHolder)                             // back to .queued, same place
    public mutating func nextBatch(maxImages: Int, fits: ([ImageAttachment]) -> Bool) -> [QueuedMessage]
    public mutating func restoreToFront(_ batch: [QueuedMessage])
    public static func join(_ messages: [QueuedMessage]) -> (text: String, images: [ImageAttachment])
}
```
`nextBatch` removes from the front, skipping `.taken` items (they stay in place), and always returns the first sendable
message when there is one; it adds the next only while the joined image count stays ≤ `maxImages` and `fits` accepts the
joined images. `join` joins non-empty texts with `"\n\n"` and concatenates images in order.

- [ ] **Step 1: Write failing tests.**
  ChatLog: `appendUserSteeredRecordsID`, `finishReplyCancelledWithNilTextAddsNoNotice` (blocks end with the assistant
  text, no `.notice`), `finishReplyCancelledDefaultStillSaysStopped`, `truncateDropsSteeredIDsPastTheCut`.
  MessageQueue: `addAssignsIncreasingIDs` (`"q1"`, `"q2"`), `joinUsesBlankLine` (`join([a "one", b "two"]).text == "one\n\ntwo"`),
  `nextBatchSplitsAtEightImages` (5 + 4 images → first batch is only the first message), `nextBatchSkipsTakenItems`,
  `nextBatchAlwaysReturnsFirstEvenIfItDoesNotFit`, `takeSteersInSteerOrder` (steer q2 then q1 → [q2, q1]),
  `returnSteersToFrontKeepsSteerOrder`, `markSteeringOnTakenIsRefused`, `removeTakenIsRefused`,
  `confirmByOtherHolderIsRefused`, `releaseTakenRestoresPlace`,
  **Review Focus 1:** `secondActionOnSameItemIsNoOp` (remove q1, then `markSteering("q1") == false`, `markTaken` → nil;
  steer q1 then remove q1 → removed once, `takeSteers()` empty).
- [ ] **Step 2: Run** `--filter "ChatLogSteeredTests|MessageQueueTests"` — expect failures.
- [ ] **Step 3: Implement** as specified.
- [ ] **Step 4: Run** those filters plus `NoContentSteeringTests` — PASS.
- [ ] **Step 5: Commit** `Queue: MessageQueue value and steered user marks`.

### Task 3: The session's queue (submit, drain at run end, take/delete, lifetime)

**Files:**
- Modify: `Sources/BismuthKit/App/ChatSession.swift`, `Sources/BismuthKit/App/AppModel.swift` (record ↔ `steeredUserIDs`,
  session lifetime, chat delete), `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatHost` members)
- Test: `Tests/BismuthKitTests/ChatQueueTests.swift`

**Interfaces — Consumes:** Task 2. **Produces:**
```swift
public enum SubmitOutcome: Equatable, Sendable { case sent, queued(String), refused(String) }
public enum SteerOutcome: Equatable, Sendable { case steering, sentQueue, gone, refused(String) }
// ChatSession (and ChatHost requirements, holder defaulting to .window on the host)
public private(set) var queue: MessageQueue          // observed
public func submit(_ text: String, images: [ImageAttachment], by holder: SessionHolder) -> SubmitOutcome
public func sendQueue(by holder: SessionHolder) -> String?           // refusal line, nil when sent or nothing to send
public func steerQueued(_ id: String, by holder: SessionHolder) -> SteerOutcome   // Task 3: idle → sendQueue; Task 4 fills in steering
public func deleteQueued(_ id: String)                                // discards its image files; no-op when missing/taken
public func takeQueued(_ id: String, by holder: SessionHolder, label: String) -> QueuedMessage?
    // .window: removed now (images move to the caller, not discarded); a connection: marked taken (hand-off)
public func confirmTaken(_ id: String, by holder: SessionHolder)     // removes; discards the Mac copies of its images
public func releaseTaken(by holder: SessionHolder)
```
Behaviour:
- `submit` trims; empty text and no images with an empty queue → `.refused("Nothing to send.")`. While `isGenerating` →
  `queue.add`, `.queued(id)`. Idle with a non-empty queue → the queue's next batch plus this message joined last, sent
  as one message (the new message is not queued separately). Idle and empty queue → today's `send(_:images:by:)` path;
  its refusal becomes `.refused`.
- Run end: wrap the body in `startRun` so that after `body` returns (after `finishReply`), the session calls
  `queue.returnSteersToFront()` then drains: `nextBatch(maxImages: ComposerModel.imagesPerMessage, fits:)` (fits = the
  existing `ImagePolicy.fits` check `send` uses), `join`, and starts the next reply with `startedBy` = the first
  message's holder. A refused send puts the batch back with `restoreToFront`.
- `finishReply` no longer pushes the outcome when the drain starts a reply; it pushes only when no queued reply started
  (spec: no "reply finished" push for the first when the queue starts the next).
- Window take moves images to the caller; delete/confirm/chat delete discard image files with `ComposerModel.discard`.
- AppModel keeps a session live while `!queue.isEmpty` (wherever it drops idle, unheld sessions), and deleting a chat
  drops its queue and image files first. Record save/load carries `log.steeredUserIDs` ↔ `ChatRecord.steeredUserIDs`
  (nil when empty).

- [ ] **Step 1: Write failing tests** (fake engine; scripted replies that can be held open):
  `submitWhileRunningQueues` (`.queued("q1")`, the log gets no new user block), `queueSendsAsOneMessageWhenReplyEnds`
  (two queued → after the reply, one new `.user` block with text `"a\n\nb"`, queue empty),
  `queueSendsAfterStop`, `leftoversGoFirstThenNewMessage` (refused drain leaves q1; `submit("c")` idle → user text
  `"q1text\n\nc"`), `takenItemIsNotSent` (taken by `.connection(7)` → stays after drain), `releaseTakenPutsItBack`,
  `windowTakeRemovesAtOnce`, `deleteDiscardsImageFiles` (file gone from the attachment store),
  `noFinishedPushWhenQueueStartsNextReply` (push recorder gets one push, for the second reply),
  `steerWhileIdleSendsQueue` (`steerQueued` → `.sentQueue`), `steeredIDsSurviveSaveAndLoad`,
  **Review Focus 1:** `deleteThenSteerFromAnotherHolderIsGone` (`deleteQueued("q1")` then `steerQueued("q1", by: .connection(3)) == .gone`),
  **Review Focus 4:** `releasedChatWithQueueStaysLiveAndDrains` (holder releases the chat mid-reply; after the reply the
  queued message was sent and the record holds it),
  **Review Focus 5:** `deletingChatDropsQueueAndImages` (queued item with an image; delete chat; image file gone; no new
  reply started).
- [ ] **Step 2: Run** `--filter ChatQueueTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ChatQueueTests|ChatSessionTests|ToolTurnTests|LiveSessionsTests"` — PASS.
- [ ] **Step 5: Commit** `Queue: session queue, submit, send at reply end`.

### Task 4: Steering inside the reply loop

**Files:**
- Modify: `Sources/BismuthKit/App/ChatSession.swift` (`runStep`, `steerQueued`, `toolCallsThisRun`),
  `Sources/BismuthKit/Tools/ToolTurn.swift` (`runToolCalls`, `processCall`), `Sources/BismuthKit/Tools/ChatTools.swift`
  (`seedGoalFromRequest`), the `ToolApproval` enum (add `.steered`)
- Test: `Tests/BismuthKitTests/SteerTests.swift`

**Interfaces — Consumes:** Tasks 2–3. **Produces:** `steerQueued` returns `.steering` while a reply runs.

Behaviour (the spec's table, made exact):
- `steerQueued` while generating: `queue.markSteering(id)` (false → `.gone`). Then: approvals waiting → resume each
  with `.steered`; else a generate streaming → set `steerCutRequested` and `engine.cancel(requestID:)`; else nothing
  (a tool running, loading, compacting, waiting for the engine — it goes in at the next boundary).
- In the stream loop: on any event while `queue.hasSteering && !steerCutRequested`, request the cut (covers a steer
  that arrived after the step began but before the stream did).
- After the stream, when `steerCutRequested`: `log.finishReply(result, stoppedText: nil)`, settle every call from
  `takeToolCalls()` as `.notRun`, drop malformed reasons, clear the flag, and return `!stopRequested` (whatever the stop
  reason, unless the engine threw).
- `.steered` approval: the call finishes `.denied` with `ToolTurn.denied` (as Deny).
- `runToolCalls`: after each `processCall`, when `queue.hasSteering`, settle the remaining calls `.notRun` and go to the
  step boundary (persist, step-limit check, retake the engine); never cut a running tool.
- A final answer (no calls) with `queue.hasSteering` → return true (R5).
- Top of `runStep`, after the `stopRequested` check and before building params: `queue.takeSteers()` → `join` →
  `log.appendUser(text, images:, steered: true)`, persist. Images that fail `ImagePolicy.fits` → R4 (back to `.queued`).
- Steering items left when the run ends are handled by Task 3's `returnSteersToFront`.
- `toolCallsThisRun` and `seedGoalFromRequest` skip steered user blocks (a steer is the same run). `rerunLast` is unchanged
  (re-runs from the newest user block, the steer).

- [ ] **Step 1: Write failing tests:** `steerDuringStreamingCutsWithoutStoppedNotice` (partial assistant text kept, no
  "Stopped." notice, next block is the steered `.user` with `steeredUserIDs` containing it, reply continues and ends
  normally), `steerDuringToolLetsItFinishAndSkipsLaterCalls` (two calls; steer while call 1 runs → call 1 `.done`,
  call 2 "Not run.", then the steered message), `steerDuringApprovalDeclinesAndSkipsLater` (call 1 `.denied` with
  `ToolTurn.denied`, call 2 not run, no second approval asked), `twoSteersJoinInSteerOrder`,
  `steerAfterFinalAnswerContinues` (R5), `steerUsesAStepAgainstTheLimit`, `toolCountThisRunIgnoresSteer`,
  `goalSeedIgnoresSteer`, `rerunAfterSteerRerunsFromSteer`, `steerOfMissingItemIsGone`,
  **Review Focus 2:** `stopRightAfterSteerReturnsItAndSendsAfter` (steer then stop before the boundary → the reply ends
  "Stopped."; the message is sent as the next reply, first in its batch) and `stepLimitWithPendingSteerSendsAfter`,
  **Review Focus 3:** `steerAsGenerateEndsWithCallsRunsNone` (the scripted generate finishes `.endOfText` with a tool
  call just as the cut is requested → the call is "Not run.", the steered message goes in).
- [ ] **Step 2: Run** `--filter SteerTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "SteerTests|ChatQueueTests|ToolTurnTests|ChatSessionTests|FindToolsTurnTests|MCPToolTurnTests|NoContentSteeringTests"` — PASS.
- [ ] **Step 5: Commit** `Queue: steer a running reply at its next step`.

### Task 5: The Mac window — queue above the box

**Files:**
- Modify: `Sources/BismuthKit/Chat/ComposerModel.swift`, `Sources/BismuthKit/Chat/ComposerView.swift`, the user-block
  row (`Sources/BismuthKit/Chat/ChatBlockViews.swift` or `TranscriptRows.swift`, wherever `.user` renders)
- Create: `Sources/BismuthKit/Chat/QueueList.swift`
- Test: `Tests/BismuthKitTests/ComposerQueueTests.swift`, extend `Tests/BismuthKitTests/ComposerKeystrokeCostTests.swift`

**Interfaces — Consumes:** `ChatHost.queue`, `submit`, `sendQueue`, `steerQueued`, `deleteQueued`, `takeQueued` (Task 3–4).

Behaviour:
- `ComposerModel.send()`: commands run as today; otherwise (generating or not) wait for intake as today, then
  `dispatch()` calls `host.submit(text, images:)`; `.refused(line)` → `showError`, draft kept; `.sent`/`.queued` → clear
  draft and chips (queued images now belong to the queue: not discarded).
- `QueueList` (an `Equatable` `Component` taking the queue items, `generating`, host, model, style): drawn only when the
  queue is not empty, above the image notice and chips. Per row: text (up to 2 lines, truncated), `🖼 N` when images,
  then — `.queued`: `Steer` while generating, `Send` when idle (calls `sendQueue`), and `×`; `.steering`: `Steering…`
  and `×`; `.taken`: `Editing on iPhone` / `Editing in Terminal` (the label), no buttons. Clicking the text of a
  `.queued`/`.steering` row: `takeQueued(id, by: .window, label: "")` → text into the box (after a newline when the box
  has text), images into the chips (capped at 8; over the cap → `showError` with the existing too-many line, item stays).
- `SendButton`: while generating and the box has text or chips → `Send` then `Stop`; it re-renders only when "box empty"
  flips (add that Bool to its `==`). Esc still stops.
- Steered user rows show a `Sent while working` caption under the message (display only).
- Accessibility ids: `queue`, `queue-row-<id>`, `queue-text-<id>`, `queue-steer-<id>`, `queue-send-<id>`,
  `queue-delete-<id>`, `queue-steering-<id>`, `queue-taken-<id>`, `steered-caption`; `send` and `stop` as today.

- [ ] **Step 1: Write failing tests:** `returnWhileGeneratingQueues` (row `queue-row-q1` appears, box empty),
  `sendButtonShownBesideStopWhileGeneratingWithText`, `steerButtonCallsSteer`, `deleteRemovesRow`,
  `clickTextPullsBackIntoBox` (box `"draft\nqueued text"`), `idleLeftoversShowSend`, `steeringRowShowsLabel`,
  `takenRowShowsEditingLabelAndNoButtons`, `slashCommandWhileGeneratingStillRuns`, `steeredMessageShowsCaption`;
  keystroke cost: `typingWithQueueStaysInBudget` (two queued items, same 47 budget as the existing tests).
- [ ] **Step 2: Run** `--filter "ComposerQueueTests|ComposerKeystrokeCostTests"` — fail.
- [ ] **Step 3: Implement.** Any MetalUI gap → report it (do not work around); stop and say so in the report.
- [ ] **Step 4: Run** `--filter "ComposerQueueTests|ComposerKeystrokeCostTests|ComposerImageTests|ChatViewTests"` — PASS.
- [ ] **Step 5: Commit** `Queue: window queue above the composer`.

### Task 6: Control server — queue for phones and the terminal

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift`, `Sources/BismuthKit/Remote/ChatFeed.swift`
- Test: `Tests/BismuthKitTests/ControlQueueTests.swift`

**Interfaces — Consumes:** Task 1 wire, Tasks 3–4 session API.

Behaviour:
- `send(_:imagePaths:uploads:from:)`: after the command parse and image intake, call `session.submit(…, by: client.holder)`.
  `.queued(id)` → `.queued(itemID: id)`; `.sent` → `.ok`; `.refused(l)` → `.refused(l)` (discard intaken images as
  today). A v2 phone: keep both `stillRunning` refusals exactly as today and never queue.
- `steerQueued` → `.steering`/`.gone` → `.ok`; `.sentQueue` → `.line("Nothing is running; sending the queue.")`;
  `.refused(l)` → `.refused(l)`. `deleteQueued` → `.ok`. `takeQueued` → `.takenMessage(itemID:text:imageCount:)`, or `.ok`
  when gone; label `iPhone` for phones, `Terminal` otherwise. `confirmTaken` → `.ok`. v2 phones sending these → `.refused("Not supported.")`.
- A client that goes away: `releaseTaken(by: client.holder)` on every live session.
- `RemoteSnapshot.queue` filled for v3 clients (nil for v2); a `queueChanged` event to v3 followers whenever the session's
  queue changes (window-following feeds and phone feeds, observed like the flags); `RemoteBlock.steered = true` for
  blocks in `log.steeredUserIDs` (nil otherwise).
- `RemoteQueueItem` from `QueuedMessage`: `.queued`→`queued`, `.steering`→`steering`, `.taken(_, label)`→`taken` + `takenBy: label`.

- [ ] **Step 1: Write failing tests:** `v3SendWhileRunningIsQueued`, `v2PhoneSendWhileRunningStillRefused`,
  `v2PhoneGetsNoQueueInSnapshotOrEvents`, `queueChangedReachesPhoneAndTerminal`, `steerRequestSteers`,
  `steerWhileIdleRepliesSendingTheQueue` (reply `.line("Nothing is running; sending the queue.")`),
  `takeThenConfirmRemoves`, `takenShowsEditingOnIPhone` (event item `state == .taken`, `takenBy == "iPhone"`),
  `disconnectBeforeConfirmPutsItBack`, `secondDeviceActionOnTakenIsNoOp`, `steeredBlockCarriesFlag`.
- [ ] **Step 2: Run** `--filter ControlQueueTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ControlQueueTests|ControlServerTests|PhoneControlTests|ControlActionTests"` — PASS.
- [ ] **Step 5: Commit** `Queue: control server requests, snapshot and events`.

### Task 7: Terminal attach

**Files:**
- Modify: `Sources/BismuthTerminal/LocalCommands.swift`, `TerminalSession+Input.swift`, `TerminalSession+Output.swift`,
  `TerminalSession.swift` (state)
- Test: `Tests/BismuthTerminalTests/QueueCommandTests.swift`; one end-to-end case in `Tests/BismuthKitTests/TerminalEndToEndTests.swift`

**Interfaces — Consumes:** Task 1 wire; Task 6 server replies.

Behaviour:
- `send`: on `.queued(itemID:)` print dim `Queued.`, drop the echo entry, remember the pending image paths under the item
  id (`ownImages[id]`), clear pending images; keep `holdPrompt` as for a running reply.
- State `queue: [RemoteQueueItem]` from the snapshot and `queueChanged`; on each change to a non-empty queue print one
  dim line between output lines:
  `Queued: 1 use the staging DB, not prod · 2 then write a short summary (2 images) · steering…` — items numbered from
  1, `(N images)` when > 0, `steering…` after a steering item's text, `editing in Terminal`/`editing on iPhone` after a
  taken one. Prune `ownImages` for ids no longer present.
- Commands (and `/help` catalog entries): `/queue` (print the line, or `Nothing is queued.`), `/steer [n]` (default the
  oldest), `/drop [n]` (default the newest), `/pull [n]` (default the newest). Bad n → `There is no queued message <n>.`
- `/pull`: an item with images and no `ownImages` entry → print `Has pictures — edit it on the Mac` (no request).
  Otherwise `takeQueued`; on `.takenMessage` print `Pulled back. Your message was:` plus the wrapped text (R1), put
  `ownImages[id]` back into pending images (with `Its images will attach to your next message.`), then `confirmTaken`.
- `/steer` replies print via `showReplyContent` (the idle line comes from the server).

- [ ] **Step 1: Write failing tests:** `parseQueueCommands` (`/steer` → `.steer(nil)`, `/steer 2` → `.steer(2)`, `/drop`,
  `/pull 1`, `/queue`), `queuedReplyPrintsQueued`, `queueLineFormat` (exact string above for two items, one steering),
  `pullOwnImagesRestoresPending`, `pullForeignImagesRefusesLocally`, `steerDefaultsToOldest`, `dropDefaultsToNewest`,
  end-to-end `terminalQueuesDuringReplyAndSteers`.
- [ ] **Step 2: Run** `--filter "QueueCommandTests|TerminalEndToEndTests"` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "QueueCommandTests|CommandTests|SessionTests|RenderTests|TerminalEndToEndTests"` — PASS.
- [ ] **Step 5: Commit** `Queue: terminal attach queue and commands`.

### Task 8: iPhone app (repo `~/Developer/BismuthMobile`)

**Files:**
- Modify: `BismuthMobileKit/Sources/BismuthMobileKit/Model/ChatModel.swift`,
  `BismuthMobileKit/Sources/BismuthMobileKit/Connection/MacConnection.swift` (keep the negotiated version from
  `.helloPhone(version:…)` / pairing), `App/ComposerView.swift`, `App/MessageViews.swift`,
  `BismuthMobileKit/Tests/BismuthMobileKitTests/FakeMac.swift`
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/QueueModelTests.swift`

**Interfaces — Consumes:** Task 1 wire only.
```swift
// ChatModel
public private(set) var queue: [RemoteQueueItem]
public var supportsQueue: Bool                       // negotiated version >= 3
public func send(_ text: String, photos: [Data]) async -> String?   // while running and supportsQueue: queues
public func steer(_ itemID: String) async
public func deleteQueued(_ itemID: String) async
public func pullBack(_ itemID: String) async -> (text: String, photos: [Data])?
```
Behaviour: queue from snapshot and `queueChanged`; photos of messages this phone queued kept by item id until the id
leaves the queue; `pullBack` of an item with images and no kept photos → `lastError = "Has pictures — edit it on the Mac"`,
no request; otherwise `takeQueued` → `.takenMessage` → `confirmTaken` → return text and kept photos. Views: queue rows
above the composer with the same states and copy as the Mac (Steer/Send, ×, `Steering…`, `Editing in Terminal`), tap
text to pull back into the text field and photos; Send stays enabled while a reply runs when `supportsQueue`; steered
user messages show `Sent while working`. On a v2 Mac nothing changes.

- [ ] **Step 1: Write failing tests:** `sendWhileRunningQueuesOnV3`, `sendWhileRunningRefusedOnV2` (unchanged behaviour),
  `queueChangedUpdatesQueue`, `snapshotQueueApplied`, `pullBackOwnPhotosConfirms` (FakeMac sees `takeQueued` then
  `confirmTaken`; photos returned), `pullBackForeignImagesRefusesLocally` (no request sent), `steerSendsRequest`,
  `deleteSendsRequest`, `keptPhotosDroppedWhenItemLeaves`.
- [ ] **Step 2: Run** `swift test --package-path BismuthMobileKit` with `BISMUTH_WIRE_PATH` set — fail.
- [ ] **Step 3: Implement** kit, then views; build the app the way the repo's README says (simulator build).
- [ ] **Step 4: Run** the kit tests and the app build — PASS.
- [ ] **Step 5: Commit** (BismuthMobile repo) `Queue: show and use the Mac's queue`.

### Task 9: Compacting progress bar

**Files:**
- Modify: `Sources/BismuthKit/App/ChatSession+Compaction.swift`, `Sources/BismuthKit/App/ChatSession.swift`,
  `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatHost.compactionProgress`), `Sources/BismuthKit/Chat/ComposerView.swift`,
  `Sources/BismuthKit/Remote/ControlServer.swift` (`flags(of:)`); phone: `App/ComposerView.swift`
- Create: `Sources/BismuthKit/Chat/CompactingBar.swift`
- Test: `Tests/BismuthKitTests/CompactionProgressTests.swift`; phone `QueueModelTests.swift` gains one case

**Interfaces — Consumes:** Task 1 (`RemoteFlags.compactionProgress`). **Produces:**
`public private(set) var compactionProgress: Double?` on `ChatSession` and `ChatHost` — nil when not compacting.

Behaviour:
- In the compaction loop: progress = (chunks done + min(1, summary tokens written so far ÷ `cap`)) ÷ `input.chunks.count`,
  using the token estimate the summary cap already uses. Set 0 when the compaction starts, nil when it ends (any way).
  Never decreases. The observed value only changes when it moves by ≥ 0.01 (no per-token re-render).
- `CompactingBar` (an `Equatable` `Component`): `Text("Compacting")` then a determinate `ProgressView(value:)`, one row
  directly above the prompt box (below the queue list). It replaces the `Compacting…` label in the button row.
  Accessibility ids: `compacting` (the row), `compacting-bar`. Drawn only while compacting.
- Server: `flags(of:)` sets `compactionProgress` rounded down to a multiple of 0.05 (so events go out in 5% steps), nil
  when not compacting.
- Phone: the same row above its composer while `flags.compacting`, using `flags.compactionProgress` (indeterminate when
  nil, e.g. on a v2 Mac).
- Terminal unchanged.

- [ ] **Step 1: Write failing tests:** `progressRisesAcrossChunks` (scripted 2-chunk compaction: values seen are
  non-decreasing, reach ≥ 0.5 after chunk 1, nil after), `progressNilAfterStoppedCompaction`,
  `progressChangesAreCoarse` (≤ 101 distinct observed values for a long stream), `barShownWhileCompacting`
  (`compacting-bar` present, old in-row label gone), `flagsQuantizeToFivePercent` (0.37 → 0.35),
  phone `compactingRowUsesProgress`.
- [ ] **Step 2: Run** `--filter CompactionProgressTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "CompactionProgressTests|CompactionTests|ComposerKeystrokeCostTests|ControlServerTests"` and the phone kit tests — PASS.
- [ ] **Step 5: Commit** (both repos) `Compacting: progress bar above the prompt`.

---

## Order

Task 1 and Task 2 in parallel → Task 3 → Tasks 4, 5, 6, 8 in parallel (5 and 6 code against the `steerQueued` signature
from Task 3; Task 8 needs only Task 1) → Tasks 7 and 9 in parallel (7 needs 6 for its end-to-end case; 9 touches the composer, server and phone files of 5, 6 and 8, so it waits for them). Then the whole-branch review, the full
suite, a hands-on pass on the Mac (temp data dir) plus the phone, merge, publish on the user's yes.
