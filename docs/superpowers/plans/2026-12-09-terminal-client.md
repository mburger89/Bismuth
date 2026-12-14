# Terminal Client Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A `bismuth` terminal command that attaches to the running Bismuth app over a private Unix socket and carries
on the same chat (stream, send, approve, slash commands, task card) from any terminal, including Moshi on the phone.

**Architecture:**
- `BismuthCore` gains three things:
  - the wire protocol;
  - a socket server and client with no UI dependency;
  - a change journal on `ChatLog`, so the server streams changes instead of diffing.
- `BismuthKit` gains a `ControlServer`, owned by `AppModel`, that maps requests onto the existing `ChatHost`,
  `SlashCommandRegistry` and `AppModel` actions.
- A new `BismuthTerminal` library holds the testable terminal side. A thin `bismuth-cli` executable runs it.
- Headless launch comes last and depends on two MetalUI additions.

**Tech Stack:**
- Swift 6 and SwiftPM.
- POSIX `AF_UNIX` sockets with Dispatch for I/O.
- `Codable` JSON lines.
- Swift Testing.
- IOKit power assertions.
- No third-party dependencies.

**Spec:** `docs/superpowers/specs/2026-12-09-terminal-client-design.md` (approved 2026-12-09)

**Base:**
- Build on the compaction stage (`cmp/main`, merged to master first). The task card, slash commands and
  `maxToolSteps` already exist there.
- Branch: `term/main` in `Developer/worktrees/bismuth/term-main`.

## Global Constraints

**Security and integrity**
- No network listener of any kind (no TCP, HTTP or Bonjour). The only way in is the Unix socket.
- Socket path:
  - `<data directory>/control.sock`. The data directory is 0700 and the socket is 0600.
  - If that path is over 103 bytes, use `$TMPDIR/bismuth-<first 12 hex of SHA-256 of the data directory path>.sock`.
- On accept, `getpeereid` uid must equal `getuid()`, or the connection is closed.
- One open chat, shared. The terminal works on `AppModel.current`. `open`, `new` and `/new` make a chat current, and
  the window follows.
- No background sessions. Switching away from a generating chat stops it (`retire`), as the sidebar does.
- Approvals from the terminal go through `ChatHost.approve/deny`. Nothing loosens Ask first, taint or the step limit.

**Protocol**
- Newline-delimited JSON. The first client message is `hello` with protocol version `1`.
- On a major mismatch, the CLI prints exactly:
  `This bismuth command is from a different Bismuth version; reinstall it from Settings.`

**Fixed copy and values**
- The attach snapshot defaults to the last 20 blocks.
- Tool results in events and snapshots are clipped to the first 20 lines; `/show N` fetches the full block.
- Startup wait is 15 s, printing `Starting Bismuth…`.
- Chat switch prompt: `Chat <n> is still running; switching stops it. Switch? [y/N]`
- Late approval reply: `Already answered.`
- Approval line: `▸ <tool>  <one-line arguments>   needs approval  [a]pprove once  [A]lways  [d]eny`
- Compaction line: `── Compacted N steps ──`
- Thinking line (dim): `Thinking… <N> words`
- Slow client: the server sends `fell behind, reattaching`, then a fresh snapshot.
- Power assertion: prevent idle system sleep, reason `Bismuth is running a model`. It is held during a run and
  during approval waits, and an approval wait stops holding it after 2 hours.

**Install and naming**
- Install: symlink `~/.local/bin/bismuth` to the CLI in the bundle. No admin prompt and nothing outside `~`.
- **Ruling T1 (naming).** The executable product is `bismuth-cli` and lives at `Contents/Helpers/bismuth-cli`.
  - Reason: a product named `bismuth` collides with `Bismuth` in the case-insensitive build folder.
  - The symlink the user runs is still named `bismuth`. The spec's `Contents/Helpers/bismuth` becomes
    `Contents/Helpers/bismuth-cli`.
- `BISMUTH_APP` overrides where the CLI finds the app executable. The app is spawned directly (never `open -a`, which
  drops `BISMUTH_DATA_DIR`).

**Terminal output**
- No colour when `NO_COLOR` is set or stdout isn't a TTY.

**Performance gates**
- No client connected: per-token main-actor cost unchanged vs base, because journaling is off.
- One client attached: per-token main-actor cost under 0.05 ms.
- Attach snapshot of 20 blocks from a 1,000-block chat: under 20 ms of main-actor time.
- CLI start to first output with the app running: under 150 ms.
- Window frames stay within budget while streaming with a client attached.

**Standing project rules**
- Gate perf tests on `BISMUTH_PERF=1`.
- Delete scratch, test and trace artifacts.
- Kill only PIDs you started.
- Forward MetalUI gaps to the MetalUI session; never work around them.
- Never use `xctrace --launch`.
- swiftlint count must not rise (baseline 15).

## Review Focus

1. **A stalled or vanished client** (phone loses signal mid-stream): the app must never block or grow memory without
   bound. Pinned in Task 3 (`stalledClientIsDroppedNotBlocking`) and Task 5 (`fellBehindResnapshots`).
2. **Window and terminal answering the same approval**: first wins, and the other gets `Already answered.`; never a
   double resume. Pinned in Task 6 (`approvalIsFirstWins`).
3. **A long streamed reply**: per-token cost must not grow with reply length (text deltas, not whole blocks). Pinned
   in Task 2 (`textChangesAreDeltas`) and Task 11.
4. **Edit, rerun, discard or compaction cutting the log while a client mirrors it**: the mirror must equal the log
   afterwards. Pinned in Task 2 (`mirrorMatchesAfterEveryMutation`).
