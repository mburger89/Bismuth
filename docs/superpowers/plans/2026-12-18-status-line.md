# Status Line Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One dim line under the prompt — model, context bar and percent, reply speed — in the Mac window, on the iPhone,
and printed after each reply in `bismuth-cli`.

**Architecture:** The Mac's `ChatSession` measures two numbers after every chat generate (the context percent from the
engine's prompt count, the reply's token-weighted speed) and keeps them as observed values that change only when the shown
number changes. A shared `ChatStatus` value in BismuthWire formats the line (bar, levels, separators) for all three
places. The control server adds the numbers and the model name to `RemoteFlags` as optional fields, so the phone and the
terminal get them through the existing `flagsChanged` event.

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, BismuthWire package (shared with the phone), SwiftUI (phone,
repo `~/Developer/BismuthMobile`).

**Spec:** `docs/superpowers/specs/2026-12-18-status-line-design.md` (approved 2026-12-18).

## Global Constraints

- No text added to the model's prompt. `NoContentSteeringTests` must pass unchanged (no allowlist edits).
- `ComposerKeystrokeCostTests` budget 47 element requests per keystroke holds, with the status line showing a model,
  a context figure and a speed.
- The line redraws only when a shown value changes: the observed numbers are whole numbers, set only when they differ,
  and only after a generate finishes (never per streamed token).
- `RemoteProtocol.version` stays `3`; `RemoteProtocol.phoneVersions` stays `2...3` (see R3).
- Copy, verbatim: `Ctx`, `%`, `tok/s`, separator `" · "` (U+00B7 with a space each side), bar cells `▇` (U+2587) and
  `░` (U+2591), seven cells. With no model: `Choose a model` (the title bar's existing words).
  Accessibility label of the context item: `Context 42%` (the number varies).
- Thresholds: amber from 70%, red from 85% (`ChatStatus.amberFrom = 70`, `ChatStatus.redFrom = 85`).
- Tests never touch the real engine, home folder, Keychain or zsh: fake engine as `ChatSessionTests` /
  `CompactionProgressTests` do, temp dirs, `MemorySecretStore`, `ScriptedPtySpawner`.
- Builds and tests through the lock, with ≥ 6 GB free: `lockf -k <shared build lock> swift test -j 4 --filter <X>`.
- Worktrees: `~/Developer/worktrees/bismuth/status-<n>`; the phone in `~/Developer/worktrees/bismuthmobile/status-6`
  with `BISMUTH_WIRE_PATH` pointing at the feature branch's `Packages/BismuthWire`.
- Feature branch `feat/status-line` from master `ddd6d8e`; phone branch `feat/status-line` in BismuthMobile.
- No bare `git stash`; never commit `.superpowers/`; MetalUI gaps go to the MetalUI session, not worked around.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 No chat folder item.** The spec shows a folder "only when the chat works in a folder". Bismuth has no
  user-chosen chat folder: each chat's tools work in the app-made `Work/<chatID>` folder inside Bismuth's data
  directory, and the readable/writable folders (`Scopes`) are app-wide permission settings, not per chat. So the item
  is left out; with no folder, the model name is the only part that shortens.
- **R2 Red at 85% is always before compaction.** Auto-compaction starts when the next prompt's estimate (the engine's
  last prompt count plus new messages plus a reply reserve of `min(2048, contextLength / 8)`) exceeds the window
  (`PromptEstimate.needsCompaction`). Measured as the last prompt's share of the window, that is 87.5% for windows up to
  16k tokens, 93.75% at 32k and about 98% at 128k. The spec's fixed 70/85 stay: red always lights before compaction
  starts, as "compaction is next".
- **R3 Wire: optional fields, no version bump.** `RemoteFlags` gains `modelName`, `contextPercent` and
  `tokensPerSecond`, all optional. Older phones ignore unknown keys (synthesized `Decodable`); newer clients decode them
  as nil from an older Mac. The fields go to every follower; only phone builds with this change show them.
- **R4 Speed is per reply, token-weighted.** A reply can be several generates (tool steps). Speed = total generated
  tokens ÷ total decode time (`generatedTokens / tokensPerSecond` per generate) over the reply's generates. It resets
  when a run starts, but the shown value stays until the new run's first generate finishes.
- **R5 Context figure lifetime.** Set after each chat-step generate that reports `promptTokens > 0`, against
  `app.imageContextLength` (the length compaction measures against). Hidden (nil) after a compaction finishes, until
  the next generate. Not saved: a chat opened from disk shows only the model until its first generate this session.
