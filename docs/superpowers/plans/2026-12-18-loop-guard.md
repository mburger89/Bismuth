# Loop Guard Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Notice when a model loops (the same call with the same result, a short back-and-forth cycle, or text that
repeats while it streams), tell it plainly, and if it keeps going, pause the reply with **Continue** and **Stop** in the
Mac window, on the iPhone and in `bismuth-cli`.

**Architecture:** Two pure value types in BismuthCore decide everything. `LoopGuard` watches the reply's tool calls
(the notes, skips and cycles). `RepeatingText` watches streamed text inside `ChatLog`, which cuts and trims the reply
when it fires. `ChatSession` holds a paused reply open on a continuation, the way it holds an approval wait: the run
stays alive, the engine is freed, and Continue, a steer or Stop resumes it. One optional flag field and one new request
carry the pause to the phone and the terminal.

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, BismuthWire package (shared with the phone), SwiftUI (phone
repo BismuthMobile).

**Spec:** `docs/superpowers/specs/2026-12-18-loop-guard-design.md` (approved 2026-12-18).

## Global Constraints

- Copy, verbatim from the spec:
  - repeated-step note `[Bismuth: this exact call already ran at step N with the same result.]`, followed by a line break
    and the result;
  - skipped-call note `[Bismuth: skipped — this exact call already ran 2 times with the same result (steps N, M). Its result is above.]`
    (U+2014 dash), which is the whole result;
  - notice `The model is repeating itself.`; buttons `Continue` and `Stop`; terminal command `/continue`.
- `read_file` keeps its existing note (`RepeatRead`). The guard never adds a second note to a `read_file` result.
- Thresholds: `RepeatingText.minStretch = 20`, `stretchRepeats = 5`, `tokenRepeats = 50`, `keptRepeats = 2`,
  `maxStretch = 512`; `LoopGuard.cycleLengths = 2...4`. A call is skipped the 3rd time and pauses the 4th.
- `NoContentSteeringTests` stays green. Exactly two allowlist entries are added on purpose (Task 4). The pause notice
  is a log notice, and notices never reach a prompt.
- `ComposerKeystrokeCostTests` budget, 47 element requests per keystroke, holds while a reply is paused (Task 6).
- Lean: the text watch costs at most `maxStretch` compare-and-adds per streamed Unicode scalar, in two fixed buffers
  allocated once per reply block. Nothing is allocated per piece. Observed values change only when a pause starts or ends.
- Wire: `RemoteProtocol.version` stays `3` and `phoneVersions` stays `2...3`. Only optional fields and one new request.
- Tests never touch the real engine, home folder, Keychain or zsh. They use the fake engine (`AppFixture`), temp dirs,
  `MemorySecretStore` and `ScriptedPtySpawner`.