5. **A second app instance, or a stale socket after a crash**: the stale socket is removed and a live one is never
   stolen. Pinned in Task 3 (`staleSocketIsReplaced`, `liveSocketIsNotStolen`).

---

### Task 1: Wire protocol and socket path

**Files:**
- Create: `Sources/BismuthCore/Remote/RemoteProtocol.swift` (messages)
- Create: `Sources/BismuthCore/Remote/RemoteSocketPath.swift`
- Create: `Sources/BismuthCore/Remote/LineFramer.swift`
- Test: `Tests/BismuthCoreTests/RemoteProtocolTests.swift`

**Interfaces:**
- Produces:
  - `RemoteProtocol.version = 1`
  - `struct ClientMessage: Codable, Sendable, Equatable { var id: Int; var request: RemoteRequest }`
  - `enum RemoteRequest: Codable, Sendable, Equatable`, with these cases:
    - `hello(version: Int)`
    - `chats`, `models`
    - `open(chatID: UUID)`, `newChat`, `delete(chatID: UUID)`
    - `attach(lastBlocks: Int)`, `detach`
    - `send(text: String, imagePaths: [String])`
    - `stop`, `rerun`, `edit(blockID: String, text: String)`
    - `approve(blockID: String, always: Bool)`, `deny(blockID: String)`
    - `editCard(CardEdit)`, `clearTask`, `undoClearTask`
    - `thinking(Bool)`, `model(String)`
    - `olderBlocks(before: String, count: Int)`, `fullBlock(blockID: String)`
    - `quit`
  - `enum CardEdit: Codable, Sendable, Equatable { case goal(String), plan([String]), now(String), next(String) }`
  - `enum ServerMessage: Codable, Sendable, Equatable { case reply(id: Int, RemoteReply), event(RemoteEvent) }`
  - `enum RemoteReply`, with these cases:
    - `ok`
    - `refused(String)`
    - `line(String)`: a command's line to print
    - `hello(version: Int, appVersion: String)`
    - `chats([RemoteChat])`
    - `models(RemoteModels)`
    - `snapshot(RemoteSnapshot)`
    - `blocks([RemoteBlock], hasMoreBefore: Bool)`
    - `card(TaskCard)`: `/task`
  - `struct RemoteBlock { var block: StoredBlock; var resultClipped: Bool }`
  - `struct RemoteChat { var id: UUID; var title: String; var updatedAt: Date; var state: RemoteChatState; var isCurrent: Bool }`
  - `enum RemoteChatState { case idle, generating, runningStep(Int), awaitingApproval, compacting, saveFailed }`
  - `struct RemoteModels { var rows: [RemoteModelRow]; var loadLine: String? }`
  - `struct RemoteModelRow { var id, name: String; var badge: String?; var disabledReason: String?; var isLoaded: Bool }`
  - `struct RemoteFlags { var generating, stopping, compacting, thinking: Bool }`
  - `struct RemoteSnapshot { var chatID: UUID; var title: String; var modelName: String?; var card: TaskCard; var blocks: [RemoteBlock]; var hasMoreBefore: Bool; var flags: RemoteFlags; var permissionLevel: PermissionLevel?; var loadLine: String? }`
  - `enum RemoteEvent`, with these cases:
    - `blockAppended(RemoteBlock)`, `textAppended(blockID: String, text: String)`, `blockChanged(RemoteBlock)`
    - `blocksTruncated(after: String?)`, `blockRemoved(String)`
    - `cardChanged(TaskCard)`, `flagsChanged(RemoteFlags)`, `loadChanged(String?)`
    - `approvalNeeded(blockID: String, tool: String, arguments: String)`
    - `chatSwitched(chatID: UUID, title: String)`, `chatListChanged`
    - `fellBehind`
  - `RemoteBlock.clipped(_ block: StoredBlock, lines: Int = 20) -> RemoteBlock`. Only a tool block's `result` is cut
    to its first `lines` lines; `resultClipped` is true when it was cut.
  - `RemoteSocketPath.url(dataDirectory: URL, temporaryDirectory: URL) -> URL`
  - `struct LineFramer { mutating func append(_ data: Data) -> [Data]; let maxLine: Int }`
    - Default `maxLine` is 32 MiB.
    - A line over the limit throws `LineFramer.Overflow`.
  - `ServerMessage.encodedLine() throws -> Data` and `ClientMessage.encodedLine() throws -> Data`: JSON plus `\n`.
    The encoder uses `.withoutEscapingSlashes` and ISO-8601 dates.

- [ ] **Step 1: Write the failing tests.**
  - `everyRequestRoundTrips`, `everyEventRoundTrips`: each case encodes and decodes to an equal value.
  - `clippedToolResultKeepsTwentyLines`: a 50-line result gives 20 lines and `resultClipped == true`. A 3-line result
    is unchanged and `false`. Non-tool blocks are never clipped.
  - `socketPathUsesDataDirectory`: `/Users/x/Library/Application Support/Bismuth` gives `<that>/control.sock`.
  - `longSocketPathFallsBackToTmp`: a data directory of 120 characters gives `<tmp>/bismuth-<12 hex>.sock`. The same
    input gives the same output, and the hex is the SHA-256 prefix of the data directory's path string.
  - `framerSplitsPartialLines`:
    - `append("{\"a\"")` returns `[]`.
    - `append(":1}\n{\"b\":2}\n")` returns two lines.
    - A line over `maxLine` throws.