- **R6 Model item.** The chosen model's `displayName` (`app.currentModel`, the title bar's name). Clicking it does what
  the title bar's button does on open: `app.pickerOpen = true` and a model refresh; the popover hangs from the title bar.
- **R7 Terminal.** Prints the line once when a reply ends (`flagsChanged` from generating to not), only when a context
  figure or a speed is known. Whole line dim; the context part also yellow (amber) or red. When the queue starts the
  next reply in the same turn, the terminal may see no end between them and print one line after the last.
- **R8 Phone.** The line shows whenever a model name is known; on an older Mac it shows just the model.

## Review Focus

1. No model chosen, or a context length of 0 → no `0%`, no division by zero; the line shows `Choose a model` only.
   *Tests in Task 2 and Task 3.*
2. A generate that reports no prompt count or no rate (`contextFull`, cancelled before the prompt ran, `tokensPerSecond`
   0/NaN/∞) → the previous figures stay; never `0%` or a nonsense speed. *Tests in Task 2.*
3. A compaction just finished → the old red figure does not linger; the context item is hidden until the next
   generate. *Test in Task 2.*
4. A narrow window or terminal and a long model name → the model name truncates; context and speed stay whole on one
   line. *Tests in Task 3 and Task 5.*
5. Mixed versions → an older phone decodes flags carrying the new keys; a new phone or terminal reading an older Mac's
   flags gets nil and shows only what it has (the terminal prints nothing extra). *Tests in Task 1, Task 5, Task 6.*

---

### Task 1: Wire — `ChatStatus` and the new flag fields

**Files:**
- Create: `Packages/BismuthWire/Sources/BismuthWire/ChatStatus.swift`
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift` (`RemoteFlags`)
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/StatusLineWireTests.swift`

**Interfaces — Produces:**
```swift
public enum ContextLevel: String, Sendable, Equatable { case normal, amber, red }
public struct ChatStatus: Equatable, Sendable {
    public var modelName: String?
    public var contextPercent: Int?      // 0...100
    public var tokensPerSecond: Int?
    public init(modelName: String? = nil, contextPercent: Int? = nil, tokensPerSecond: Int? = nil)
    public init(flags: RemoteFlags, fallbackModelName: String?)   // modelName = flags.modelName ?? fallbackModelName
    public static let amberFrom = 70, redFrom = 85, barCells = 7
    public static let separator = " \u{00B7} "
    public static func level(percent: Int) -> ContextLevel
    public static func bar(percent: Int) -> String   // filled = round(clamp(p, 0...100) * 7 / 100) "▇", rest "░"
    public var contextLevel: ContextLevel?           // nil when contextPercent is nil
    public var contextText: String?                  // "Ctx ▇▇▇░░░░ 42%"
    public var speedText: String?                    // "38 tok/s"
    public var isMeasured: Bool                      // contextPercent != nil || tokensPerSecond != nil
    public func line(modelText: String?) -> String   // the non-nil of modelText, contextText, speedText joined by separator
}
// RemoteFlags, new optional fields (init parameters defaulting to nil):
public var modelName: String?
public var contextPercent: Int?
public var tokensPerSecond: Int?
```