- Builds and tests go through the shared build lock with focused filters, with at least 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter "<X>"`. The wire package and the phone kit run the same way
  with `--package-path`.
- Feature branch `feat/loop-guard` from master `ff81547`. Phone branch `feat/loop-guard` in BismuthMobile, with
  `BISMUTH_WIRE_PATH` pointing at the feature branch's `Packages/BismuthWire`. Worktrees go in the usual worktree folder,
  one per task.
- No bare `git stash`. Never commit `.superpowers/`. MetalUI gaps go to the MetalUI session and are not worked around.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 Homes.** `LoopGuard` lives in `Sources/BismuthCore/Tools/LoopGuard.swift`, beside `RepeatRead`. `RepeatingText`
  lives in `Sources/BismuthCore/Chat/RepeatingText.swift` and is driven by `ChatLog`, which owns the streamed blocks it
  trims. Both are pure value types. The guard's state is a field of `ToolTurn`, which exists for one run, so a new
  message starts fresh by construction. Appending a steer replaces it with a new `LoopGuard()`.
- **R2 Step numbers.** "Step N" is the tool block's `ToolSteps` number. That is the numbering `RepeatRead` and the
  terminal's `/show N` already use. A skipped call still gets its tool block and number. The step limit counts generate
  steps, so the generate that asked for a skipped call counts as it always did. The limit itself does not change.
- **R3 What counts.**
  - The key is the tool name plus the arguments as canonical JSON (`JSONEncoder` with `.sortedKeys` and
    `.withoutEscapingSlashes`).
  - A call counts once its block settles `.done`, `.failed` or `.blocked`. That covers calls that ran and Bismuth's own
    answers, such as an unknown tool.
  - Denied, not-run and stopped calls never count and are never skipped. A call the user denied is asked again.
  - "Same result" means `LoopGuard.comparable(result)` is equal: the result with a leading `RepeatRead` note or guard
    note removed.
- **R4 Same-call streak.** Each key keeps the steps whose runs returned its latest result. A different result restarts
  the streak at this run.
  - 2nd run with the same result: `.note(step: first)`, which the session prepends (never for `read_file`).
  - 3rd call: decided before the permission check and before the call runs. It is skipped without asking: the block is
    `.done` and its result is `skipNote(steps: first two)`.
  - 4th and later: the same skip text, and the reply pauses after that call.
  - Continue keeps the state, so the next identical call pauses again.
- **R5 Cycles.** The guard keeps the reply's history of signatures (key and comparable result). A skipped call carries
  the result it stands for. For each length p in 2...4 a counter grows while each signature equals the one p places
  back, and resets to 0 otherwise.
  - Counter reaches p (the first full repeat): note the call, with N the step p calls back. A call that R4 already
    noted gets nothing more.
  - Counter ≥ 2p and a multiple of p: pause after the call.
  - A length whose last p signatures are all the same is R4's case and is ignored there. The smallest length that fires
    acts.
  - Because both rules point at an earlier identical call with the same result, the note wording is shared.
- **R6 Repeating text.** This is the one algorithm the signatures do not determine. See Task 3.
  - "Characters" means Unicode scalars, and a "token" is one streamed piece, since the engines emit one piece per
    sampled token.
  - The stretch's own smallest period must be at least 20. A stretch that is itself a shorter repeat never fires the
    stretch rule: rules, `ababab`, ` 0 | 0 |` cells.
  - Both the stretch and the token must hold a letter (`Unicode.Scalar.Properties.isAlphabetic`, which includes CJK).
    Table rules, box drawing, whitespace and runs of digits never fire.
  - The count restarts at every new streamed block: thinking↔answer switches, and text after a tool call.
- **R7 Cut and trim.** When `RepeatingText` fires, `ChatLog` does the following:
  - appends the piece only up to the firing scalar;
  - trims `drop` scalars (stretch rule), or the trailing copies of the piece beyond 2 (token rule), from the open block,
    journaled as `.updated`, and removes a block trimmed to empty;
  - sets `repeatCut`, ignores every later piece of that reply, and discards the splitter's and parser's held text when
    it flushes.

  `ChatSession` then cancels the request like a steer cut (not a Stop, so no `Stopped.` notice) and settles the
  generate's calls as not run.
- **R8 The pause.** The run stays alive: `isGenerating` stays true and the composer keeps its Stop button.
  `pauseForLoop` does the following:
  - appends the `.info` notice and sets the observed `pausedNoticeID`;
  - releases the engine turn;
  - counts as a wait for the sleep guard (`approvalWaitStarted/Ended`) and as waiting for the user in the sidebar and
    chat list (`app.approvalsChanged(id, waiting:)`);
  - sends no push (see Q1);
  - waits on `loopPause: CheckedContinuation<LoopPauseChoice, Never>`.

  Continue, a steer or any stop (user, model switch, shutdown, delete) resumes it. A stop ends the run with the usual
  stopped notice.
- **R9 Continue resumes.** It retakes the engine turn at the front and the step loop goes on to the next generate, with
  the guard's state kept. After a text pause, the next generate's `RepeatingText` is primed with the kept tail
  (`ChatLog.repeatTail`), so three more copies pause again.
- **R10 Typing while paused steers.**
  - While paused, `submit` queues the message and steers with it at once. `steerQueued` also resumes the pause. The
    window, the phone and the terminal all reach the session this way.
  - The steer is appended inside the pause. If its pictures don't fit (`steerImagesDontFit`), it stays queued and the
    reply stays paused.
  - An appended steer resets the guard and drops the text prime.
- **R11 The limit wins.** When the step that would pause also reaches the step limit, the limit's notice ends the run
  and there is no pause.
- **R12 Mac layout.**
  - A new transcript row `.loopPause(noticeID:)` comes right after the pause notice's block. `LoopPauseRow` is an
    `HStack(spacing: Pixels(8))` with `Button("Continue")` and `Button("Stop")` in the default style, like
    `ApprovalRow`.
  - Ids: row `loop-pause`, buttons `loop-continue` and `loop-stop`.
  - The row shows only while `host.pausedNoticeID` names that notice. The notice stays in the chat afterwards with no
    buttons.
  - MetalUI has `Button`, `HStack` and `.buttonStyle`, so no gap is expected. Any gap is reported, not worked around.
- **R13 Wire.**
  - `RemoteFlags.pausedNoticeID: String?` is non-nil exactly while the reply is paused, and names the notice block the
    buttons belong to. It is nil, so the key is absent, otherwise, which leaves today's flag JSON unchanged.
  - New request `RemoteRequest.continueReply`.
  - An older Mac cannot decode the new request: it answers "Couldn't read that request." and closes. So clients send it
    only while the flags carry `pausedNoticeID`, which only a Mac with this change sends.
  - The Mac answers `.ok`, or `.line("Nothing to continue.")` when nothing is paused.
- **R14 Terminal.**
  - `/continue` is a local command. With no `pausedNoticeID` it prints `Nothing to continue.` and sends nothing.
  - The prompt shows while paused, as it does for an approval, so a typed line steers. Ctrl-C and `/stop` stop.
  - The notice prints as any notice does.
  - A one-shot run (`finishRunAtEnd`) stops waiting at a pause and exits 1. The reply stays paused on the Mac.
  - Text the terminal already printed stays on screen when the Mac trims it; only the mirror updates.
- **R15 Phone.**
  - Under the notice whose id is `flags.pausedNoticeID`: `Continue` and `Stop`, `.bordered`, in a `ViewThatFits` like
    the approval buttons, disabled while read-only.
  - An older phone shows the notice text and its toolbar Stop.
  - An older Mac never sends the field, so the phone never shows Continue.
- **R16 Fake engine.** New script key `"numberCalls": true`: every `{n}` in a streamed token of a chat generate becomes
  that generate's 1-based call number. Existing tests whose script repeats one identical call (for example "the last
  entry repeats") would now pause. They put `"n": "{n}"` in that call's arguments, which makes each call distinct.

## Review Focus

1. A polled call whose result changes, such as a growing build log or `git status` after an edit → never noted or
   skipped; the streak restarts at each new result. *Tests in Task 2 and Task 4.*
2. Stop, a model switch, or quitting while paused → the reply ends with `Stopped.` or the switch notice. The pause's
   sleep-guard wait and waiting state clear, and nothing hangs. *Tests in Task 4.*
3. A message typed while paused, in the window, on the phone or in the terminal → it goes in as a steer at once and the
   counts start fresh. If its pictures don't fit, it stays queued and the reply stays paused.
   *Tests in Task 4, Task 6 and Task 7.*
4. The step limit reached on the step that would pause → only the limit's notice; no pause, no buttons.
   *Test in Task 4.*
5. Mixed versions:
   - An older phone decodes flags with `pausedNoticeID`.
   - A new phone or terminal against an older Mac never shows Continue and never sends `continueReply`.
   - A one-shot terminal run does not wait forever on a pause.

   *Tests in Task 1, Task 8 and Task 9.*

---

### Task 1: Wire — the pause flag and `continueReply`

**Files:**
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift` (`RemoteFlags`, `RemoteRequest`)
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/LoopGuardWireTests.swift`

**Interfaces — Produces:**
```swift
// RemoteFlags: new optional field, last init parameter `pausedNoticeID: String? = nil`
/// The pause notice's block id while the reply is paused for repeating itself. Absent from older servers.
public var pausedNoticeID: String?
// RemoteRequest
case continueReply          // not phone-only; `isPhoneOnly` unchanged
```

- [ ] **Step 1: Write failing tests:**
  - `flagsWithPauseRoundTrip`: `RemoteFlags(generating: true, pausedNoticeID: "n7")` encodes and decodes equal.
  - `defaultFlagsCarryNoPauseKey`: the encoded `RemoteFlags()` has no `"pausedNoticeID"`.
  - `continueReplyRoundTrip`: a `ClientMessage(id: 3, request: .continueReply)` line decodes equal.
  - **Review Focus 5:** `flagsWithoutPauseDecodeAsNil`: the JSON
    `{"generating":true,"stopping":false,"compacting":false,"thinking":false}` decodes with `pausedNoticeID == nil`.
  - **Review Focus 5:** `olderShapeIgnoresThePauseKey`: that JSON plus `"pausedNoticeID":"n7"` decodes into a mirror of
    the old `RemoteFlags`, a private test struct with the old fields only.
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire --filter LoopGuardWireTests` (through the lock).
  Expect compile failures.