- [ ] **Step 2:** Run `swift test --filter RemoteProtocolTests`. FAIL (types missing).
- [ ] **Step 3:** Implement. `CryptoKit` is available for SHA-256.
- [ ] **Step 4:** Run `swift test --filter RemoteProtocolTests`. PASS.
- [ ] **Step 5:** Commit: `feat: terminal wire protocol and socket path`.

### Task 2: Change journal on ChatLog, and a mirror

**Files:**
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift`. Every mutating entry point records its change.
- Create: `Sources/BismuthCore/Chat/LogChange.swift` (`LogChange`, `LogMirror`)
- Test: `Tests/BismuthCoreTests/LogJournalTests.swift`

**Interfaces:**
- Produces:
  - `enum LogChange: Sendable, Equatable`, with these cases:
    - `appended(id: String)`
    - `text(id: String, appended: String)`
    - `updated(id: String)`
    - `truncated(after: String?)`
    - `removed(id: String)`
  - `ChatLog.journaling: Bool`. Off by default. Turning it off clears the journal. It is excluded from `==`.
  - `mutating func ChatLog.drainChanges() -> [LogChange]`. It returns the recorded changes in order and empties the
    journal.
  - `struct LogMirror { var blocks: [ChatBlock]; mutating func apply(_ change: LogChange, from log: ChatLog) }`. This
    is used by the server tests only. The CLI mirrors through `RemoteEvent`s.
  - `struct RemoteMirror { var blocks: [RemoteBlock]; mutating func apply(_ event: RemoteEvent) }`, also in Core. The
    CLI and Task 5 tests use it. `textAppended` appends to the block's text, and `blocksTruncated(after: nil)` empties
    it.
- Rules:
  - With `journaling == false`, no mutating method touches the journal. That is the zero-cost path.
  - A streamed piece records `.text` with exactly the characters added to an existing block, or `.appended` when it
    opened a new block.
  - In-place changes record `.updated`: tool updates, user text replaced, settle-interrupted and image delivery.
  - `truncate(after:)` records `.truncated(after:)`. `discardReply` records `.removed` for each block it removes.

- [ ] **Step 1: Write the failing tests.**
  - `journalOffRecordsNothing`: a full scripted reply with journaling off, then switched on, drains `[]`.
  - `textChangesAreDeltas`:
    - Stream `"Hel"` then `"lo"` into a reply.
    - The drained changes are `[.appended(id), .text(id, "lo")]`, or `[.appended, .text("Hel"), .text("lo")]` when
      the block was opened empty. The test asserts that the concatenated `.text` deltas plus the appended block's
      initial text equal `"Hello"`.
    - No `.updated` is recorded for a text block.
  - `mirrorMatchesAfterEveryMutation`:
    - Use a property-style script on one log, with journaling on from the start, running each step in turn:
      1. user message;
      2. thinking + text reply;
      3. a tool call: awaiting approval, then running, then done with a result;
      4. a notice;
      5. a compaction block;
      6. `replaceUserText` + `truncate`;
      7. `beginReply` + pieces + `discardReply`;
      8. `failReply`;
      9. `settleInterruptedTools`.
    - After each step, `LogMirror.apply` of the drained changes makes `mirror.blocks == log.blocks`.
  - `remoteMirrorFollowsEvents`: map the same script to `RemoteEvent`s (by hand in the test). `RemoteMirror` ends
    with blocks equal to `log.blocks` (clipped form).
- [ ] **Step 2:** Run `swift test --filter LogJournalTests`. FAIL.
- [ ] **Step 3:** Implement. The journal is a plain array on the struct. No allocation happens while off.
- [ ] **Step 4:** Run `swift test --filter BismuthCoreTests`. All PASS (existing ChatLog tests unchanged).
- [ ] **Step 5:** Commit: `feat: ChatLog change journal for the terminal`.

### Task 3: Socket server and client (Core, no UI)

**Files:**
- Create: `Sources/BismuthCore/Remote/SocketServer.swift`
- Create: `Sources/BismuthCore/Remote/SocketClient.swift`
- Test: `Tests/BismuthCoreTests/SocketTests.swift`

**Interfaces:**
- Consumes: `LineFramer`, `RemoteSocketPath`.
- Produces:
  - `final class SocketServer: @unchecked Sendable`, with these members:
    - `init(path: URL, peerCheck: @escaping @Sendable (Int32) -> Bool = SocketServer.sameUser, maxBuffered: Int = 8 << 20)`
    - `func start(onConnect: @escaping @Sendable (Connection) -> Void) throws`
    - `func stop()`
  - `enum SocketServer.StartError: Error { case alreadyServed }`. Another process answers on the path.
  - `final class Connection: @unchecked Sendable`, with these members:
    - `let id: Int`
    - `var onLine: (@Sendable (Data) -> Void)?`
    - `var onClose: (@Sendable () -> Void)?`
    - `func send(_ line: Data) -> Bool`: false and the connection is closed when the bound would be exceeded
    - `func close()`
  - `static func SocketServer.sameUser(_ fd: Int32) -> Bool`: `getpeereid` uid == `getuid()`.
  - `final class SocketClient`, with these members:
    - `static func connect(path: URL, timeout: Duration) throws -> SocketClient`
    - `func send(_ line: Data) throws`
    - `var lines: AsyncThrowingStream<Data, Error>`
    - `func close()`
- Rules:
  - All socket I/O is on a private serial queue. `send` never blocks the caller; it queues and returns.
  - The socket file is created with umask 0177, giving 0600.
  - At start, the server checks for a stale socket by trying to connect to an existing file. On a refusal it removes
    the file. When the connect succeeds it throws `.alreadyServed` and leaves the file.

- [ ] **Step 1: Write the failing tests.** Each test uses a temp dir and cleans it up.
  - `serverEchoesLines`: a client sends 3 lines, and the server's `onLine` receives them in order.
  - `twoClientsAreIndependent`.
  - `socketIsOwnerOnly`: the file mode is 0600.
  - `peerCheckRejects`: with `peerCheck: { _ in false }`, the client's stream ends right away and `onConnect` is never
    called.
  - `staleSocketIsReplaced`: leave a socket file with no listener, and `start` succeeds.
  - `liveSocketIsNotStolen`: start a second server on the same path. It throws `.alreadyServed`, and the first still
    serves.
  - `stalledClientIsDroppedNotBlocking`:
    - A client that never reads, `maxBuffered = 64 KiB`.
    - The server sends 1 MiB in 1 KiB lines from the test's thread.
    - Every `send` returns within 5 ms, a later `send` returns false, and `onClose` fires.
- [ ] **Step 2:** Run `swift test --filter SocketTests`. FAIL.
- [ ] **Step 3:** Implement with POSIX `socket(AF_UNIX, SOCK_STREAM)`, non-blocking fds, and `DispatchSource` read and
  write sources.
- [ ] **Step 4:** Run `swift test --filter SocketTests`. PASS. Run it 5× in a loop to check for flakes.
- [ ] **Step 5:** Commit: `feat: owner-only Unix socket server and client`.

### Task 4: ControlServer: hello, chats, models, attach and the event stream

**Files:**
- Create: `Sources/BismuthKit/Remote/ControlServer.swift`
- Create: `Sources/BismuthKit/Remote/ChatFeed.swift`. One attached session's journal → events.
- Modify: `Sources/BismuthKit/App/ChatSession.swift`
  - `log` `didSet` calls `onLogChange?()` when `log.journaling`.
  - Add `@ObservationIgnored var onLogChange: (() -> Void)?`.
- Modify: `Sources/BismuthKit/App/AppModel.swift`
  - Own `controlServer`.
  - Start it at the end of `start()` with `RemoteSocketPath.url(dataDirectory:temporaryDirectory:)`.
  - Stop it in `shutdown()`.
  - Expose `var currentChangedHandlers`, or observe `current` through `withObservationTracking`.
- Test: `Tests/BismuthKitTests/ControlServerTests.swift`

**Interfaces:**
- Consumes: Tasks 1–3, `AppModel.chatList/current/models/row(for:)/loadState`, `ChatSession` flags and `cardState`.
- Produces:
  - `@MainActor final class ControlServer`, with these members:
    - `init(app: AppModel, path: URL, maxBuffered: Int = 8 << 20)`
    - If `start()` throws `.alreadyServed` (another Bismuth on this data directory), `AppModel` logs it and runs
      without a server.
    - `func start() throws`
    - `func stop()`
    - `var attachedCount: Int`, for tests
  - Handled requests:
    - `hello`. Wrong version: reply `refused` with the exact mismatch line, then close.
    - `chats`, `models`, `open`, `newChat`, `delete`, `attach`, `detach`, `olderBlocks`, `fullBlock`, `quit`.
      - `quit` calls `app.shutdown()` then `exit(0)`, through an injectable `onQuit` closure.
  - `ChatFeed` (one per attached session, shared by every client attached to it):
    - Attaching sets `session.log.journaling = true` and hooks `onLogChange`. The last detach turns journaling off
      and removes the hook.
    - `onLogChange` schedules one drain per main-actor turn (a `Task { @MainActor }` guarded by a `drainScheduled`
      flag).
    - A drain coalesces consecutive `.text` changes for the same id, maps changes to `RemoteEvent`s, encodes them off
      the main actor and fans them out.
    - `blockAppended` and `blockChanged` carry `RemoteBlock.clipped`.
    - A tool block entering `.awaitingApproval` also emits `approvalNeeded`.
  - Flag, card, load, current-chat and chat-list changes: observed with `withObservationTracking` only while at least
    one client is connected, and re-armed after each fire. Each emits its event when the value changed.
  - `chatSwitched`: when `app.current` changes, every attached client gets `chatSwitched`. Its feed moves to the new
    current session. The CLI then sends `attach` again to get the new chat's snapshot.
  - Chat state in `chats`:
    - Only the current session (and any `departing`) can be non-idle.
    - `runningStep(n)` uses the session's step count for the run.
    - `awaitingApproval` applies when `session.approvals` is non-empty.
    - `saveFailed` comes from `app.saveFailedChatIDs`.
  - When `send` returns false for a client, the feed drops that client and the server writes a final `fellBehind`
    event attempt. The client re-attaches (Task 8).

- [ ] **Step 1: Write the failing tests.** These use `withFixture` and the fake engine, a temp `BISMUTH_DATA_DIR`, and
  a real `SocketClient`.
  - `helloVersionMismatchIsRefused`: `hello(version: 99)` gives `refused` with the exact line.
  - `chatsListsCurrentAndState`: two chats, with the current one generating (slow fake engine). Its state is
    `.generating` and `isCurrent == true`.
  - `attachSnapshotHasLastTwentyBlocks`: a chat with 30 blocks gives 20 blocks and `hasMoreBefore == true`.
    `olderBlocks(before: first, count: 20)` returns the other 10 and `false`.
  - `streamArrivesAsDeltas`:
    - Attach, then send from the window (`session.send`).
    - The client receives `blockAppended`(user), then `blockAppended`(reply) plus `textAppended` events.
    - `RemoteMirror` ends equal to the log in clipped form.
  - `noClientMeansNoJournal`: with no client attached, `session.log.journaling == false` during a whole reply.
  - `detachTurnsJournalOff`.
  - `windowSwitchSendsChatSwitched`: `app.open(other)` from the window gives the attached client `chatSwitched(other)`.
  - `approvalNeededIsPushed`: at Ask first, a `run_shell` call gives `approvalNeeded` with the tool name.
- [ ] **Step 2:** Run `swift test --filter ControlServerTests`. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. PASS. The known `rapidEditsCoalesceToTheLastValue`
  order dependency is pre-existing.
- [ ] **Step 5:** Commit: `feat: control server with chat feed`.

### Task 5: ControlServer actions: send, slash commands, approvals, card, model

**Files:**
- Create: `Sources/BismuthKit/Remote/RemoteCommandHost.swift`
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift`
- Modify: `Sources/BismuthKit/Chat/ComposerModel.swift`. Extract file-URL image intake into a shared function both
  call.