- [ ] **Step 1: Write failing tests:** `barAt42IsThreeOfSeven` (`bar(percent: 42) == "▇▇▇░░░░"`), `barClamps`
  (`bar(percent: -5) == "░░░░░░░"`, `bar(percent: 140) == "▇▇▇▇▇▇▇"`), `levelThresholds` (69 → `.normal`, 70 → `.amber`,
  84 → `.amber`, 85 → `.red`), `fullLine` (`ChatStatus(modelName: "Qwen3.6 35B-A3B", contextPercent: 42, tokensPerSecond: 38)
  .line(modelText: "Qwen3.6 35B-A3B") == "Qwen3.6 35B-A3B · Ctx ▇▇▇░░░░ 42% · 38 tok/s"`), `lineSkipsUnknownParts`
  (no context: `"M · 38 tok/s"`; nothing measured: `"M"`; `isMeasured == false`), `flagsFallBackToSnapshotName`
  (`ChatStatus(flags: RemoteFlags(), fallbackModelName: "A").modelName == "A"`; with `flags.modelName = "B"` → `"B"`),
  `flagsWithStatusRoundTrip`, **Review Focus 5:** `flagsWithoutStatusDecodeAsNil` (the JSON
  `{"generating":false,"stopping":false,"compacting":false,"thinking":false}` → all three nil) and
  `flagsWithUnknownKeysStillDecode` (that JSON plus `"futureField":1` decodes).
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire` (through the lock) — expect compile failures.
- [ ] **Step 3: Implement** the types and fields above.
- [ ] **Step 4: Run** the wire tests, then `swift build` of the Mac package (through the lock) — PASS / builds.
- [ ] **Step 5: Commit** `Status line: ChatStatus and flag fields`.

### Task 2: The session measures context and speed

**Files:**
- Create: `Sources/BismuthCore/Chat/ReplyMeter.swift`
- Modify: `Sources/BismuthKit/App/ChatSession.swift` (observed values, `startRun`, after `noteBaseline` in the step),
  `Sources/BismuthKit/App/ChatSession+Compaction.swift` (`compactNow` returning `.done`),
  `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatHost` requirements and defaults),
  `Sources/BismuthFakeEngine/main.swift` (script keys)
- Test: `Tests/BismuthCoreTests/ReplyMeterTests.swift`, `Tests/BismuthKitTests/ChatStatusTests.swift`

**Interfaces — Consumes:** Task 1 (`ChatStatus`). **Produces:**
```swift
// BismuthCore
public struct ReplyMeter: Equatable, Sendable {
    public init()
    public mutating func add(_ result: GenerateResult)   // ignores generatedTokens <= 0 and tokensPerSecond not finite or <= 0
    public var tokensPerSecond: Int?                    // rounded total tokens / total seconds; nil before any add
    public static func contextPercent(promptTokens: Int, contextLength: Int) -> Int?
        // nil when either <= 0; else promptTokens * 100 / contextLength rounded down, clamped to 0...100
}
// ChatSession (observed; set only when the new value differs)
public internal(set) var contextPercent: Int?
public internal(set) var replySpeed: Int?
@ObservationIgnored var replyMeter: ReplyMeter
// ChatHost requirements, with defaults ChatStatus() and a no-op
var status: ChatStatus { get }       // ChatSession: (app?.currentModel?.displayName, contextPercent, replySpeed)
func openModelPicker()               // ChatSession: app.pickerOpen = true; Task { await app.refreshModels() }
// Fake engine script keys, indexed by chat generate call, the last value repeating:
// "reportPromptTokens": [Int], "reportTokensPerSecond": [Double]   (override the result's fields; summaries untouched)
```
Behaviour: `startRun` resets `replyMeter` (not `replySpeed`). Right after `noteBaseline(...)` in the step, a
`noteStatus(result)` sets `contextPercent` from `ReplyMeter.contextPercent(promptTokens:contextLength: app.imageContextLength)`
when non-nil, then `replyMeter.add(result)` and `replySpeed = replyMeter.tokensPerSecond` when non-nil. Summary
generates never feed it. A finished compaction sets `contextPercent = nil`.

- [ ] **Step 1: Write failing tests.**
  Meter: `speedIsTokenWeighted` (100 tokens at 50 t/s + 10 at 10 t/s → `37`), `speedNilBeforeAnyGenerate`,
  `contextPercentRoundsDown` (4_250 / 10_000 → 42; 8_499 / 10_000 → 84), `contextPercentClampsAt100`
  (12_000 / 10_000 → 100), **Review Focus 1:** `contextPercentNilWithoutWindow` (context 0 → nil; prompt 0 → nil),
  **Review Focus 2:** `speedIgnoresEmptyAndNonFiniteRates` (0 tokens; `.nan`; `.infinity`; 0 t/s → still nil / unchanged).
  Session (fake engine, model context length 10_000 via `modelSettings`/`updateSettings` as `CompactionProgressTests`
  does): `figuresAfterReply` (`reportPromptTokens: [4250]`, `reportTokensPerSecond: [38]` → `contextPercent == 42`,
  `replySpeed == 38`), `nextReplyReplacesSpeed` (`[38, 20]`; after reply 2 `replySpeed == 20`; while reply 2 streams
  it is still 38), `equalFiguresDoNotNotify` (two replies with the same figures → each property's observation fires once),
  `statusCarriesChosenModelName`, `openModelPickerOpensPicker` (`app.pickerOpen == true`), `reopenedChatHasNoFigures`
  (session from a `ChatRecord` → both nil), `eachChatKeepsItsOwnFigures`,
  **Review Focus 2:** `generateWithoutPromptCountKeepsPercent` (`reportPromptTokens: [4250, 0]` → still 42 after reply 2),
  **Review Focus 3:** `compactionHidesPercentUntilNextGenerate` (`/compact` after a reply → nil once it finishes; the
  next reply sets it).
- [ ] **Step 2: Run** `--filter "ReplyMeterTests|ChatStatusTests"` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ReplyMeterTests|ChatStatusTests|ChatSessionTests|CompactionTurnTests|CompactionProgressTests|NoContentSteeringTests"` — PASS.
- [ ] **Step 5: Commit** `Status line: measure context use and reply speed`.