- [ ] **Step 3: Implement** the field and the case.
- [ ] **Step 4: Run** the wire tests, then `swift build` of the Mac package (through the lock). Expect PASS and a clean
  build.
- [ ] **Step 5: Commit** `Loop guard: pause flag and continue request`.

### Task 2: `LoopGuard` — notes, skips and cycles

**Files:**
- Create: `Sources/BismuthCore/Tools/LoopGuard.swift`
- Modify: `Sources/BismuthCore/TaskCard/TaskFacts.swift` (`contentLength` also leaves out the guard note)
- Test: `Tests/BismuthCoreTests/Tools/LoopGuardTests.swift`

**Interfaces — Produces:**
```swift
public struct LoopGuard: Sendable, Equatable {
    public init()
    public struct Key: Hashable, Sendable { public let name: String; public let arguments: String }  // R3
    public static func key(_ call: ToolCall) -> Key
    public enum Decision: Equatable, Sendable { case run, skip(steps: [Int]), skipAndPause(steps: [Int]) }
    public func decide(_ key: Key) -> Decision                      // R4: before a call runs
    public enum Outcome: Equatable, Sendable { case none, note(step: Int), pause }
    public mutating func ran(_ key: Key, result: String, step: Int) -> Outcome      // a counted call that ran (R3)
    public mutating func skipped(_ key: Key, step: Int) -> Outcome  // after .skip/.skipAndPause; .pause for skipAndPause or a cycle
    public static let cycleLengths = 2...4
    public static func note(step: Int) -> String                    // the repeated-step note, no line break
    public static func skipNote(steps: [Int]) -> String             // steps.count == 2
    public static func noteLength(in result: String) -> Int         // the guard note plus its "\n" at the start; 0 otherwise
    public static func comparable(_ result: String) -> String       // result without a leading RepeatRead or guard note
}
```
The cycle counters work like R6's run counters: an `[Int]` per length, updated as each signature is appended.

- [ ] **Step 1: Write failing tests:**
  - `noteWording`: `note(step: 4) == "[Bismuth: this exact call already ran at step 4 with the same result.]"`.
  - `skipNoteWording`: `skipNote(steps: [2, 5])` is the spec text with `(steps 2, 5)`.
  - `keyIgnoresArgumentOrderAndCallID`: `{"a":1,"b":"x"}` built in either order, and with different call ids, gives
    one key; `"b":"y"` gives another.
  - `secondNotesThirdSkipsFourthPauses`:
    - `ran(k, "r", 1) == .none`, then `ran(k, "r", 3) == .note(step: 1)`.
    - `decide(k) == .skip(steps: [1, 3])` and `skipped(k, 5) == .none`.
    - `decide(k) == .skipAndPause(steps: [1, 3])` and `skipped(k, 6) == .pause`.
    - Counts are kept: `decide(k)` is still `.skipAndPause`.
  - `notesAreLeftOutWhenComparing`: `ran(k, RepeatRead.note(step: 1) + "\nbody", 2)` after `ran(k, "body", 1)` is
    `.note(step: 1)`. A result that starts with the guard note compares the same way.
  - `noteLengthCounts`: `note + "\nbody"` gives `note.count + 1`. A note not at the start gives 0, and so does `""`.
  - `factSizeLeavesOutTheLoopNote`: `TaskFacts.contentLength(note(step: 2) + "\nbody") == 4`.
  - `twoCallCyclePausesOnTheThirdRound`: keys A, B with fixed results, one call per step from 1 to 6.
    - A1 and B2 give `.none`; A3 gives `.note(1)`; B4 gives `.note(2)`.
    - A5: `decide` gives `.skip`, then `skipped` gives `.none`.
    - B6: `decide` gives `.skip`, then `skipped` gives `.pause`.
  - `alternatingResultsCycleNotesThenPauses`: one key, results x, y, x, y, x, y at steps 1 to 6. Steps 1 to 3 give
    `.none`, step 4 gives `.note(step: 2)`, step 5 gives `.none` and step 6 gives `.pause`. After that, x at 7 gives
    `.none` and y at 8 gives `.pause` (counts kept).
  - `oneCallRepeatingIsNotAlsoACycle`: A ran at 1 and 2, skipped at 3, pausing at 4. Only R4's outcomes appear, and the
    pause comes at 4, not earlier.
  - `aNotedCallGetsOneNote`: in the two-call cycle, B4 is `.note(step: 2)` exactly once, not a second time from the
    cycle rule.
  - **Review Focus 1:** `changedResultRestartsTheStreak`: r1 at 1, r2 at 2 (`.none`), r2 at 3 (`.note(step: 2)`), then
    `decide` gives `.skip(steps: [2, 3])`.