- Test: `Tests/BismuthKitTests/ControlActionTests.swift`

**Interfaces:**
- Consumes: `SlashParse.parse`, `SlashCommandRegistry.standard`, `ChatSession: SlashCommandHost`, `AppModel`.
- Produces:
  - `@MainActor final class RemoteCommandHost: SlashCommandHost`. It wraps the current session and forwards
    `compact`, `clearTask` and `newChat`. It differs from the window in these ways:
    - `openTask()` sets `pending = .card(session.cardState.current)`.
    - `switchModel(matching: nil)` sets `pending = .models` and opens no picker.
    - `switchModel(matching: name)` forwards to the session's own implementation.
  - `send(text:imagePaths:)` runs in this order:
    1. `SlashParse.parse(text, registry: .standard)`.
    2. A command runs through `RemoteCommandHost`. Its line returns `.line`, a pending card `.card`, and pending
       models `.models(...)`.
    3. Otherwise a generating session is refused with `A reply is still running — /stop first.`
    4. Otherwise images are taken in via the shared intake. A path that is not a readable image is refused with
       `Couldn't attach <path>: <reason>`.
    5. Then `session.send(text, images:)`. A refusal returns `.refused(line)`.
  - `approve` and `deny`: when `session.approvals[blockID] == nil`, reply `.line("Already answered.")` and do
    nothing. Otherwise forward.
  - `edit(blockID:text:)` → `session.edit`. `rerun` → `rerunLast`. `stop` → `stop`.
  - `editCard(edit)` → `session.updateCard`, which sets that field as the user. `clearTask` and `undoClearTask`
    forward. `undoClearTask` when it can't undo gives `.line("Nothing to undo.")`.
  - `thinking(on)` sets `session.thinking`. `model(name)` is the same as `/model name`.