### Task 3: The Mac window — the line under the prompt box

**Files:**
- Create: `Sources/BismuthKit/Chat/StatusLine.swift`
- Modify: `Sources/BismuthKit/Chat/ComposerView.swift`, `Sources/BismuthKit/Support/Theme.swift` (`WarningInk`)
- Test: `Tests/BismuthKitTests/StatusLineViewTests.swift`, extend `Tests/BismuthKitTests/ComposerKeystrokeCostTests.swift`

**Interfaces — Consumes:** `ChatHost.status`, `openModelPicker()` (Task 2); `ChatStatus` (Task 1). **Produces:**
```swift
struct WarningInk: ThemeColorKey   // light 0x9A6700, dark 0xE3B341; Color.warningInk
struct StatusLine<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host; let status: ChatStatus; let style: AppearanceStyle
    static func ink(_ level: ContextLevel) -> Color   // .normal → .mutedInk, .amber → .warningInk, .red → .errorInk
    // == : host identity, status, style
}
```
Behaviour: the composer reads `host.status` once (like `host.queue.items`) and draws
`StatusLine(...).equatable()` directly below the prompt-box row, above the Thinking toggle. One row, size 12, `.mutedInk`:
the model as a plain button (`modelName ?? "Choose a model"`, `lineLimit(1)`, layout priority 0) calling
`host.openModelPicker()`; then, when known, separator + context (`Ctx ` muted, bar and `42%` in `ink(level)`), then
separator + speed text (both layout priority 1, so the model name truncates first). Accessibility ids: `status-line`,
`status-model`, `status-context` (label `Context 42%`), `status-speed`.

- [ ] **Step 1: Write failing tests:** `lineSitsUnderPromptBox` (`status-line` frame minY ≥ `composer-box` frame maxY,
  and above `thinking-toggle`), `beforeAnyReplyOnlyModelShows` (`status-context`, `status-speed` absent),
  `afterReplyShowsContextAndSpeed` (labels `Context 42%` and `38 tok/s`, script as Task 2), `clickingModelOpensPicker`,
  `inkPerLevel` (the three mappings above), **Review Focus 1:** `noModelShowsChooseAModel`,
  **Review Focus 4:** `narrowWindowTruncatesModelFirst` (window 480 wide, a 60-character model name: `status-speed` and
  `status-context` frames end inside the window and keep their full width; `status-model` is narrower than when the
  window is 1100 wide); keystroke cost: `typingWithStatusLineStaysInBudget` (after a reply with both figures shown,
  first and later keys ≤ 47).
- [ ] **Step 2: Run** `--filter "StatusLineViewTests|ComposerKeystrokeCostTests"` — fail.
- [ ] **Step 3: Implement.** Any MetalUI gap (truncation priority, button label truncation) → report it; do not work
  around; stop and say so in the report.
- [ ] **Step 4: Run** `--filter "StatusLineViewTests|ComposerKeystrokeCostTests|ComposerQueueTests|ComposerImageTests|ChatViewTests|TitleIslandTests"` — PASS.
- [ ] **Step 5: Commit** `Status line: under the prompt box`.

### Task 4: Control server — the figures in the flags

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift` (`flags(of:)`, `arm()`)
- Test: `Tests/BismuthKitTests/ControlStatusTests.swift`

**Interfaces — Consumes:** Task 1 fields; Task 2 `contextPercent`, `replySpeed`.

Behaviour: `flags(of:)` fills `modelName: app.currentModel?.displayName`, `contextPercent: session.contextPercent`,
`tokensPerSecond: session.replySpeed`. `arm()` also reads `contextPercent` and `replySpeed` of each phone feed's session
and of the current session, and `app.currentModel`, so a change (or a model switch) sends `flagsChanged` through the
existing comparisons.

- [ ] **Step 1: Write failing tests:** `snapshotFlagsCarryStatus` (after a reply, attach → flags carry 42, 38 and the
  chosen model's name), `replyEndFlagsCarryFigures` (a following terminal client: the `flagsChanged` with
  `generating == false` has the reply's figures), `phoneFollowerGetsStatus` (phone feed path), `modelSwitchSendsFlags`
  (choose another model → `flagsChanged` with the new `modelName`).
- [ ] **Step 2: Run** `--filter ControlStatusTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ControlStatusTests|ControlServerTests|PhoneControlTests|ControlQueueTests|ControlActionTests"` — PASS.
- [ ] **Step 5: Commit** `Status line: figures in the chat flags`.