- [ ] **Step 2: Run** `--filter "LoopGuardTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "LoopGuardTests|RepeatReadTests|TaskCardRendererTests"`. Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: notes, skips and cycles`.

### Task 3: `RepeatingText` and the cut in `ChatLog`

**Files:**
- Create: `Sources/BismuthCore/Chat/RepeatingText.swift`
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift` (`beginReply`, `applyPiece`, `appendStreamed`, `flushReply`)
- Test: `Tests/BismuthCoreTests/Chat/RepeatingTextTests.swift`, `Tests/BismuthCoreTests/Chat/ChatLogRepeatTests.swift`,
  plus a case in `ChatLogPerfTests` (gated by `BISMUTH_PERF=1`)

**Interfaces — Produces:**
```swift
public struct RepeatingText: Sendable {
    public static let minStretch = 20, stretchRepeats = 5, maxStretch = 512, tokenRepeats = 50, keptRepeats = 2
    public init()
    /// The token rule, fed every raw streamed piece: true when this piece makes 50 identical pieces in a row
    /// (a piece without a letter counts for nothing and breaks no run of other pieces).
    public mutating func piece(_ piece: String) -> Bool
    public struct Hit: Equatable, Sendable {
        public var keep: Int   // scalars of the fed text up to and including the one that completed the 5th copy
        public var drop: Int   // scalars to take off the block's end once `keep` is appended: 3 × the stretch's length
    }
    /// The stretch rule, fed the text the open block shows.
    public mutating func text(_ text: String) -> Hit?
    public mutating func prime(_ text: String)   // feeds text, ignoring hits (R9)
    public mutating func resetText()             // a new block (R6)
}
// ChatLog
public mutating func beginReply(modelName: String, parser: ToolCallParser? = nil, failedBlocksAllowed: Int = 0,
                                repeatPrime: String = "")
public private(set) var repeatCut: Bool     // the reply in progress was cut by RepeatingText; cleared by beginReply
public private(set) var repeatTail: String  // after a cut: the trimmed block's last 2 × maxStretch scalars
```
The stretch rule, which must stay this cheap. `ring` holds the last `maxStretch` scalars and `run[p]` is the length of
the current run of positions where a scalar equals the one p places back:
```
for each scalar x (index i within this call's text; `seen` = scalars since reset):
  for p in 1...min(seen, maxStretch):
    run[p] = (x == ring[(seen - p) % maxStretch]) ? run[p] + 1 : 0
    if p >= minStretch, run[p] == 4 * p,                                   // fires once, as the 5th copy completes
       no q in 1..<minStretch has run[q] >= p - q,                         // the stretch is not itself a shorter repeat
       the last p scalars hold a letter:
         return Hit(keep: i + 1, drop: (stretchRepeats - keptRepeats) * p)
  ring[seen % maxStretch] = x; seen += 1
```
In `ChatLog`, `applyPiece` feeds `piece(_:)` before the splitter, and `appendStreamed` feeds `text(_:)`.
`appendStreamed` calls `resetText()` when it opens a block other than the reply's first.

- [ ] **Step 1: Write failing tests.** Detector tests feed text in pieces of 3 to 6 scalars through both `piece` and
  `text`, unless the test says otherwise. Let `s = "I will check the file again to be sure. "` (40 scalars).
  - `fiveCopiesHitAtTheFifth`: `s` × 4 gives no hit. Within the 5th copy there is a hit, with
    `drop == 120` and `keep` landing on the 5th copy's last scalar.
  - `nineteenScalarStretchNeverHits`: a 19-scalar unit with letters, × 10, gives no hit. A 20-scalar unit × 5 hits.
  - `tokenFiftyInARow`: `" the"` × 49 gives false, and the 50th gives true. A different piece in between restarts the
    count.
  - `piecesWithoutLettersNeverHit`: 200 × `"─"`, 200 × `"    "` and 200 × `"0"` all give false.
  - `markdownTableNeverHits`: a header row, then a separator of 6 cells of 22 dashes (`|----------------------|` ×
    6), then 40 rows `| row \(i) | macOS 15 and later | yes | 12 ms | ok | — |` (long identical cells).
  - `numberedListNeverHits`: 60 lines `\(i). Run \`swift test --filter Suite\(i)\` and check the output.\n`.
  - `boxTableNeverHits`: 20 rows framed with `─` × 80 lines and `│` cells, streamed one scalar per piece.
  - `codeNeverHits`: a Swift snippet with 10 `    }\n` lines in a row, 32-space indents, and 8 lines
    `    var field\(i): Int = 0\n`.
  - `zeroMatrixNeverHits`: 10 rows `[0, 0, 0, 0, 0, 0, 0, 0, 0, 0],\n`.
  - `shortPeriodStretchNeverHits`: 400 scalars of `ab` fed through `text` gives nil.
  - `cjkSentenceHits`: `我会再检查一次这个文件，然后继续下一步的工作。` (23 scalars) × 5 hits with `drop == 69`.
  - `primeCountsTowardTheNextHit`: `prime(s + s)`, then `s` × 3, hits. Without the prime, `s` × 3 does not.
  - `resetForgets`: `s` × 3, then `resetText()`, then `s` × 3, gives no hit.

  ChatLog tests:
  - `answerRepeatIsCutAfterTwoCopies`: pieces of `"Intro. " + s × 6`. Afterwards `repeatCut`, and the answer text is
    `"Intro. " + s + s`. Later pieces change nothing.
  - `thinkingRepeatTrimsTheThinkingBlock`: `<think>` + `s` × 5 leaves a thinking block of `s + s`.
  - `tokenRepeatKeepsTwo`: `"Okay."` + `" the"` × 50 leaves `"Okay. the the"`.
  - `newBlockRestartsTheCount`: `s` × 3 in thinking, then `s` × 3 in the answer, is not cut.
  - `heldTextIsDroppedAfterACut`: with a parser, a cut, then a pending `<tool_call>` start, `finishReply(nil)` appends
    nothing and `takeToolCalls()` is empty.
  - `trimIsJournaled`: with journaling on, the drained changes contain `.updated` of the trimmed block, and a
    `LogMirror` fed them equals the blocks.
  - `repeatTailIsTheKeptEnd`: after a cut, `repeatTail` is the last ≤ 1024 scalars of the trimmed block.
  - `primedReplyCutsSooner`: `beginReply(..., repeatPrime: s + s)`, then `s` × 3, cuts, and the reply's assistant
    block is removed (trimmed to empty).

  Perf: `repeatWatchCostPerScalar`: 200 000 scalars of varied prose through `applyPiece` in 4-scalar pieces. The
  test prints the time per scalar and expects at most 2 µs in a release build.