- [ ] **Step 1: Write the failing tests.**
  - `sendStreamsAndWindowSeesIt`: `send("hi")` from the client gives a user block in `app.current.log`, and the reply
    streams to the client.
  - `slashCommandsMatchComposer`:
    - `/compact` on a chat with nothing to compact gives `.line("Nothing to compact yet.")`.
    - `/task` gives `.card`.
    - `/model` gives `.models`.
    - `/model nosuch` gives `.line("No model matches “nosuch”.")`.
    - `//hi` sends the message `/hi`.
    - `/nosuch` is sent as a message.
  - `sendWhileGeneratingIsRefused`, with the exact line.
  - `approvalIsFirstWins`: at Ask first, approve from the window, then from the client, which gets
    `Already answered.`. The tool ran once.
  - `terminalApprovalUnblocksWindowRun`: a run started by `session.send` waits for approval, and the client's
    `approve` completes it.
  - `fellBehindResnapshots`: a client with `maxBuffered` 4 KiB that pauses reading during a long reply gets dropped,
    and the server stays responsive. A new connection plus `attach` gets the full current state.
  - `attachImageByPath`: a PNG fixture path gives a user block with one image. A missing path is refused with the
    `Couldn't attach` line.
  - `editCardMarksUser`: after `editCard(.goal("X"))`, the card's goal is X and its author is `.user`.
- [ ] **Step 2:** Run `swift test --filter ControlActionTests`. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. PASS.
- [ ] **Step 5:** Commit: `feat: terminal actions through the chat host and slash registry`.

### Task 6: Keep the Mac awake for a run