### Task 5: Terminal — the line after each reply

**Files:**
- Modify: `Sources/BismuthTerminal/TerminalSession.swift` (keep the snapshot's `modelName`),
  `Sources/BismuthTerminal/TerminalSession+Output.swift` (`show(_:)`, the `.flagsChanged` case)
- Test: `Tests/BismuthTerminalTests/StatusLineTests.swift`

**Interfaces — Consumes:** Task 1 only. **Produces:** `func statusLine() -> String?` on `TerminalSession` — nil when
`ChatStatus(flags:fallbackModelName:)` is not measured.

Behaviour: in `.flagsChanged`, when `wasGenerating && !new.generating`, after `finishLine()`, print `statusLine()` when
non-nil. The model text is `Wrap.truncated(name, to: max(4, width() - displayWidth(rest)))` where `rest` is the
separator plus the context and speed parts; the whole line `.dim`, the context part `.dim` plus `.yellow` (amber) or
`.red` (red). Existing tests that emit `.flagsChanged(RemoteFlags())` print nothing new.

- [ ] **Step 1: Write failing tests** (colour off unless said): `printsLineAfterReply` (snapshot model
  `"Qwen3.6 35B-A3B"`, generating; then flags with 42 and 38 → output line `Qwen3.6 35B-A3B · Ctx ▇▇▇░░░░ 42% · 38 tok/s`),
  `flagsModelNameWins`, `noLineWhenNotEndingAReply`, `contextColouredByLevel` (colour on, 90% → the context part starts
  `"\u{1B}[2;31m"`), **Review Focus 4:** `narrowTerminalTruncatesModel` (width 30 → display width ≤ 30, ends `38 tok/s`,
  model part ends `…`), **Review Focus 5:** `noLineWithoutFigures` (`RemoteFlags()` after a reply → no new output).
- [ ] **Step 2: Run** `--filter StatusLineTests` — fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "StatusLineTests|SessionTests|RenderTests|QueueCommandTests|TerminalEndToEndTests"` — PASS.
- [ ] **Step 5: Commit** `Status line: printed after each reply in the terminal`.

### Task 6: iPhone app (repo `~/Developer/BismuthMobile`)

**Files:**
- Modify: `BismuthMobileKit/Sources/BismuthMobileKit/Model/ChatModel.swift`, `App/ComposerView.swift`, `App/ChatView.swift`
- Create: `App/StatusLineView.swift`
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/StatusModelTests.swift`

**Interfaces — Consumes:** Task 1 only.
```swift
// ChatModel
public var status: ChatStatus        // ChatStatus(flags: flags, fallbackModelName: modelName)
// on .flagsChanged: when new.modelName != nil, modelName = new.modelName (the subtitle follows a switch on the Mac)
// ComposerView gains: let onModelTap: () -> Void   (ChatView passes { app.showModels = true })
```
Behaviour: `StatusLineView(status:onModelTap:)` directly under the composer's text-field row, shown when
`status.modelName != nil`: caption, `.secondary`, one line; model as a plain button (truncates first, lower layout
priority), then separator + context (bar and percent `.orange` from 70, `.red` from 85) and separator + speed when known.
Accessibility: context element label `Context 42%`.

- [ ] **Step 1: Write failing tests:** `statusComesFromFlags` (snapshot, then `flagsChanged` with `"M"`, 42, 38 →
  `status == ChatStatus(modelName: "M", contextPercent: 42, tokensPerSecond: 38)`), `snapshotNameIsTheFallback`,
  `flagsModelNameUpdatesModelName`, **Review Focus 5:** `olderMacShowsOnlyModel` (FakeMac sends flags without the new
  keys → `status.isMeasured == false`, `status.modelName` from the snapshot).
- [ ] **Step 2: Run** `swift test --package-path BismuthMobileKit` with `BISMUTH_WIRE_PATH` set — fail.
- [ ] **Step 3: Implement** kit, then the view; build the app the way the README says (simulator build).
- [ ] **Step 4: Run** the kit tests and the app build — PASS.
- [ ] **Step 5: Commit** (BismuthMobile repo) `Status line: under the prompt`.

---

## Order

Task 1 → Tasks 2, 5 and 6 in parallel (5 and 6 need only the wire) → Tasks 3 and 4 in parallel (both need Task 2).
Then the whole-branch review, the full suite, a hands-on pass on the Mac (temp data dir: line under the box, amber/red on
a small context length, model click, narrow window) plus the phone and `bismuth-cli`, merge, publish on the user's yes.