- [ ] **Step 2: Run** `--filter "RepeatingTextTests|ChatLogRepeatTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "RepeatingTextTests|ChatLogRepeatTests|ChatLogTests|ChatLogToolTests|LogJournalTests|ThinkingSplitterTests|ChatLogSteeredTests"`.
  Expect PASS. Run the perf case once with `BISMUTH_PERF=1` and note the numbers in the report.
- [ ] **Step 5: Commit** `Loop guard: repeating text is cut in the log`.

### Task 4: The session — tool notes, skips and the pause

**Files:**
- Create: `Sources/BismuthKit/App/ChatSession+LoopPause.swift`
- Modify:
  - `Sources/BismuthKit/Tools/ToolTurn.swift`: the `ToolTurn` fields, `processCall` and `runToolCalls`.
  - `Sources/BismuthKit/App/ChatSession.swift`:
    - `stop(origin:)` resumes the pause with `.stopped`;
    - `steerQueued` resumes it with `.steered`;
    - `submit` steers while paused;
    - `appendSteers() -> Bool`, and `runStep` resets `turn.loopGuard` and `turn.repeatPrime` when it appends;
    - `finishReply` clears the pause.
  - `Sources/BismuthKit/Chat/ChatUI.swift`: `ChatHost` requirements and defaults.
  - `Sources/BismuthFakeEngine/main.swift`: `numberCalls` (R16), documented in the header comment.
  - `Tests/BismuthKitTests/NoContentSteeringTests.swift`: the allowlist, a scenario, and the helper texts.
  - Existing tests that repeat one identical call (R16). Known: `StepLimitTests`, `CompactionTurnTests`,
    `CompactionProgressTests`, and the `reads` helper in `NoContentSteeringTests`. Fix any others that Step 4's run
    shows pausing the same way.
- Test: `Tests/BismuthKitTests/LoopGuardTurnTests.swift`

**Interfaces — Consumes:** Task 2. **Produces:**
```swift
// ToolTurn
var loopGuard = LoopGuard()
var pauseRequested = false
var repeatPrime: String?          // set by Task 5
// ChatSession
public private(set) var pausedNoticeID: String?        // observed; set only when it changes
static let repeatingNotice = "The model is repeating itself."
enum LoopPauseChoice: Sendable { case continued, steered, stopped }
@ObservationIgnored var loopPause: CheckedContinuation<LoopPauseChoice, Never>?
public func continueReply()                            // resumes a paused reply with .continued; no-op otherwise
func pauseForLoop(turn: inout ToolTurn, app: AppModel) async   // R8 to R10; returns once resumed
// ChatHost, with defaults nil and a no-op
var pausedNoticeID: String? { get }
func continueReply()
// Fake engine script key
"numberCalls": Bool                                    // R16
```
Behaviour:
- `processCall`, right after its first `stopRequested` check and before chat tools: when `decide(key)` is `.skip` or
  `.skipAndPause`, finish the block `.done` with `skipNote`, then call `skipped`. A `.pause` sets `turn.pauseRequested`.
  Return true.
- After each call settles counted (R3), `runToolCalls` calls `ran(key, result:, step:)`.
  - `.note(step)` prepends `LoopGuard.note(step:) + "\n"` to the record's result, except for `read_file`.
  - `.pause` sets `turn.pauseRequested`, and the step's remaining calls settle `.notRun`.
- After the loop's persist, `reachedStepLimit` is checked first (R11). Then a requested pause runs `pauseForLoop`.
  After a stop, it appends `stoppedNotice` and returns false.
- `pauseForLoop` (in this order):
  1. If a steer is already waiting, append it and return.
  2. Append the notice and set `pausedNoticeID`; persist.
  3. Release the engine turn if held (`claimPaused = true`).
  4. Start the sleep-guard wait and call `app.approvalsChanged(id, waiting: true)`.
  5. Wait. On `.steered`, call `appendSteers()`. If it appended, reset the guard and `repeatPrime`; otherwise wait
     again (R10).
  6. Clear the pause, the wait and the waiting state.
  7. Unless stopped, retake the engine turn at the front and set `claimPaused = false`.