**Files:**
- Create: `Sources/BismuthKit/App/SleepGuard.swift`
- Modify: `Sources/BismuthKit/App/ChatSession.swift` (`startRun` and the run's end)
- Modify: `Sources/BismuthKit/Tools/ToolTurn.swift` (the approval wait at the `approvals[blockID] = c` site, about
  line 138)
- Test: `Tests/BismuthKitTests/SleepGuardTests.swift`

**Interfaces:**
- Produces:
  - `@MainActor final class SleepGuard`, with these members:
    - `init(backend: SleepAssertionBackend = IOKitSleepBackend(), approvalCap: Duration = .seconds(7200), clock: any Clock<Duration> = ContinuousClock())`
    - `func runStarted()`, `func runEnded()`: counted across chats
    - `func approvalWaitStarted()`, `func approvalWaitEnded()`
    - `var isHeld: Bool`
  - `protocol SleepAssertionBackend { func acquire(reason: String) -> UInt32?; func release(_ id: UInt32) }`
  - `IOKitSleepBackend` uses `IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep, …, "Bismuth is running a model")`.
  - `AppModel.sleepGuard` is owned by `AppModel`. `ChatSession` calls it when a run starts, ends, stops or fails,
    and around approval waits.
- Rules:
  - Held while runs > 0.
  - While every running chat is only waiting for approval and the wait has lasted `approvalCap`, it is released.
    It is re-acquired when any run moves again.

- [ ] **Step 1: Write the failing tests** (a fake backend and a test clock).
  - `heldDuringRun`.
  - `releasedAfterRunEnds`.
  - `releasedOnStop`.
  - `approvalWaitHeldUntilCap`: still held at 1 h 59 m and released at 2 h. Approving re-acquires.
  - `oneAssertionForTwoRuns`.
- [ ] **Step 2:** Run `swift test --filter SleepGuardTests`. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. PASS.
- [ ] **Step 5:** Commit: `feat: keep the Mac awake while a run is going`.

### Task 7: Terminal rendering

**Files:**
- Modify: `Package.swift`
  - Add target `BismuthTerminal`, depending on `BismuthCore`.
  - Add executable `bismuth-cli`, depending on `BismuthTerminal`.
  - Add test target `BismuthTerminalTests`.
- Create: `Sources/BismuthTerminal/Style.swift` (ANSI on or off)
- Create: `Sources/BismuthTerminal/Wrap.swift`
- Create: `Sources/BismuthTerminal/BlockRenderer.swift`
- Create: `Sources/BismuthTerminal/ListRenderer.swift`
- Create: `Sources/bismuth-cli/main.swift`, a stub that prints usage
- Test: `Tests/BismuthTerminalTests/RenderTests.swift`

**Interfaces:**
- Produces:
  - `struct Style { let color: Bool; static func detect(environment: [String: String], isTTY: Bool) -> Style }`.
    `color` is false when `NO_COLOR` is present or the output is not a TTY.
  - `struct BlockRenderer`, with these members:
    - `init(width: Int, style: Style, showThinking: Bool)`
    - `func render(_ block: RemoteBlock, stepNumber: Int?) -> [String]`
    - `func renderCard(_ card: TaskCard) -> [String]`
    - `func approvalLine(tool: String, arguments: String) -> String`
  - `func ListRenderer.chats(_ chats: [RemoteChat], width: Int, style: Style, now: Date) -> [String]`, with
    numbered rows: number, title, state text (`running · step 7/50`, `waiting for approval`, `idle · 2h ago`).
  - `func ListRenderer.models(_ m: RemoteModels, width: Int, style: Style) -> [String]`, with numbered rows and
    badges.
- Rendering rules:
  - User: `> ` + text.
  - Assistant: light Markdown, as follows:
    - headings bold;
    - `**`/`*` emphasis styled;
    - fenced code indented 4 and dim;
    - links as `text (url)`.
  - Thinking: one dim line `Thinking… N words`, or the full text dim when `showThinking`.
  - Notice: `· text`, red for error.
  - Tool: one line `▸ name  args-one-line  status (1.2 s)`, then up to 20 result lines indented 2, plus
    `… /show N for the rest` when clipped.
  - Compaction: `── Compacted N steps ──`.
  - Everything wraps to `width`. A width under 20 is treated as 20.

- [ ] **Step 1: Write the failing tests.**
  - `eachBlockKindAt40And100Columns`: no line is longer than the width (measured in display columns).
  - `noColorHasNoEscapes`: with `Style(color: false)`, no output contains `\u{1B}`.
  - `clippedToolShowsMoreHint`.
  - `thinkingCollapsedCountsWords`.
  - `approvalLineMatchesCopy`: equals the Global Constraints string with tool `run_shell` and args
    `swift test --filter Tokenizer`.
  - `cardShowsPlanTicks`: done items `✓`, doing `▸`, todo `·`.
  - `chatListShowsStates`.
- [ ] **Step 2:** Run `swift test --filter BismuthTerminalTests`. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthTerminalTests`. PASS. Run `swift build --product bismuth-cli`.
- [ ] **Step 5:** Commit: `feat: terminal rendering for chat blocks, card and lists`.

### Task 8: The terminal session: commands, attach loop, launch

**Files:**
- Create: `Sources/BismuthTerminal/Arguments.swift`: `chats`, `open <n|title prefix>`, `new [message]`, `models`,
  `quit`, `--json`, none
- Create: `Sources/BismuthTerminal/Launcher.swift`: find or spawn the app, wait for the socket
- Create: `Sources/BismuthTerminal/TerminalSession.swift`: the attach loop with injected input, output and connection
- Create: `Sources/BismuthTerminal/LocalCommands.swift`: the terminal-only `/` commands
- Modify: `Sources/bismuth-cli/main.swift`: real wiring and SIGINT handling
- Test: `Tests/BismuthTerminalTests/SessionTests.swift`
- Test: `Tests/BismuthTerminalTests/LauncherTests.swift`

**Interfaces:**
- Consumes: Tasks 1, 3, 7, and `RemoteMirror`.
- Produces:
  - `enum Command { case attachCurrent, chats(json: Bool), open(String), new(String?), models(json: Bool), quit }`
    and `static func Arguments.parse(_ args: [String]) -> Result<Command, UsageError>`.
  - `struct Launcher`, with these members:
    - `static func appExecutable(cliPath: URL, environment: [String: String]) -> URL?`
      1. `BISMUTH_APP` wins.
      2. Otherwise resolve symlinks of `cliPath`.
      3. `…/Contents/Helpers/bismuth-cli` maps to `…/Contents/MacOS/Bismuth`.
      4. Otherwise use `Bismuth` in the same folder.
    - `static func ensureRunning(socket: URL, app: URL, timeout: Duration = .seconds(15), say: (String) -> Void) async throws -> SocketClient`
      1. Try to connect first.
      2. If that fails, `say("Starting Bismuth…")`.
      3. `posix_spawn` the app with `--headless`, `POSIX_SPAWN_SETSID`, stdio to `/dev/null`, and the environment
         passed through.
      4. Poll the connect every 100 ms until `timeout`.
  - `LocalCommands.parse(_ line: String) -> LocalCommand?`. It matches the exact first word only. These are the
    commands:
    - `/approve` (alias `/a`), `/always`, `/deny` (alias `/d`)
    - `/stop`, `/rerun`
    - `/edit [text]`: with no text, opens `$EDITOR` on a temp file holding the last user message and sends the saved
      text
    - `/thinking on|off|show|hide`
    - `/show N`, `/more`
    - `/attach <path>`: adds to the next send's `imagePaths`
    - `/chats`
    - `/exit`
    - `/help`: prints the server's command list plus these
  - A bare `a`, `A` or `d` line while an approval is pending maps to approve once, always and deny.
  - Anything else goes to the server as `send`.
  - `final class TerminalSession`, with these members:
    - `init(connection: RemoteConnection, input: LineInput, output: TextOutput, width: () -> Int, style: Style)`
    - `func run() async -> Int32`: the exit code
    - Protocols `RemoteConnection`, `LineInput` and `TextOutput` are injectable for tests.
- Behaviour:
  - Attach prints the card, then the snapshot blocks, then streams.
  - A pending approval in the snapshot prints its approval line at once.
  - Before `open` or `new` while the current chat is generating, the session asks with the switch prompt. Anything but
    `y` keeps the current chat.
  - On `chatSwitched`, the session prints `Switched to "<title>".` and re-attaches.
  - On `fellBehind`, it prints the line, then re-attaches.
  - On a dropped connection, it prints `Bismuth closed the connection.` and exits 1.
  - SIGINT while generating sends `stop`. SIGINT at an idle prompt, or EOF, detaches and exits 0.
  - `--json` for `chats` and `models` prints the reply's JSON array.
  - Line input is plain `readLine`-style. No third-party library.

- [ ] **Step 1: Write the failing tests** (a fake connection that scripts replies and events).
  - `argumentsParse`: all forms, plus usage on unknown.
  - `appExecutableInBundleAndBuildDir`.
  - `appExecutableHonoursOverride`.
  - `launcherSpawnsAndWaits`:
    - `BISMUTH_APP` points at a test script that creates a listening socket after 300 ms.
    - `ensureRunning` returns a client and said `Starting Bismuth…` once.
  - `launcherTimesOut`: no socket appears, so it throws after the timeout (use 1 s).
  - `attachPrintsCardThenBlocks`.
  - `pendingApprovalShownOnAttach`.
  - `bareAApprovesOnce`.
  - `switchAsksWhenRunning`: `n` keeps the chat and `y` sends `open`.
  - `sigintStopsThenDetaches`: one SIGINT while generating sends `stop`; one when idle exits 0.
  - `unknownSlashGoesAsMessage`.
  - `editOpensEditor`: `EDITOR` is a script that writes `fixed`, which gives `edit(lastUser, "fixed")`.
  - `droppedConnectionExitsOne`.
- [ ] **Step 2:** Run `swift test --filter BismuthTerminalTests`. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthTerminalTests`. PASS. Build `bismuth-cli`.
- [ ] **Step 5:** Commit: `feat: bismuth terminal session, launcher and commands`.

### Task 9: End-to-end: CLI against the real app

**Files:**
- Test: `Tests/BismuthKitTests/TerminalEndToEndTests.swift`
  - The test target adds a dependency on `BismuthTerminal`.
  - It drives a `TerminalSession` with scripted input against a real `ControlServer` on the fake engine.

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Write the tests.**
  - `e2eSendStreamApprove`:
    1. Ask first.
    2. Scripted input `hello`, then `a`, then EOF.
    3. The output contains the reply text and the tool line `done`.
    4. `app.current.log` has the same blocks as the session's mirror.
  - `e2eSlashCompactAndTask`.
  - `e2eTwoTerminalsSeeSameStream`.
  - `e2eWindowSwitchFollows`.
- [ ] **Step 2:** Run `swift test --filter TerminalEndToEndTests`. Fix whatever they find in the owning files.
- [ ] **Step 3:** Run the full `swift test`. PASS, apart from the known pre-existing order dependency.
- [ ] **Step 4:** Commit: `test: terminal client end to end`.

### Task 10: Install from Settings, and the bundle

**Files:**
- Create: `Sources/BismuthKit/Settings/CommandLineInstall.swift`: the logic
- Modify: `Sources/BismuthKit/Settings/PermissionsSettingsView.swift`, or the Settings window's general section where
  the step-limit row lives: one row
- Modify: `scripts/bundle-macos.sh`: build `bismuth-cli`, copy it to `Contents/Helpers/`, sign it inside-out with
  the helper
- Test: `Tests/BismuthKitTests/CommandLineInstallTests.swift`, plus the bundle test if one exists

**Interfaces:**
- Produces:
  - `struct CommandLineInstall`, with these members:
    - `init(home: URL, cliInBundle: URL, loginPath: String?)`
    - `var state: State`, where `State` is `.notInstalled`, `.installed`, `.pointsElsewhere(URL)`, `.cliMissing`
    - `func install() throws`: creates `~/.local/bin` if missing, and replaces only a symlink that points into a
      Bismuth bundle
    - `func uninstall() throws`
    - `var pathHint: String?`: `export PATH="$HOME/.local/bin:$PATH"  # add to ~/.zprofile` when `~/.local/bin` isn't
      on `loginPath`
  - `loginPath` is read once, off the main actor, from `/bin/zsh -lc 'printf %s "$PATH"'`.
- The Settings row reads **Command-line tool**, then an **Install `bismuth`** / **Uninstall** button, then the state
  line, then the PATH hint as selectable text when needed. It is accessibility-identified
  `settings-cli-install`.

- [ ] **Step 1: Write the failing tests** (a temp home).
  - `installCreatesSymlink`.
  - `installReplacesOldBismuthLink`.
  - `installRefusesForeignFile`: a regular file at `~/.local/bin/bismuth` throws and is untouched.
  - `uninstallRemovesOnlyOurLink`.
  - `pathHintWhenMissing`.
  - `rowShowsState`: a MetalUITesting view test.
- [ ] **Step 2:** Run them. FAIL.
- [ ] **Step 3:** Implement. Update the bundle script.
- [ ] **Step 4:** Run the tests and `scripts/bundle-macos.sh`.
  - `build/Bismuth.app/Contents/Helpers/bismuth-cli` exists and is signed (`codesign -v`).
  - `bismuth-cli chats` from the bundle with a temp `BISMUTH_DATA_DIR` starts the app and lists.
  - `bismuth-cli quit` leaves no `Bismuth` or `bismuth-engine` process of this test. Check by PID.
  - Delete `build/` artifacts afterwards if the script didn't use the usual location.
- [ ] **Step 5:** Commit: `feat: install the bismuth command from Settings`.

### Task 11: Measure

**Files:**
- Create: `Sources/bismuth-bench/TerminalBench.swift`: `bismuth-bench terminal`
- Modify: `Sources/bismuth-bench/main.swift`
- Results: `Bench/results/perf-history.jsonl` (`run=terminal`)

- [ ] **Step 1:** Per-token main-actor cost in release, with a scripted 2,000-piece reply on a 1,000-block chat:
  - (a) no client;
  - (b) one attached client;
  - (c) base commit, no feature.
  - Gates: (a) equals (c) within noise, and (b) − (a) is under 0.05 ms per piece.
- [ ] **Step 2:** Attach snapshot of 20 blocks from a 1,000-block chat: main-actor time under 20 ms.
- [ ] **Step 3:** CLI start to first output, with the app running: under 150 ms, median of 10.
- [ ] **Step 4:** Window frames while streaming with a client attached, using the release app and the frame recorder:
  no frame over budget, as in earlier stages.
  - Before timing, check for foreign GPU jobs (render.py, ComfyUI, other engines).
  - Wait in bounded stretches up to 40 min. After that, measure and mark the result PROVISIONAL with the job named.
- [ ] **Step 5:** Commit: `bench: terminal client costs`. Report each gate as PASS, FAIL or PROVISIONAL with numbers
  and load. Don't tune around a failure.

### Task 12: Headless launch (needs MetalUI)

**Precondition:** MetalUI record 500 (branch `feat/app-activation-policy`) is on MetalUI main. Proposed API:
- `App.activationPolicy: AppActivationPolicy` with `.regular`, `.accessory` and `.prohibited`. It is settable before
  `run()` and at runtime, and a non-regular launch doesn't activate the app.
- `App.onReopen: (@MainActor (_ hasVisibleWindows: Bool) -> Void)?`
- `run()` with zero windows keeps running.

Use the names MetalUI finally ships (check the merge commit).
- If either is not on MetalUI main when this task starts, take the spec's fallback. `Launcher` spawns without
  `--headless`, so the app opens with its window. Ledger it as a ruling and skip Steps 1–4.

**Files:**
- Modify: `Sources/Bismuth/main.swift`
  - Parse `--headless`.
  - Move window creation and `onCloseRequest` into `func openMainWindow()`. Call it at launch without the flag, and
    from the reopen hook.
  - Set accessory policy when headless, and regular when the window opens.
- Test: `Tests/BismuthKitTests/HeadlessLaunchTests.swift`. A process-level test with a temp `BISMUTH_DATA_DIR`,
  gated on `BISMUTH_LIVE=1` because it launches the real app.

- [ ] **Step 1: Write the test.**
  `headlessStartsListsAndQuits`:
  1. `bismuth-cli chats` with no app running starts it.
  2. No window is open: the app reports a window count of 0 via a `--headless` diagnostic line on stderr, or
     autopilot output.
  3. It lists chats.
  4. `bismuth-cli quit` ends it with no `bismuth-engine` left. Check by PID.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS. By hand: start headless, then `open -a build/Bismuth.app`. The window appears. Closing
  it quits.
- [ ] **Step 5:** Commit: `feat: start Bismuth without a window for the terminal`.

### Task 13: Live check and hands-on doc

**Files:**
- Create: `docs/terminal-hands-on.md`

- [ ] **Step 1: Live run on Nemotron 4B (release bundle).**
  1. Start a multi-step run in the window at Ask first.
  2. From a second terminal over `ssh localhost`, run `bismuth`: it attaches mid-run.
  3. Approve a step with `a`, then send a message.
  4. Run `/compact`, then `/task`.
  5. Detach. The window shows the same chat.
  6. Run `pmset -g assertions`: `Bismuth is running a model` appears during the run and is gone after.
- [ ] **Step 2: Write the hands-on doc.** It is a short checklist for the user from Moshi:
  - install from Settings, and the PATH line;
  - `bismuth`, `bismuth chats`, `open`, approve, `/compact`, Ctrl-C;
  - what the Mac needs: awake, plugged in, lid open or clamshell with power; SSH/mosh reachable.
- [ ] **Step 3:** Clean up: test chats in a temp data dir, scratch files, and your own processes by PID.
- [ ] **Step 4:** Commit: `docs: terminal client hands-on`.