- [ ] **Step 1: Write failing tests.** Use `StubTool` and `ToolTurnTests`-style rigs, `.fullAccess` unless said.
  `call` is one fixed stub call, and `paused` means `waitUntil { session.pausedNoticeID != nil }`.
  - `secondSameResultGetsTheNote`: `[call, call, "Done."]` gives `records[1].result == LoopGuard.note(step: 1) + "\nok"`,
    `records[0].result == "ok"` and stub calls == 2.
  - `thirdIsSkipped`: `[call × 3, "Done."]` gives stub calls == 2 and `records[2]` `.done` with `skipNote(steps: [1, 2])`.
    The 4th generate's tool message carries that text.
  - `fourthPauses`: `[call × 4, "Done."]` gives the following while paused:
    - the last notice is `The model is repeating itself.`, its block id is `pausedNoticeID`, and `isGenerating` is
      true;
    - stub calls == 2 and `records[3]` has the skip text;
    - `app.awaitingApprovalChatIDs` contains the chat and the turn line is free.
  - `continueResumesWithCountsKept`:
    - `[call × 4, "Done."]` paused, then `continueReply()`: the reply ends with `"Done."` and `pausedNoticeID == nil`.
    - `[call × 5, "Done."]`: a second pause after Continue, so two notices.
  - `readFileKeepsItsOwnNote`: a real `ReadFileTool` on a temp file × 2 gives the second result starting with
    `RepeatRead`'s note and not containing `"this exact call"`. × 3 gives the third skipped.
  - `twoToolCyclePauses`: tools A and B, `[A, B, A, B, A, B, "Done."]`, pause after the 6th. A and B each ran 2 times.
  - `alternatingResultsCyclePauses`: a tool answering `x`, `y`, `x`, … with the same arguments gives
    `records[3].result == note(step: 2) + "\ny"` and a pause after the 6th.
  - `pauseSettlesTheRestOfTheStep`: one reply with 4 identical calls and then a different one. The 4th has the skip
    text and the 5th is `.notRun`.
  - `deniedCallsAreAskedAgain`: `.askFirst` and a non-read-only stub, denied 3 times (wait for the approval, then
    `deny`): three approval prompts and no skip text.
  - `newMessageStartsFresh`: reply 1 is `[call, call, "Done."]` and reply 2 is `[call, "Done."]`. Reply 2's call runs
    with no note.
  - **Review Focus 1:** `changingResultIsNeverSkipped`: a tool answering `n=1`, `n=2`, … × 5 then `"Done."`. All 5
    run, with no note and no pause.
  - **Review Focus 2:** `stopWhilePausedEnds(origin:)` for `.user` and `.modelSwitch`. Paused, then `stop(origin:)`
    gives:
    - not generating, with the last notice `Stopped.` or `AppModel.modelChangedNotice`;
    - `awaitingApprovalChatIDs` empty and `app.sleepGuard.isHeld == false`.
  - **Review Focus 3:** `typedMessageWhilePausedSteers`: `[call × 4, call, "Done."]` paused, then
    `submit("try another way", images: [])` gives `.queued`.
    - A steered user block follows the notice.
    - The 5th generate's call runs (stub calls == 3) and the reply ends with no second pause.
  - **Review Focus 3:** `steerWhosePicturesDontFitStaysPaused`: paused, then a submit whose images don't fit (built as
    `SteerTests` builds its `steerImagesDontFit` case). Still paused, and the message is still queued.
  - **Review Focus 4:** `stepLimitWinsOverPause`: limit 4, `[call × 4]`. The run ends with `stepCapNotice(4)` and
    `pausedNoticeID` was never set.

  NoContentSteering:
  - Add `"loop note"` (`BismuthCore/Tools/LoopGuard.swift (note)`), template
    `[Bismuth: this exact call already ran at step {N} with the same result.]\n`.
  - Add `"loop skip note"` (`(skipNote)`), template
    `[Bismuth: skipped — this exact call already ran 2 times with the same result (steps {N}, {N}). Its result is above.]`
    with `.wholeLine`, in `toolResult`.
  - Add both to `helperTextsFromTheProductMatchTheAllowlist`.
  - New scenario `loopNotesAreAllowlistedAndThePauseNeverReachesTheModel`: `"Checking.\n" + call` × 4, then
    `"All done."`. Pause, `continueReply()`, wait for the end.
    - Both entries are matched.
    - No request contains `The model is repeating itself.`
- [ ] **Step 2: Run** `--filter "LoopGuardTurnTests|NoContentSteeringTests"`. Expect failures.
- [ ] **Step 3: Implement**, including `numberCalls` and the R16 test fixes.
- [ ] **Step 4: Run** `--filter "LoopGuardTurnTests|NoContentSteeringTests|ToolTurnTests|StepLimitTests|SteerTests|ChatQueueTests|CompactionTurnTests|CompactionProgressTests|TaskCardTurnTests|FindToolsTurnTests|MCPToolTurnTests|ChatSessionTests|SleepGuardTests"`.
  Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: notes, skips and the pause in the reply loop`.

### Task 5: The session — repeating text cuts the generate

**Files:**
- Modify: `Sources/BismuthKit/App/ChatSession.swift` (`runStep`: `beginReply`'s prime, the `.text` case, the branch
  after the stream)
- Test: `Tests/BismuthKitTests/RepeatingTextTurnTests.swift`

**Interfaces — Consumes:** Task 3 (`repeatCut`, `repeatTail`, `beginReply(repeatPrime:)`) and Task 4 (`pauseForLoop`,
`turn.repeatPrime`). **Produces:** nothing new.

Behaviour:
- `beginReply` gets `repeatPrime: turn.repeatPrime ?? ""`, and then `turn.repeatPrime = nil`.
- After `log.applyPiece(piece)`, if `log.repeatCut` holds, `requestRepeatCut()` runs. It is a twin of `requestSteerCut`
  with its own `repeatCutRequested` flag.
- `finishReply`'s `stoppedText` is nil for either cut unless a Stop was asked.
- After the stream, the steer-cut branch keeps priority. Then, for a repeat cut that did not fail:
  1. Settle the calls `.notRun` and drop the malformed reasons.
  2. On a Stop, return false.
  3. Otherwise set `turn.repeatPrime = log.repeatTail`.
  4. Check the step limit (R11).
  5. Run `pauseForLoop`; after a stop, append `stoppedNotice` and return false.
  6. Return true.

- [ ] **Step 1: Write failing tests.** Use the fake engine with `delayMs: 5`. `s` as in Task 3, streamed as
  4-scalar tokens.
  - `repeatingReplyIsCutAndPauses`: one reply `"Intro. "` + `s` × 8.
    - It pauses with the assistant text `"Intro. " + s + s` and the last notice `The model is repeating itself.`.
    - There is no `Stopped.` notice and one generate is recorded.
  - `continueIsPrimed`: replies `[repeat]`, `[s × 3 + "Done."]`. Continue gives a second pause, so two notices.
  - `steerStartsTheTextFresh`: the same replies, with a submit while paused instead of Continue. The second generate
    ends normally with `"Done."`.
  - `callsInACutGenerateNeverRun`: one reply with a stub call and then `s` × 6. Stub calls == 0 and the record is
    `.notRun`.
  - `longTableReplyIsNotCut`: Task 3's markdown table as one reply ends normally, with no notice.
  - `repeatInThinkingPauses`: `<think>` + `s` × 6 with `opensThinking` pauses with a thinking block of `s + s`.
- [ ] **Step 2: Run** `--filter RepeatingTextTurnTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "RepeatingTextTurnTests|LoopGuardTurnTests|SteerTests|ChatSessionTests|NoContentSteeringTests"`.
  Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: repeating text pauses the reply`.

### Task 6: The Mac window — Continue and Stop under the notice

**Files:**
- Modify:
  - `Sources/BismuthKit/Chat/TranscriptRows.swift`: `case loopPause(noticeID: String)`, id `"loop-pause-\(noticeID)"`,
    and `rows(_:cache:rerunAfter:pauseAfter: String? = nil)`, which emits the row right after that notice's block.
  - `Sources/BismuthKit/Chat/ChatBlockViews.swift`: `LoopPauseRow`.
  - `Sources/BismuthKit/Chat/ChatView.swift`: `TranscriptView` reads `host.pausedNoticeID` once, beside
    `host.isGenerating`.
- Test: `Tests/BismuthKitTests/LoopPauseViewTests.swift`, and extend `Tests/BismuthKitTests/ComposerKeystrokeCostTests.swift`

**Interfaces — Consumes:** `ChatHost.pausedNoticeID`, `continueReply()` (Task 4). **Produces:**
```swift
struct LoopPauseRow: Component, @MainActor Equatable {
    let noticeID: String
    let onContinue: () -> Void     // host.continueReply()
    let onStop: () -> Void         // host.stop()
    // == : noticeID
}
```
Layout: R12, with the row padded like `RerunRow`.

- [ ] **Step 1: Write failing tests:**
  - `buttonsSitUnderTheNotice`: `loop-continue` minY ≥ `block-<pausedNoticeID>` maxY, and `loop-stop` is to its right.
  - `clickingContinueResumes`: after the click the reply ends and `loop-pause` is gone.
  - `clickingStopStops`: the last notice is `Stopped.` and there are no buttons.
  - `oldPauseNoticeHasNoButtons`: after Continue the notice stays and `loop-continue` is absent.
  - **Review Focus 3:** `enterWhilePausedSteers`: typing `try again` into `composer` and pressing Return gives a
    steered user block after the notice, and the reply runs on.
  - Keystroke cost: `typingWhilePausedStaysInBudget`: paused, the first and later keys are ≤ 47.
- [ ] **Step 2: Run** `--filter "LoopPauseViewTests|ComposerKeystrokeCostTests"`. Expect failures.
- [ ] **Step 3: Implement.** Any MetalUI gap is reported to the MetalUI session, not worked around. Stop and say so in
  the report.
- [ ] **Step 4: Run** `--filter "LoopPauseViewTests|ComposerKeystrokeCostTests|ChatViewTests|ComposerQueueTests|StatusLineViewTests"`.
  Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: Continue and Stop in the window`.

### Task 7: Control server — the pause on the wire

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift`:
  - `flags(of:)` adds `pausedNoticeID: session.pausedNoticeID`;
  - `arm()` reads `pausedNoticeID` of each phone feed's session and of the current session;
  - `chatRows`: a paused chat is `.awaitingApproval`;
  - `handle` gets a `case .continueReply` (R13).
- Test: `Tests/BismuthKitTests/ControlLoopTests.swift`, and a case in `Tests/BismuthKitTests/TerminalEndToEndTests.swift`

**Interfaces — Consumes:** Task 1 and Task 4.

Behaviour of `.continueReply`:
- No chat gives `.refused("No chat is open.")`.
- A chat that isn't paused gives `.line("Nothing to continue.")`.
- Otherwise `session.continueReply()` and `.ok`.

- [ ] **Step 1: Write failing tests:**
  - `pauseFlagsReachFollowers`: a following terminal client gets `flagsChanged` with `pausedNoticeID` equal to the
    notice's id, then nil after Continue.
  - `continueRequestResumes`.
  - `continueWhenNotPausedSaysSo`.
  - `phoneContinueResumesItsOwnChat`: the phone feed path.
  - `pausedChatListsAsAwaitingApproval`.
  - **Review Focus 3:** `messageWhilePausedSteers`: a v3 client `send` gives `.queued`, then a steered user block.
  - End to end: `continueFromTheTerminal`: a real terminal session on the server; the reply pauses, the prompt shows,
    `/continue` runs, and the reply ends.
- [ ] **Step 2: Run** `--filter ControlLoopTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ControlLoopTests|ControlServerTests|ControlStatusTests|ControlQueueTests|ControlActionTests|PhoneControlTests|TerminalEndToEndTests"`.
  Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: the pause reaches the phone and the terminal`.

### Task 8: Terminal — `/continue`

**Files:**
- Modify:
  - `Sources/BismuthTerminal/LocalCommands.swift`: `case continueReply`, `"/continue"`, and the catalog entry `help:
    "resume a reply paused for repeating itself"`.
  - `Sources/BismuthTerminal/TerminalSession+Input.swift`: R14.
  - `Sources/BismuthTerminal/TerminalSession+Output.swift`: `refreshPrompt` also shows while `flags.pausedNoticeID != nil`.
  - `Sources/BismuthTerminal/TerminalSession.swift`: `waitForIdle` returns when paused, and `leave` exits 1 then.
- Test: `Tests/BismuthTerminalTests/CommandTests.swift`, `Tests/BismuthTerminalTests/SessionTests.swift`

**Interfaces — Consumes:** Task 1 only.

- [ ] **Step 1: Write failing tests:**
  - `parsesContinue`: `/continue` → `.continueReply`; `/continued` stays a message.
  - `helpListsContinue`.
  - `continueSendsTheRequestWhenPaused`: flags with `pausedNoticeID`, then `/continue` sends `.continueReply`.
  - `promptShowsWhilePaused`.
  - `interruptStillStopsWhilePaused`.
  - **Review Focus 5:** `continueWhenNotPausedSendsNothing`: it prints `Nothing to continue.` and no request goes out.
  - **Review Focus 5:** `oneShotRunExitsWhenPaused`: exit code 1, with the notice printed.
- [ ] **Step 2: Run** `--filter "CommandTests|SessionTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "CommandTests|SessionTests|RenderTests|QueueCommandTests|StatusLineTests"`. Expect PASS.
- [ ] **Step 5: Commit** `Loop guard: /continue in the terminal`.

### Task 9: iPhone app (repo BismuthMobile)

**Files:**
- Modify:
  - `BismuthMobileKit/Sources/BismuthMobileKit/Model/ChatModel.swift`;
  - `App/MessageViews.swift`: the `.notice` case of `BlockView` shows the buttons, reaching `app.chat` as
    `ToolCardView` does.
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/LoopPauseModelTests.swift`

**Interfaces — Consumes:** Task 1 only.
```swift
// ChatModel
public var pausedNoticeID: String? { flags.pausedNoticeID }
public func continueReply() async      // command(.continueReply)
```
Layout: R15. `Continue` calls `chat.continueReply()` and `Stop` calls `chat.stop()`.

- [ ] **Step 1: Write failing tests:**
  - `pausedNoticeComesFromFlags`: `flagsChanged` with `"n7"` gives `pausedNoticeID == "n7"`; then nil.
  - `continueSendsTheRequest`: FakeMac records `.continueReply`.
  - `switchingChatClearsThePause`.
  - **Review Focus 5:** `olderMacNeverPauses`: FakeMac flags without the key give nil.
- [ ] **Step 2: Run** `swift test --package-path BismuthMobileKit` with `BISMUTH_WIRE_PATH` set. Expect failures.
- [ ] **Step 3: Implement** the kit, then the view. Build the app as the README says (simulator build).
- [ ] **Step 4: Run** the kit tests and the app build. Expect PASS.
- [ ] **Step 5: Commit** (BismuthMobile repo) `Loop guard: Continue and Stop on the phone`.

---

## Order

1. Tasks 1, 2 and 3 in parallel. Tasks 8 and 9 can start once Task 1 is in, since they need only the wire.
2. Task 4, after Task 2.
3. Tasks 5, 6 and 7 in parallel: Task 5 needs Tasks 3 and 4, Task 6 needs Task 4, and Task 7 needs Tasks 1 and 4.
4. The whole-branch review and the full suite. The suite catches any remaining test that repeats one identical call
   (R16).
5. A hands-on pass on the Mac with a temp data dir, a small model and a prompt that makes it re-read a file: note,
   skip, pause, Continue, Stop, typing while paused. Then the same on the phone and in `bismuth-cli`.
6. Merge, and publish on the user's yes.

## Questions the spec leaves open (planned as below until the user says otherwise)

- **Q1 Push.** A pause sends no push, so a phone in the background isn't told. The spec is silent; an "approval"-like
  push is one line in `pauseForLoop` if wanted.
- **Q2 Copy not in the spec:**
  - `Nothing to continue.` (terminal, and the Mac's answer);
  - the terminal `/help` line `resume a reply paused for repeating itself`.

  The terminal prints only the notice, with no hint line under it.
- **Q3 Refinements of the starting values** (the spec allows them):
  - a stretch must be 20 to 512 scalars, so longer repeated paragraphs are not caught;
  - a stretch's own smallest period must be at least 20;
  - the stretch, or the token, must hold a letter.

  Together these keep tables, rules, code indents and numbers out.

## Controller rulings on the planner's open questions (2026-12-18)

1. No push notification on a pause: approval waits don't send one either; both can get one together later.
2. Copy `Nothing to continue.` and the `/help` line as planned; the terminal prints only the notice.
3. Text the terminal already printed stays; only its copy of the chat updates (as planned).
4. The threshold refinements (512-character cap, a stretch whose own unit is under 20 characters doesn't count, a letter
   is required) stand: they are what keep tables, rules, indents and numbers from firing.
