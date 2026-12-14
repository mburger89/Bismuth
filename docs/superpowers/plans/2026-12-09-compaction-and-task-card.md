# Compaction, Task Card and Slash Commands Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A long tool run compacts itself between steps and keeps going. A per-chat task card, which the app and the
model keep and which is pinned in every prompt, means the model never loses the goal, the plan or what it has
already done. Slash commands (`/compact`, `/new`, `/model`, `/task`, `/clear-task`) run in the app.

**Architecture:**
- **Engine.** `chat.generate` takes an optional trailing task card. The engine renders it as the last message and
  places the hybrid-model checkpoint before it, so a changing card does not break prefix reuse.
- **Core.** It holds the card's data model, renderer, history and the `task_update` tool. It also holds the compaction
  planner (which blocks are covered, the kept request, the tail with clipped results), the new `compaction` block and
  its place in `wireMessages`, the summary request, the prompt estimate and the `recall` search.
- **App.** It runs compaction between steps (a side generation on the same model), offers the two chat tools,
  makes the step limit a setting, and adds the card strip and panel, the compaction divider and the slash commands.

**Tech Stack:**
- Swift 6 and SwiftPM, with MetalUI (`../MetalUI`).
- llama.cpp b13046 XCFramework, unchanged.
- Swift Testing. Live tests are gated by `BISMUTH_LIVE=1`.

**Spec:** `docs/superpowers/specs/2026-12-09-compaction-and-task-card-design.md` (approved 2026-12-09, §8 revised in
e1a37f7). It builds on master 19d7600 (stages 1, 2 and image input).

## Global Constraints

- **Platform:** a macOS 14 floor, Swift 6 language mode, Developer ID with no App Sandbox, and public API only. No new
  package dependencies.
- **Never write into LM Studio's, Ollama's or any other app's model library.** Live tests and benches only read model
  files.
- **MetalUI:** a missing MetalUI feature is forwarded to the MetalUI session, never worked around. Log it in
  `docs/metalui-gaps.md` and report it to the controller. The pieces that depend on MetalUI are:
  - the card panel's editable fields (Task 12): `TextField`, `TextEditor`, commit on Return or focus loss;
  - the command list (Task 14): `suggestionOverlay(isPresented:edge:)` with `onKeyPress` routing ↑ ↓ Return Tab Esc.

  If either hits a gap, only that piece waits. Per the spec's merge section, the stage may merge with a read-only card
  strip, or with commands typed without the list. The missing piece goes in the stage's follow-ups.
- **Light and fast:**
  - Nothing heavy runs on the main thread. That covers the planner, summary chunking, `recall` search and the prompt
    estimate over a long chat: each runs off the main actor on a copy of the blocks.
  - Every perf-sensitive change is measured. Measurements go to `Bench/results/perf-history.jsonl`, tagged
    `run=compaction`, with the load average on each line.
- **Processes and files:** kill only PIDs you started; never `pkill` or `killall`. Before any timing run, check `ps`
  for leftovers of your own by scratchpad path. Delete the temp files, traces and scratch output that tests and
  scripts create.
- **Worktrees:** in `~/Developer/worktrees/bismuth/<task>`. Never use `isolation: "worktree"`.
- **Swiftlint:** `swiftlint lint --quiet | grep -cE "(warning|error):"` must not rise above the baseline of 15.
- **Commits** end with:
  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  ```
- **Chat file:** `ChatRecord.currentVersion` stays 1.
  - The card goes under a top-level key `taskCard`. The compaction block is kind `"compaction"`.
  - Older builds keep both through the existing `extraFields` and `unknownBlocks` paths.
- **Numbers** (`ctx` = the loaded context length; token estimate = `(chars + 3) / 4`, plus 8 per message):
  | What | Value |
  |---|---|
  | Card as sent | `min(1_200, ctx / 10)` tokens |
  | Summary output cap | `min(800, ctx / 10)` tokens |
  | Reply reserve in the estimate | `min(2_048, ctx / 8)` tokens |
  | Kept tail | `ctx / 5` tokens |
  | Older tail results, and tool results in the summary input | 300 tokens (1,200 chars) |
  | Post-compaction target | ≤ 55% of `ctx` |
  | Context hint | ≥ 3 compactions within 10 steps, and a doubled context fits |
  | Step limit | choices 20, 50, 100, 200, No limit; default 50 |
  | Card header margin (engine) | 16 tokens |
  | Earlier goals kept | 3 |
  | Summary chunks per compaction | at most 4 |
- **Exact copy:**
  - Card wrapper, first and last line: `[Task card — kept by Bismuth for this chat. Not a message from the user.]` and
    `[End of task card]`.
  - A user-written field ends with ` (set by the user)`.
  - Summary message: `[Summary of earlier work in this chat and on this request so far — written by the model, not the user.]`,
    then a newline and the summary.
  - Stand-in summary: `Earlier messages are not shown. The task card lists what was done; use recall to look up details.`
  - Clip notice: `[Clipped — recall step N for the full text.]`
  - Loop guard: `This step doesn't fit in the context even after compacting. Raise the context length or start a new chat.`
  - Context hint: `This chat keeps filling the context. <Model> has room for a longer one — raise it in model settings.`
  - Step limit notice: `Stopped after N tool steps. Send a message to let it continue.` "No limit" never shows it.
  - Settings row: `Stop a run after [N] tool steps`, with the menu items `20`, `50`, `100`, `200` and `No limit`.
  - `task_update` result: `Task card updated.`
  - Divider:
    - `Compacted · N earlier steps kept on the task card · Show summary` (`Hide summary` when open).
    - When the summary failed: `Compacted · summary skipped · N earlier steps kept on the task card`.
    - `1 earlier step` when N is 1.
  - Status: `Compacting…`
  - Commands: `Nothing to compact yet.`, and `No model matches “<name>”.`
- **Tests never touch the network.** The fake engine (`BismuthFakeEngine`) drives the app tests.

## Review Focus

1. **A long tool run at 8K that reads page after page.** It compacts every 2–3 steps, never loops, and finishes, with
   the goal and the open plan items on the card after every compaction. Task 11 (`longRunCompactsAndFinishes`).
2. **A request that alone is bigger than the context** (a huge paste), or a newest step that is. The run stops once
   with the loop-guard notice and does not compact again. Task 11 (`oversizedRequestStopsWithNotice`).
3. **Stop pressed while the summary is generating.** No compaction block and no partial text are kept, and the next
   send works normally. Task 11 (`stopDuringCompactionLeavesChat`).
4. **A message that starts with `/` but is not a command**, such as `/Users/max/notes.txt what is this?`, or
   `//compact` meant literally. It is sent to the model as typed (with `//` becoming `/`), and no command runs.
   Task 14 (`pathIsMessage`, `doubleSlashSendsLiteral`).
5. **Editing an early message, or rerunning, in a chat that has compacted.** The later compactions go, the card rolls
   back to its state at that point, and the next send gets the uncompacted history (or compacts again). Tasks 6
   (`truncateRemovesLaterCompactions`) and 10 (`editRollsBackCard`).

---

## Execution shape

- **Groundwork (serial, on `cmp/main` branched from `docs/compaction`):** Task 1.
- Then four tracks run in parallel. Each branches from the groundwork commit, and their files are disjoint:
  - **Track A, engine (worktree `cmp-engine`):** Tasks 2 and 3. Task 3 carries the measurement gate.
  - **Track B1, card (worktree `cmp-card`):** Tasks 4 and 5.
  - **Track B2, compaction core (worktree `cmp-core`):** Tasks 6, 7 and 8.
  - **Track D, step limit (worktree `cmp-steps`):** Task 9.
- **Track C, app (on `cmp/main` after A, B1, B2 and D merge):**
  - Task 10 first.
  - Then Tasks 11, 12, 13 and 14 in parallel, in worktrees `cmp-compact`, `cmp-cardui`, `cmp-divider` and
    `cmp-slash`. Their files are disjoint. Task 10 lands the shared `ChatHost` members, with stubs, before they start.
- **Finishing:** Tasks 15 and 16.
- **If Task 3's gate fails,** stop Track A and report the numbers to the controller. Tracks B and D carry on. The
  controller decides on the spec's fallback position: the card goes right after the summary, done app-side in
  `wireMessages`.

---

### Task 1: Shared types, the chat file and the wire

**Files:**
- Create:
  - `Sources/BismuthCore/TaskCard/TaskCard.swift` (data types only)
  - `Sources/BismuthCore/Compaction/ToolSteps.swift`
- Modify:
  - `Sources/BismuthCore/Chat/ChatBlock.swift`
  - `Sources/BismuthCore/Chat/ChatRecord.swift`
  - `Sources/BismuthCore/Chat/ChatLog.swift` (`wireMessages` skips the new block for now)
  - `Sources/BismuthCore/Engine/EngineWire.swift`
  - `Sources/BismuthCore/Tools/ToolTypes.swift`
  - `Sources/BismuthCore/Permissions/PermissionPolicy.swift`
  - every `switch` over `ChatBlock` (about 14 sites in BismuthKit: rows, views and equatables). The new case
    renders nothing until Task 13.
- Test: `Tests/BismuthCoreTests/Chat/CompactionTypesTests.swift`

**Interfaces:**
- **Produces:**
  - `ChatBlock.compaction(id: String, record: CompactionRecord)` and `StoredBlock.compaction`.
    - The kind is `"compaction"`, its fields go under the existing `"record"` key, and it is added to `knownKinds`.
    - Ids use the prefix `c`, numbered from the log's counter.
  - `public struct CompactionRecord: Codable, Sendable, Equatable`, with these fields:
    - `summary: String`
    - `summarySkipped: Bool`
    - `covered: [BlockRange]`
    - `clipped: [String]`: tool block ids whose result is sent clipped.
    - `coveredSteps: Int`: tool blocks covered, for the divider.
    - `trigger: CompactionTrigger`
    - `hint: String?`
    - `modelName: String`
    - `at: Date`
  - `public struct BlockRange: Codable, Sendable, Equatable { first: String; last: String }`, inclusive.
  - `public enum CompactionTrigger: String, Codable, Sendable { case auto, manual, contextFull }`
  - In `TaskCard.swift`:
    - `public enum CardAuthor: String, Codable, Sendable { case model, user, app }`
    - `public struct CardLine: Codable, Sendable, Equatable { text: String; by: CardAuthor }`
    - `public enum PlanStatus: String, Codable, Sendable { case todo, doing, done }`
    - `public struct PlanItem: Codable, Sendable, Equatable { text: String; status: PlanStatus }`
    - `public struct EarlierGoal: Codable, Sendable, Equatable { text: String; done: Bool }`
    - `public struct TaskCard: Codable, Sendable, Equatable { goal: CardLine?; plan: [PlanItem]; planBy: CardAuthor?; now: CardLine?; next: CardLine?; decisions: [CardLine]; earlier: [EarlierGoal]; updatedAt: Date?; updatedBy: CardAuthor?; var isEmpty: Bool }`
    - `static func budgetTokens(contextLength: Int) -> Int` on `TaskCard`, which is `min(1_200, contextLength / 10)`.
      Tasks 4 and 7 both use it.
    - `public struct TaskCardSnapshot: Codable, Sendable, Equatable { afterBlockID: String?; card: TaskCard }`
    - `public struct TaskCardState: Codable, Sendable, Equatable { current: TaskCard; history: [TaskCardSnapshot] }`.
      Task 5 adds its logic.
    - There are no stored facts: Task 4 derives them from the tool blocks.
  - `ChatRecord.taskCard: TaskCardState?`, under the top-level key `"taskCard"`, added to `knownTopKeys` and omitted
    when nil.
  - `GenerateParams.taskCard: String?`, omitted on the wire when nil.
  - `ToolGroup.chat`. `PermissionPolicy.groupDisabledReason(.chat)` is nil.
  - `ToolBlockRecord.finishedAt: Date?`. Absent decodes as nil.
  - `public enum ToolSteps { static func number(of blockID: String, in blocks: [ChatBlock]) -> Int?; static func block(step: Int, in blocks: [ChatBlock]) -> (id: String, record: ToolBlockRecord)? }`
    - A step number is the 1-based ordinal of the block among tool blocks. Truncation only removes later blocks, so
      numbers never change.
    - Tasks 4, 6 and 8 use it.
  - `PermissionSettings.maxToolSteps: Int`. 0 means no limit, and absent decodes as 50.
    `public static let stepLimitChoices = [20, 50, 100, 200, 0]`.

- [ ] **Step 1: Write the failing tests.**
  - `compactionBlockRoundTrips`: a record with a compaction block holding two ranges, `clipped` and a hint encodes
    and decodes equal. The JSON has `"kind":"compaction"`.
  - `taskCardRoundTrips`: a full card with a user-set goal, 3 plan items, decisions, earlier goals and two history
    snapshots.
  - `fileWithoutTaskCardDecodesNil`: a stage 1 fixture.
  - `unknownTopKeysStillRoundTrip`: the `extraFields` path is unchanged with `taskCard` present.
  - `generateParamsOmitsNilTaskCard`.
  - `permissionsWithoutStepLimitDecode50`.
  - `toolRecordWithoutFinishedAtDecodes`.
  - `chatGroupNeverDisabled`: with network and shell off, `.chat` has no disabled reason.
  - `stepNumbersAreToolOrdinals`: in `u1 a2 k3 k4 a5 k6`, `k6` is step 3, and step 2 is `k4`.
- [ ] **Step 2:** Run `swift test --filter CompactionTypesTests` and see it fail.
- [ ] **Step 3:** Implement. `wireMessages` skips `.compaction` blocks (Task 6 gives them meaning).
- [ ] **Step 4:** Run the full `swift test`. Everything passes, including `DurabilityTests`, and swiftlint stays ≤ 15.
- [ ] **Step 5:** Commit: `feat: compaction block, task card types, trailing card on the wire, step-limit setting key`.

---

## Track A: engine

### Task 2: The card in the prompt, and the per-template role check

**Files:**
- Modify:
  - `Sources/BismuthEngine/PromptBuilder.swift`
  - `Sources/BismuthEngine/EngineServer.swift` (`generate` passes `p.taskCard`)
- Test: `Tests/BismuthEngineTests/CardPromptTests.swift`. It uses the fixtures under `Fixtures/templates/`:
  `nemotron3-nano-4b.jinja` (Nemotron-H), `qwen3.6.jinja` (Qwen3.x) and `qwen2.5-coder.jinja` (Hermes tool format).

**Interfaces:**
- **Consumes:** `GenerateParams.taskCard` (Task 1).
- **Produces:**
  - `enum CardPlacement: Equatable { case ownMessage, appendedToLast }`, settled by `probe()` at load as
    `PromptBuilder.cardPlacement`.
    - The probe renders `[user, assistant with one call, tool, user(card)]`.
    - If Jinja renders it and the output contains the card text after the tool response, the placement is
      `.ownMessage`, with the card as a `user` message.
    - Otherwise it is `.appendedToLast`: the card is appended to the last message's content after `"\n\n"`.
    - The legacy and ChatML paths always use `.ownMessage`.
  - `func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, card: String?) -> (prompt: String, usedFallback: Bool, cardSuffix: String?)`
    - With `card == nil` the result is byte-identical to today's `render`, which stays as a convenience.
    - `cardSuffix` is the prompt from the **last** occurrence of the card's first line to the end. That covers the
      card, its end-of-turn and the generation prompt.
  - The card never carries images. `insertingMarkers` runs on the messages before the card is added.

- [ ] **Step 1: Write the failing tests.**
  - `cardRendersLastAsUserTurn` (parameterised over the 3 fixtures):
    - The placement is `.ownMessage`.
    - The card text appears once, after the tool response.
    - The prompt ends with the template's generation prompt.
  - `prefixStableAcrossSteps` (3 fixtures). This is the property prefix reuse needs:
    - Step N is `msgs + card A`.
    - Step N+1 is `msgs + assistant(call) + tool + card B`, where card B differs from card A only in its `Now:` line.
    - `promptN.dropLast(cardSuffixN.count)` is a prefix of `promptN1`.
  - `consecutiveUserMessagesRender` (3 fixtures): `[system, user(request), user(summary), assistant(call), tool]`
    plus a card renders without falling back.
  - `cardSuffixStartsWithWrapper`: the suffix begins `[Task card — kept by Bismuth`.
  - `appendedWhenTrailingUserThrows`:
    - The template is a small inline one that raises when a `user` message follows a `tool` message.
    - The placement is `.appendedToLast`, and the card sits at the end of the tool message.
  - `noCardMatchesGoldens`: the existing `Fixtures/goldens` prompts are unchanged.
- [ ] **Step 2:** Run `swift test --filter CardPromptTests` and see it fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthEngineTests`. It passes.
- [ ] **Step 5:** Commit: `feat(engine): render the task card as the last message, checked per template`.

### Task 3: Checkpoint before the card, and the measurement gate

**Files:**
- Modify: `Sources/BismuthEngine/LlamaGeneration.swift` (`checkpointPlan`, `run`)
- Create: `Sources/bismuth-bench/StepsBench.swift`, plus a `steps` entry in `Sources/bismuth-bench/main.swift`
- Test:
  - `Tests/BismuthEngineTests/CheckpointPositionTests.swift`
  - `Tests/BismuthEngineTests/LiveCardTests.swift`, gated by `BISMUTH_LIVE=1`

**Interfaces:**
- **Consumes:** `cardSuffix` (Task 2).
- **Produces:**
  - `static func checkpointPlan(items: [PromptItem], reusedItems: Int, microBatch: Int, end: Int? = nil, margin: Int = checkpointMargin, minimum: Int = checkpointMinimum) -> (items: Int, position: Int)?`
    - With `end`, the checkpoint is the last micro-batch boundary, counted from the reused prefix, at or before
      position `end`. No `margin` applies.
    - Without `end`, it is the stage 1 rule.
    - It never falls inside an image, and the minimum is unchanged.
  - `run(prompt:sampling:grammar:vision:imagePaths:cardSuffix: String? = nil, isCancelled:emit:)`
    - Only when `needsCheckpoints` is true, it tokenizes `cardSuffix` with no special tokens added (a new
      `tokenize(_:addSpecial:)`).
    - It sets `end = max(0, positions(items) − suffixTokens − cardHeaderMargin)`, where
      `static let cardHeaderMargin = 16`.
    - Plain-KV models change nothing: they reuse the prefix up to the first difference.
  - `BISMUTH_ENGINE_DEBUG=1` logs `card start <n>, checkpoint <p>`.
  - The bench is `bismuth-bench steps --model <gguf> --context 8192 --steps 6 --card <tokens> --reps 3`.
    - It simulates one tool run: a user request, then per step an assistant call plus a ~600-token tool result.
      With `--card` > 0, a card of that size goes with each step, its `Now:` line changing every step.
    - It prints per-step TTFT and `cachedPromptTokens`.
    - It appends JSON lines (`run=compaction`, metrics `stepTtftMs` and `stepCachedTokens`, tagged `card=<tokens>`).
    - Each rep starts a fresh engine and stops it.

- [ ] **Step 1: Write the failing tests.**
  - `checkpointBeforeCardStart`: 3,000 items, the card at item 2,400, `end` 2,384, micro-batch 256 and nothing reused
    give position 2,304.
  - `checkpointFromReusedPrefixWithCard`: 1,000 reused and `end` 2,384 give 2,280 (1,000 + 5 × 256).
  - `noCardKeepsStage1Rule`: `end: nil` matches the existing expectations.
  - `cardTooEarlyNoCheckpoint`: an `end` below 256 gives nil.
  - `cardCheckpointNeverInsideImage`.
  - `liveCardStepReusesCheckpoint` (Nemotron 4B, 8K):
    - Step 2 is step 1's messages plus a call, a result and a changed card.
    - Step 2's `cachedPromptTokens` ≥ step 1's `promptTokens` − 1,000.
    - Without the change, the same step measured with the card at end−32 would re-decode everything. Record both.
  - `liveNemotronContinuesAfterCard`:
    - The user asks for the number in `notes.txt`, the assistant calls `read_file`, and the tool returns
      `The number is 4417.`. A card with goal, now and next goes with it.
    - The reply contains `4417`, and does not start (case-insensitive) with `got it`, `understood`, `noted` or
      `thanks`.
    - Two attempts. Record which passed.
  - `liveQwen36CardReuse` (optional): the same as the reuse test on Qwen3.6. Skip with a note when less than 26 GB
    is free.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement the engine change and the bench.
- [ ] **Step 4: The gate.** Run the bench on Nemotron 4B at 8K, with `--card 0` and with `--card 600`, 3 reps each,
  at a load under 3.
  - Pass: the median over steps 2–6 of (card TTFT − no-card TTFT) is ≤ +300 ms.
  - Pass: every step from 2 on reports `cachedPromptTokens` ≥ the previous prompt − (card + 272) tokens.
  - Also re-run the stage 1 TTFT bench with no card: it is unchanged (±5%).
  - On a fail, stop and report the numbers to the controller (see Execution shape). Do not build the fallback.
- [ ] **Step 5:** Commit: `feat(engine): checkpoint hybrid models before the task card; bench: per-step TTFT with a card`.
  Delete the scratch output.

---

## Track B1: the card

### Task 4: Card text, facts and the size budget

**Files:**
- Create:
  - `Sources/BismuthCore/TaskCard/TaskCardRenderer.swift`
  - `Sources/BismuthCore/TaskCard/TaskFacts.swift`
- Test: `Tests/BismuthCoreTests/TaskCard/TaskCardRendererTests.swift`

**Interfaces:**
- **Consumes:** the Task 1 types and `ToolBlockRecord`.
- **Produces:**
  - `public struct TaskFact: Sendable, Equatable { step: Int; tool: String; target: String; outcome: FactOutcome; chars: Int?; var line: String }`
    - `public enum FactOutcome: String, Sendable { case ok, error, denied, stopped }`. The mapping from tool status:
      `done` gives ok; `failed` and `blocked` give error; `denied` gives denied; `stopped` and `notRun` give stopped.
      Running and awaiting calls are not facts.
    - `target` is the first argument present out of `path`, `url`, `command` and `query`, else the first string
      argument, capped at 120 characters.
    - `chars` is the result length, for file and page tools only (`read_file`, `list_directory`, and the `web_` tools
      other than `web_search`).
    - `line` is `<tool> <target> — <outcome>`, followed by `, <n> chars` when `chars` is set. Numbers use grouping,
      for example `12,000`.
  - `public enum TaskFacts { static func facts(from blocks: [ChatBlock], covering ranges: [BlockRange]?) -> [TaskFact] }`
    - With nil ranges, every tool block is a fact (the panel uses this). Otherwise only tool blocks inside the
      ranges are.
    - `step` is the block's 1-based ordinal among tool blocks: `ToolSteps.number(of:in:)`, Task 1.
  - `public enum TaskCardRenderer`
    - `static func render(_ card: TaskCard, facts: [TaskFact], contextLength: Int) -> String?`
      - The budget is `TaskCard.budgetTokens(contextLength:)` (Task 1).
      - It returns nil when the card is empty and there are no facts.
      - The sections run in this order: the wrapper, `Goal:`, `Plan:` (items as `[ ]`, `[>]` or `[x]`), `Now:`,
        `Next:`, `Decisions:`, `Done so far (Bismuth's record):`, `Earlier in this chat:`, then the end line.
        Other wording inside is the builder's.
    - **Shrinking, when over budget:**
      1. Older facts collapse into one line, `Earlier steps: <n> files read, <n> pages, <n> searches, <n> commands (<n> failed)`.
         Zero counts are left out. The newest facts stay as full lines, as many as fit.
      2. Done plan items collapse to `(<n> steps done)`.
      3. `Earlier in this chat:` is dropped.
      4. Decisions keep the newest that fit.
    - The goal, open plan items, now and next are never cut. If they alone exceed the budget, the card goes over it.

- [ ] **Step 1: Write the failing tests.**
  - `emptyCardRendersNil`.
  - `wrapperLinesExact`.
  - `userSetFieldsMarked`: a goal by `.user` renders a line ending ` (set by the user)`. A goal by `.model` does not.
  - `shrinkCollapsesOldFactsFirst`:
    - The input is 200 facts, a goal, 3 open items, now, next and 10 decisions, at ctx 8,192.
    - The output is ≤ 819 × 4 chars.
    - It contains the goal, the 3 open items, now, next, all 10 decisions, an `Earlier steps:` line and the newest
      fact's line.
  - `shrinkThenDoneItems`: with 40 done items and 200 facts at ctx 4,096, the output has `(40 steps done)` and the
    open items.
  - `shrinkThenDecisionsKeepNewest`: the newest decision is present and the oldest is not.
  - `neverCutsGoalOpenNowNext`: a 6,000-char goal at ctx 2,048 is still rendered whole.
  - `factsFromToolBlocks`:
    - `read_file` done with a 12,000-char result gives `read_file /x/a.swift — ok, 12,000 chars`.
    - `run_shell` denied gives `run_shell swift test — denied`.
    - Failed gives `error`. Stopped and not run give `stopped`.
  - `factsOnlyFromCoveredRanges`.
  - `renderIsCheap` (gated by `BISMUTH_PERF=1`): 500 facts render in under 1 ms in release.
- [ ] **Step 2:** Run `swift test --filter TaskCardRendererTests` and see it fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. They pass.
- [ ] **Step 5:** Commit: `feat: task card text with app-recorded facts and a shrinking budget`.

### Task 5: `task_update`, card history and rollback

**Files:**
- Create: `Sources/BismuthCore/TaskCard/TaskUpdate.swift`
- Modify: `Sources/BismuthCore/TaskCard/TaskCard.swift` (the `TaskCardState` logic)
- Test: `Tests/BismuthCoreTests/TaskCard/TaskUpdateTests.swift`

**Interfaces:**
- **Produces:**
  - `public enum TaskUpdate`
    - `static let spec: ToolSpec`
      - The name is `task_update`, the group `.chat`, and `isReadOnly` is true.
      - The schema has the optional properties `goal`, `plan` (an array of `{text, status: todo|doing|done}`),
        `now`, `next` and `decision`.
      - The description is the instruction. It says, in substance:
        - at the start of multi-step work, set the goal and the plan;
        - tick steps as they finish, and keep now and next current;
        - record decisions that later steps depend on;
        - when the user starts a different task, send a new goal **with** a new plan;
        - keep goals and plans marked as set by the user unless the user asks for a change;
        - the card is shown to you in every prompt, so there is no need to repeat it.
    - `static func apply(_ arguments: [String: JSONValue], to card: inout TaskCard, at: Date) -> Result<String, TaskUpdateError>`
      - Success returns `Task card updated.`.
      - Changed fields get `by: .model`, and the card's `updatedAt`/`updatedBy` become `at`/`.model`.
  - **Rules:**
    - A goal sent **with** a plan, where the goal differs from the current one, is a new task.
      - The old goal moves to `earlier`, with `done` true when its plan was non-empty and all done. The newest 3 are
        kept.
      - Now, next and decisions are cleared.
    - A goal sent alone is a rewording: the plan stays.
    - `decision` appends a line.
    - **Caps:** goal 300 chars, plan 20 items of 120 chars each, now and next 200 chars, a decision 200 chars, and
      50 stored decisions (the oldest go). Text over a cap is cut with `…`. That is not an error.
  - `public struct TaskUpdateError: Error, Equatable { message: String }`. The messages are:
    - `Error: task_update needs at least one of goal, plan, now, next or decision.`
    - `Error: each plan item needs text and a status of todo, doing or done.`
  - On `TaskCardState`:
    - `mutating func record(_ card: TaskCard, after blockID: String?)`: sets `current`. A snapshot with the same
      anchor as the last one replaces it, so there is at most one per block.
    - `mutating func rollBack(keeping blockIDs: Set<String>)`: drops snapshots whose anchor is non-nil and not
      kept. `current` becomes the last remaining snapshot's card, or an empty card.
    - `mutating func clear(after blockID: String?) -> TaskCardState`: records an empty card and returns the state
      before, which the app keeps for undo.

- [ ] **Step 1: Write the failing tests.**
  - `setsGoalAndPlan`.
  - `ticksPlanItem`.
  - `appendsDecision`.
  - `badStatusIsError`, and `emptyArgumentsIsError`, with their exact messages.
  - `newTaskMovesGoalToEarlier`: after four new tasks, 3 earlier goals remain, newest first, with `done` set right.
  - `rewordingKeepsPlan`.
  - `longFieldsCapped`.
  - `userGoalReplacedBecomesModel`: the goal's `by` is `.model` after the model changes it.
  - `historyOneEntryPerAnchor`.
  - `rollBackToEditPoint`: changes after `k3`, `k5` and `k9`, kept to the ids up to `k5`, leave `current` equal to
    the `k5` snapshot.
  - `rollBackPastFirstIsEmpty`.
  - `clearReturnsPreviousForUndo`.
- [ ] **Step 2:** Run `swift test --filter TaskUpdateTests` and see it fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. They pass.
- [ ] **Step 5:** Commit: `feat: task_update tool, card history and rollback`.

---

## Track B2: compaction core

### Task 6: The compaction planner, and `wireMessages` after a compaction

**Files:**
- Create: `Sources/BismuthCore/Compaction/CompactionPlanner.swift`
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift`: `wireMessages`, `appendCompaction`, `discardReply` and
  `recordImageDelivery`.
- Test:
  - `Tests/BismuthCoreTests/Compaction/CompactionPlannerTests.swift`
  - `Tests/BismuthCoreTests/Chat/ChatLogCompactionTests.swift`

**Interfaces:**
- **Consumes:** `CompactionRecord`, `BlockRange` and `ToolSteps` (Task 1).
- **Produces:**
  - `public struct CompactionPlan: Sendable, Equatable { covered: [BlockRange]; coveredIDs: [String]; requestID: String?; tailIDs: [String]; clipped: [String]; coveredSteps: Int }`
  - `public enum CompactionPlanner`
    - `static func plan(blocks: [ChatBlock], contextLength: Int) -> CompactionPlan?`, which is `nonisolated` and pure.
    - `static func tailBudgetTokens(contextLength: Int) -> Int`, which is `contextLength / 5`.
    - `static func summaryCapTokens(contextLength: Int) -> Int`, which is `min(800, contextLength / 10)`.
    - `static let clippedResultChars = 1_200`
    - `static func clipNotice(step: Int) -> String`
  - **Planner rules:**
    - The request is the last `.user` block, and it is never covered.
    - Blocks after it form *units*. A unit is an assistant or thinking run plus the tool blocks of that reply, so a
      call and its result never split. Notices and `.compaction` blocks belong to no unit.
    - **The tail** is the newest units, newest first, while the running total fits `tailBudgetTokens`.
      - A unit's cost is its messages' tokens (content, plus the call-argument JSON), plus 8 per message.
      - The newest unit counts its result in full. Older ones count their results at 300 tokens plus the clip
        notice.
      - The newest unit is always kept, even when it is over the budget.
      - The tool blocks of tail units other than the newest go in `clipped`, but only when their result is longer
        than 1,200 chars.
    - **When the request is the last sendable block** (compaction at send time), the tail is taken the same way
      from the units just before the request.
    - **Covered** is every sendable block (user, assistant and tool) that is not the request, not in the tail, and
      before the newest unit. It is recorded as contiguous ranges of block ids in order.
    - It returns nil when nothing would be covered.
  - **`wireMessages`** uses the newest `.compaction` block, C:
    - Blocks in C's ranges are skipped, and every `.compaction` block is skipped.
    - The summary message (the exact copy, `role: "user"`) is emitted where C's **last** range ends. Mid-run that
      gives system, request, summary, tail, newer. At send time it gives system, summary, tail, request.
    - Tool results in `C.clipped` are sent as the first 1,200 chars plus `"\n"` plus the clip notice.
    - Covered blocks never send images. The `available` closure passed to `ImagePolicy.imageMessageIndices`, and the
      one `recordImageDelivery` uses, both return false for them.
    - A chat with no compaction block is sent exactly as today.
  - `ChatLog.appendCompaction(_ record: CompactionRecord) -> String` returns the new block id.
  - `ChatLog.discardReply()` removes the blocks of the reply in progress (from `replyStart`) and clears the pending
    calls and the malformed reasons. It is used by the `contextFull` retry.

- [ ] **Step 1: Write the failing tests.**
  - `planCoversBeforeRequestAndMiddleSteps`:
    - The blocks are `u1 a2 k3 u4`, then 10 units of 1,400-token results, at ctx 8,192.
    - `covered` is `[u1…k3]` plus the range from the first unit to the second-newest.
    - The tail is the newest unit, and `clipped` is empty.
  - `planClipsOlderTailResults`: with 2,000-char results (`read_file` with short paths) at ctx 8,192, the tail is 4
    units, and the older 3 of them are clipped.
  - `callAndResultNeverSplit`: a reply with text and 2 calls is either wholly in the tail or wholly covered.
  - `requestNeverCovered`.
  - `nothingToCompactIsNil`: the request plus one unit.
  - `sendTimeTailComesBeforeRequest`.
  - `postCompactionFitsBudgetAt8K`:
    - The fixture has a 1,000-token tool list, a 200-token request, an 800-token summary, an 819-token card and
      1,400-token results.
    - The sum, with the plan's tail, is ≤ 0.55 × 8,192.
  - `wireOrderAfterCompaction`: the roles, and the content of the request, the summary and the tail, are exact.
  - `wireClipsOlderTailResults`: the content is exact, ending `[Clipped — recall step 7 for the full text.]`.
  - `wireUsesNewestCompactionOnly`.
  - `coveredImagesNotSent`: a covered image message carries no `imagePaths`, and the two image slots go to uncovered
    messages.
  - `truncateRemovesLaterCompactions` (Review Focus 5).
  - `discardReplyRemovesPartialReply`.
  - `planRunsOffMainActorTicker`: a `@MainActor` test plans a 2,000-block chat inside `Task.detached`, and a 120 Hz
    ticker never gaps over 8.3 ms.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the full `swift test`. It passes, and the existing `ChatLog` and `ImagePolicy` tests are
  unchanged.
- [ ] **Step 5:** Commit: `feat: plan compactions by range and send the kept request, summary and tail`.

### Task 7: The summary request, and the prompt estimate

**Files:**
- Create:
  - `Sources/BismuthCore/Compaction/SummaryRequest.swift`
  - `Sources/BismuthCore/Compaction/PromptEstimate.swift`
- Test: `Tests/BismuthCoreTests/Compaction/SummaryRequestTests.swift` and `PromptEstimateTests.swift`

**Interfaces:**
- **Consumes:** `CompactionPlan` and `summaryCapTokens` (Task 6), and `ImagePolicy.estimatedTokens`.
- **Produces:**
  - `public enum SummaryRequest`
    - `static func transcriptChunks(blocks: [ChatBlock], coveredIDs: [String], contextLength: Int) -> [String]`
      - The covered blocks are rendered as plain text: `User: …`, `Assistant: …`, and
        `Step N — <tool>(<target>) → <outcome>:` followed by the first 1,200 chars of the result.
      - An image becomes `[Image "<name>": <recognised text, capped at 1,200 chars>]`.
      - The text is split, oldest first, into chunks of at most `chunkBudgetTokens`.
      - When there are more than 4 chunks, the oldest are dropped, so only the newest 4 remain.
    - `static func chunkBudgetTokens(contextLength: Int) -> Int`. It is
      `contextLength − 2 × summaryCap − TaskCard.budgetTokens − 256`, which is 5,517 at 8K.
    - `static func messages(chunk: String, previousSummary: String?, card: String?, hint: String?, capTokens: Int) -> [WireMessage]`
      - The result is a system instruction plus one user message.
      - The instruction, in substance: summarise earlier work so the chat can go on in less space; what the user
        asked for, what was tried and found, what is still open; nothing the task card already lists; plain
        sentences; at most `capTokens × 3 / 4` words.
      - A hint adds `Focus on: <hint>`. The previous summary and the card are given as context.
    - `static func sampling(from: Sampling, contextLength: Int) -> Sampling`: temperature 0.3, and `maxTokens` set
      to the cap.
    - `static func accept(_ raw: String, capTokens: Int) -> String?`
      - It drops thinking through `ThinkingSplitter` and trims.
      - It returns nil when under 20 characters or with no letters.
      - It cuts at `capTokens × 4` chars.
    - `static let standIn`: the exact copy.
  - `public struct PromptBaseline: Sendable, Equatable { promptTokens: Int; blockCount: Int; cardChars: Int; compactionID: String? }`
  - `public enum PromptEstimate`
    - `static func tokens(chars: Int) -> Int`, which is `(chars + 3) / 4`.
    - `static func replyReserve(contextLength: Int) -> Int`
    - `static func estimate(messages: [WireMessage], newMessagesFrom: Int?, baseline: PromptBaseline?, toolsChars: Int, card: String?, compactionID: String?, contextLength: Int) -> Int`
      - **Full path:** used when there is no baseline, or the newest compaction differs, or there are fewer blocks
        than the baseline saw. It is the sum over the messages of content chars plus tool-call argument JSON chars,
        each through `tokens`, plus 8 per message. Images in `imagePaths` add `ImagePolicy.estimatedTokens`. Then it
        adds `tokens(toolsChars)`, the card and the reserve.
      - **Baseline path:** `baseline.promptTokens`, plus the same count over the messages added since, plus
        `max(0, tokens(card) − tokens(baseline.cardChars))`, plus the reserve.
    - `static func needsCompaction(_ estimate: Int, contextLength: Int) -> Bool`, which is `estimate > contextLength`.

- [ ] **Step 1: Write the failing tests.**
  - `chunksClipToolResultsTo1200Chars`.
  - `imagesGoByNameAndText`.
  - `longInputSplitsOldestFirst`, and `moreThanFourChunksKeepsNewest`.
  - `messagesCarryPreviousSummaryCardAndHint`.
  - `acceptRejectsEmptyAndThinkingOnly`: `<think>x</think>` gives nil, and `  ok  ` gives nil.
  - `acceptCutsAtCap`.
  - `standInExact`.
  - `estimateFromBaselineAddsDelta`: a baseline of 3,000 plus one 4,000-char tool message, with no card change and
    ctx 8,192, gives 3,000 + 1,000 + 8 + 1,024.
  - `estimateFullWhenNoBaseline`.
  - `estimateFullAfterNewCompaction`.
  - `estimateCountsImages`.
  - `estimateIsConservativeOnFixtures`: the fake engine's count (chars/4) is never above the estimate for the
    recorded param fixtures.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. They pass.
- [ ] **Step 5:** Commit: `feat: summary request builder and a conservative prompt estimate`.

### Task 8: `recall`

**Files:**
- Create: `Sources/BismuthCore/Compaction/Recall.swift`
- Modify:
  - `Sources/BismuthCore/Tools/ToolTypes.swift`: `public func webContentWrapper(url: String) -> String`, moved from
    `BrowseTools.swift:114`.
  - `Sources/BismuthBrowse/BrowseTools.swift`: calls it.
- Test: `Tests/BismuthCoreTests/Compaction/RecallTests.swift`

**Interfaces:**
- **Consumes:** `ToolSteps` (Task 1) and `toolResultBudgetTokens`.
- **Produces:**
  - `public enum Recall`
    - `static let spec: ToolSpec`
      - The name is `recall`, the group `.chat`, and `isReadOnly` is true.
      - It takes `query: string` and an optional `step: integer`.
      - The description: look up exact details from earlier in this chat that are no longer shown (file contents,
        page text, command output, what the user said). Give words to search for, or a step number from the task
        card or a clip notice to get that step in full.
    - `static func run(_ arguments: [String: JSONValue], blocks: [ChatBlock], contextLength: Int) -> (text: String, isError: Bool)`,
      which is `nonisolated` and pure.
  - **Search:**
    - It covers user text, assistant text, tool calls (name plus argument JSON) with their full results, and the
      summaries of `.compaction` blocks.
    - Terms are lowercased and split on non-alphanumerics, and terms under 2 characters are dropped.
    - A block's score is `3 × distinct terms hit + min(5, hits per term)` summed, plus `index / count` for recency.
    - The results are the top hits in score order. Each has a header (`Step 12 · read_file /x/a.swift · 14:03`, the
      time from `finishedAt` when present; `User message`; `Reply`; `Summary N`) and a ±300-char snippet around the
      first hit.
    - The whole result stays within `toolResultBudgetTokens(contextLength:) × 4` chars.
  - **`step`:** it returns that step's call and full result, cut at the budget with `[Cut at the tool result budget.]`.
  - **Untrusted text keeps its label:** a snippet from a `web_` tool's result that does not start at offset 0 is
    preceded by `webContentWrapper(url:)` for that block's URL.
  - **Errors** (with `isError` true):
    - `Error: recall needs words to search for, or a step number.`
    - `Error: there is no step N in this chat.`
  - **No match:** `No matches for “<query>” in this chat.`, with `isError` false.

- [ ] **Step 1: Write the failing tests.**
  - `findsTermInOldToolResult`.
  - `rankingPrefersMoreTermsThenRecent`.
  - `stepReturnsFullCallAndResult`.
  - `stepBeyondRangeIsError`.
  - `resultWithinBudget`.
  - `webSnippetKeepsWrapper`.
  - `searchesSummaries`.
  - `noMatchMessage`.
  - `emptyQueryWithoutStepIsError`.
  - `browseToolsStillWrap`: the existing `BrowseToolsTests` wrapper expectations pass unchanged.
  - `searchIsQuick` (gated by `BISMUTH_PERF=1`): 2,000 blocks with 1 MB of results search in under 50 ms in release.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter "RecallTests|BrowseToolsTests"`. It passes.
- [ ] **Step 5:** Commit: `feat: recall searches the chat's full transcript`.

---

## Track D: the step limit

### Task 9: "Stop a run after N tool steps"

Read spec §8 (e1a37f7) before starting.

**Files:**
- Modify:
  - `Sources/BismuthKit/Tools/ToolTurn.swift`: `maxSteps` and `stepCapNotice` become a function of the setting.
  - `Sources/BismuthKit/Settings/PermissionsSettingsView.swift`: the new row, next to the permission settings.
- Test: `Tests/BismuthKitTests/StepLimitTests.swift`, plus a case in `SettingsWindowTests.swift`

**Interfaces:**
- **Consumes:** `PermissionSettings.maxToolSteps` and `stepLimitChoices` (Task 1).
- **Produces:**
  - `static func stepCapNotice(_ limit: Int) -> String`, with the exact copy.
  - `runToolCalls` reads `await app.currentPermissions().maxToolSteps` on every step. When `limit > 0`,
    `turn.steps >= limit` appends the notice and ends the run. So a change applies from the next step of a running
    turn.
  - **The settings row:** the label is `Stop a run after`, then a `Picker` (`step-limit`) with the items `20`, `50`,
    `100`, `200` and `No limit` (value 0), then `tool steps`. It writes through `app.updatePermissions`.

- [ ] **Step 1: Write the failing tests.**
  - `defaultLimitIs50`: a fake engine scripts 60 `list_directory` calls at Full access. The run stops after 50
    generates, with `Stopped after 50 tool steps. Send a message to let it continue.`.
  - `noLimitNeverShowsNotice`: 0, with 60 calls and then an answer, gives 61 generates and no step notice.
  - `limitChangeAppliesNextStep`: the limit is set to 5 while step 3 waits on a slow tool. The run stops after step 5
    with the notice for 5.
  - `stepLimitPickerWritesSetting`: choosing `100` writes `"maxToolSteps":100` to `permissions.json`, and the
    picker shows 5 items.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter "StepLimitTests|SettingsWindowTests|ToolTurnTests"`. It passes.
- [ ] **Step 5:** Commit: `feat: the tool-step limit is a setting (default 50, or no limit)`.

---

## Track C: app (after A, B1, B2 and D merge)

### Task 10: The card and the chat tools in the turn

**Files:**
- Create: `Sources/BismuthKit/Tools/ChatTools.swift`, the in-session handling of `task_update` and `recall`.
- Modify:
  - `Sources/BismuthKit/App/ChatSession.swift`: the card state, `generateParams`, `edit`/`rerunLast` rollback and load.
  - `Sources/BismuthKit/Tools/ToolTurn.swift`: `processCall` routes chat tools, and `finishedAt` is set.
  - `Sources/BismuthKit/App/AppModel.swift`: `persist` writes `record.taskCard`.
  - `Sources/BismuthKit/Chat/ChatUI.swift`: the `ChatHost` members below, with defaults for preview hosts.
- Test: `Tests/BismuthKitTests/TaskCardTurnTests.swift`

**Interfaces:**
- **Consumes:** `TaskUpdate`, `TaskCardState`, `TaskCardRenderer`, `TaskFacts`, `Recall` and `GenerateParams.taskCard`.
- **Produces:**
  - `ChatSession.cardState: TaskCardState`, observable. It is loaded from `record.taskCard` and saved by `persist`.
  - `ChatTools.specs(offered: [ToolSpec], hasCompaction: Bool) -> [ToolSpec]`
    - It appends `TaskUpdate.spec` when `offered` is non-empty, and `Recall.spec` too when the chat has a
      `.compaction` block.
    - The parser and `GenerateParams.tools` both get `offered + chat specs`.
  - **Handling in `processCall`:** a call named `task_update` or `recall` is handled before the registry lookup.
    - There is no permission decision and no prompt.
    - The status is `done` (or `failed` for an error result), and `finishedAt` is now.
    - `turn.tainted` and `turn.readLocalData` are not changed.
    - `task_update` records the new card anchored after the call's block.
    - `recall` runs off the main actor.
  - **`generateParams`:**
    - `taskCard` is `TaskCardRenderer.render(cardState.current, facts: TaskFacts.facts(from: blocks, covering: newest compaction's ranges), contextLength:)`.
    - With no compaction there are no facts.
    - It is nil for an empty card.
  - `edit` and `rerunLast` call `cardState.rollBack(keeping:)` with the remaining block ids after `truncate`.
  - Every tool block gets `finishedAt` when it settles.
  - **`ChatHost` additions** (defaults in the extension for non-session hosts):
    - `var cardState: TaskCardState { get }`
    - `func updateCard(_ change: (inout TaskCard) -> Void)`: a user edit, with changed fields `by: .user`, anchored
      after the last block.
    - `func clearTask()`, `func undoClearTask()` and `var canUndoClearTask: Bool`: the undo lasts for the session.
    - `var isCompacting: Bool { get }`: false until Task 11.
    - `func compact(hint: String?) -> String?`: a stub that returns `Nothing to compact yet.` until Task 11.
  - `ChatUIState.cardExpanded: Bool` and `ChatUIState.summariesShown: Set<String>`.

- [ ] **Step 1: Write the failing tests.** They use the fake engine and `recordParamsTo`.
  - `taskUpdateRunsWithoutAsking`: at Ask first, a `task_update` call runs without an approval prompt. The card's
    goal is set, and the tool result is `Task card updated.`.
  - `cardSentAsTaskCardParam`: the first generate has `taskCard == nil`. The second starts with the wrapper line and
    contains the goal.
  - `chatToolsOffered`:
    - Chat only sends no tools.
    - Ask first offers `task_update` but not `recall`.
    - With a `.compaction` block in the log, `recall` is offered too.
  - `taskUpdateDoesNotTaint`: after `task_update`, a `run_shell` with an Always rule runs without asking.
  - `editRollsBackCard` (Review Focus 5): the card after an edit of the second user message equals the snapshot
    anchored before it.
  - `cardSavedAndReopened`.
  - `userEditMarkedAndSent`: after `updateCard` sets the goal, the next `taskCard` contains `(set by the user)`.
  - `clearTaskAndUndo`.
  - `toolBlocksGetFinishedAt`.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. It passes.
- [ ] **Step 5:** Commit: `feat: the task card in every step, with task_update and recall as chat tools`.

### Task 11: Compaction between steps

**Files:**
- Create:
  - `Sources/BismuthKit/App/ChatSession+Compaction.swift`
  - `Sources/BismuthKit/App/AppModel+Context.swift`
- Modify:
  - `Sources/BismuthKit/App/ChatSession.swift`: hooks in `runStep`, the baseline after each generate, and
    `isCompacting`/`compact` made real.
  - `Sources/BismuthKit/App/AppModel.swift`: only to widen `budget` to `private(set)`, if `longerContextFits` needs
    to read it.
  - `Sources/BismuthFakeEngine/main.swift`: `replyStopReasons: [String]` (per-generate overrides, by index), and
    `contextFullOverTokens: Int`. A generate whose (message chars + taskCard chars)/4 exceeds it ends `contextFull`
    with 0 tokens and uses no reply.
- Test: `Tests/BismuthKitTests/CompactionTurnTests.swift`

**Interfaces:**
- **Consumes:** `CompactionPlanner`, `SummaryRequest`, `PromptEstimate`, `ChatLog.appendCompaction` and `discardReply`.
- **Produces:**
  - `func prepareContext(turn: inout ToolTurn, tools: [ToolSpec], trigger: CompactionTrigger) async -> ContextOutcome`,
    where `enum ContextOutcome { case ready, stopped, cannotFit }`. It is called in `runStep` before
    `generateParams`. The sequence:
    1. Estimate (Task 7), using the session's `promptBaseline`, updated after every finished generate.
    2. If it doesn't need compacting, return `.ready`.
    3. If `turn.compactedSinceStep` is already true, append the loop-guard notice and return `.cannotFit`. The flag
       is set by a compaction and cleared when a step's calls finish.
    4. Plan off the main actor. A nil plan gives the loop-guard notice and `.cannotFit`.
    5. Run the summary:
       - Set `isCompacting` to true.
       - For each chunk, oldest first, run `app.engine.generate` with request id `<chat8>-c<n>`, no tools, thinking
         off and `SummaryRequest.sampling`. Each chunk folds in the summary of the chunk before.
       - `requestID` is set, so Stop cancels the generate.
    6. Check the result with `accept`. A failure or error gives the stand-in, with `summarySkipped` true.
    7. Stop at any point discards everything (no block) and returns `.stopped`.
    8. Append the block, persist, clear the baseline, and re-estimate. Still over gives the loop-guard notice and
       `.cannotFit`.
  - **`contextFull`:** on the first per step, `discardReply()`, then a `.contextFull` compaction, then the step again.
    The retry does not count toward the step limit. A second `contextFull` ends the run with today's notice.
  - **Manual `compact(hint:)`:**
    - Between runs, it starts a compaction-only run: the engine turn, `isGenerating` and Stop all work, and the
      trigger is `.manual`. With nothing to cover, it returns `Nothing to compact yet.` and starts nothing.
    - During a run, it queues the hint. The queue runs before the next generate, or right after the run if the run
      ends first. It returns nil.
  - **Context hint:** after a compaction, if the session's last 10 steps include ≥ 3 compactions and
    `app.longerContextFits(model)` is true, the exact hint is appended as an info notice, once per chat.
    `longerContextFits` asks `FitEstimator` for 2 × the current context, capped at the trained length; it is true when
    the verdict is `.fits`.

- [ ] **Step 1: Write the failing tests.** The fake engine runs at ctx 2,048, with a 4,000-char fixture file read by
  each call.
  - `compactsBeforeStepThatWouldOverflow`:
    - A `.compaction` block is appended.
    - The next generate's messages run request, summary message, tail.
    - The summary generate's params have no tools and `thinking == false`.
  - `longRunCompactsAndFinishes` (Review Focus 1):
    - 12 reads, then an answer.
    - There are ≥ 3 compactions, no loop-guard notice, and the final answer arrives.
    - The `taskCard` param after each compaction still has the goal and the open items.
  - `summaryFailureUsesStandIn`: the summary reply is `""`. `summarySkipped` is true, the summary is the stand-in,
    and the run continues.
  - `stopDuringCompactionLeavesChat` (Review Focus 3):
    - The summary reply is slow, and Stop is pressed while `isCompacting` is true.
    - There is no `.compaction` block, the blocks before Stop are unchanged apart from the run's `Stopped.` line, and
      a new send works.
  - `contextFullCompactsAndRetriesOnce`, and `secondContextFullShowsNotice`.
  - `oversizedRequestStopsWithNotice` (Review Focus 2): a 20,000-char request gives the exact loop-guard notice, at
    most one summary generate, and the run ends.
  - `twoCompactionsWithoutStepStops`.
  - `manualCompactBetweenRuns`, `manualCompactDuringRunIsQueued` and `nothingToCompactYet`.
  - `contextHintShownOnce`.
  - `mainActorFreeWhileCompacting`: a 120 Hz main-actor ticker never gaps over 8.3 ms during a compaction of a
    1,000-block chat.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. It passes.
- [ ] **Step 5:** Commit: `feat: compact between steps and carry on, with a stand-in, a loop guard and /compact`.

### Task 12: The card strip and panel

**Files:**
- Create: `Sources/BismuthKit/Chat/TaskCardView.swift`
- Modify: `Sources/BismuthKit/Chat/ChatView.swift` (the strip above the transcript)
- Test: `Tests/BismuthKitTests/TaskCardViewTests.swift`, using the MetalUITesting `TestApp`.

**Interfaces:**
- **Consumes:** the `ChatHost` card members and `ChatUIState.cardExpanded` (Task 10), and
  `TaskFacts.facts(from:covering: nil)`.
- **Produces:**
  - **The strip** (`task-strip`) is one line: `Task ▾  <goal> · <done> of <total> done · next: <next>`. It leaves
    out the parts that are empty, and it is hidden when the card is empty. Clicking it (`task-strip-toggle`) toggles
    `cardExpanded`.
  - **The panel** (`task-panel`) holds:
    - the goal (`task-goal`, a `TextField`);
    - the plan rows, each with a status button (`task-plan-status-<i>`) that cycles todo, doing, done, a text field
      (`task-plan-text-<i>`) and a remove button, plus `task-plan-add`;
    - now and next (`task-now` and `task-next`);
    - the decisions, as editable lines plus `task-decision-add`;
    - the facts (`task-facts`), read-only, newest first, capped at 200 rows;
    - `Earlier in this chat`;
    - `Undo clear` (`task-undo-clear`), while `canUndoClearTask` is true.
  - Edits commit on Return or focus loss through `host.updateCard`. A field the user set shows `edited by you`.
  - **MetalUI:** it uses only `TextField`, `TextEditor`, `Button` and `ScrollView`. If committing on focus loss or an
    editable list needs something MetalUI lacks, log the gap, report it, and ship the strip and panel read-only.

- [ ] **Step 1: Write the failing tests.**
  - `stripHiddenForEmptyCard`.
  - `stripShowsGoalProgressNext`: the text is exactly
    `Task ▾  Fix the failing image tests · 3 of 7 done · next: rerun ToolTurnTests`.
  - `toggleExpandsPanel`.
  - `editGoalUpdatesCardAsUser`.
  - `planStatusCycles`.
  - `factsListed`.
  - `undoClearRestores`.
  - `stripUpdateKeepsFrames`: frame timing shows no frame over budget while the card changes during a streaming
    reply.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. It passes.
- [ ] **Step 5:** Commit: `feat: the task card strip and editable panel`.

### Task 13: The compaction divider

**Files:**
- Create: `Sources/BismuthKit/Chat/CompactionDivider.swift`
- Modify: `Sources/BismuthKit/Chat/ChatBlockViews.swift` and `TranscriptRows.swift`. The `.compaction` case renders
  the divider.
- Test: `Tests/BismuthKitTests/CompactionDividerTests.swift`

**Interfaces:**
- **Consumes:** `CompactionRecord` (Task 1) and `ChatUIState.summariesShown` (Task 10).
- **Produces:**
  - A notice-style line (`compaction-<id>`) with the exact divider copy, using `coveredSteps`.
  - `Show summary` and `Hide summary` (`show-summary-<id>`) toggle the summary text below it (`summary-<id>`). It is
    selectable and has no Markdown parsing beyond the existing `MarkdownText` cache.
  - A skipped summary shows the skipped copy and no button.
  - The divider takes part in the existing row equatables, so streaming doesn't redraw it.

- [ ] **Step 1: Write the failing tests.**
  - `dividerShowsStepCount`: 14 steps, with the exact text.
  - `oneStepSingular`.
  - `showSummaryExpands`, and `hideSummaryCollapses`.
  - `skippedSummarySaysSo`.
  - `dividerNotRedrawnWhileStreaming`: the row's equatable holds across 100 streamed pieces.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. It passes.
- [ ] **Step 5:** Commit: `feat: the compaction divider with Show summary`.

### Task 14: Slash commands

**Files:**
- Create:
  - `Sources/BismuthKit/Chat/SlashCommands.swift`: the registry, the parser and `SlashCommandHost`.
  - `Sources/BismuthKit/App/ChatSession+Commands.swift`: the conformance.
  - `Sources/BismuthKit/App/AppModel+Commands.swift`: `bestModelMatch`.
- Modify:
  - `Sources/BismuthKit/Chat/ComposerModel.swift`: `handleKey`, `send` and the list state.
  - `Sources/BismuthKit/Chat/ComposerView.swift`: `suggestionOverlay`, and the `Compacting…` label (`compacting`)
    next to Stop while `host.isCompacting`.
- Test: `Tests/BismuthKitTests/SlashCommandTests.swift`

**Interfaces:**
- **Consumes:** `compact(hint:)`, `cardState`, `clearTask` and `ChatUIState.cardExpanded` (Tasks 10 and 11). Also
  `AppModel.newChat()`, `choose(_:)`, `pickerOpen` and `models`.
- **Produces:**
  - `struct SlashCommand: Sendable { name: String /* without "/" */; help: String; takesArgument: Bool; run: @MainActor (String?, any SlashCommandHost) -> String? /* a line to show, or nil */ }`
  - `struct SlashCommandRegistry { init(_ commands: [SlashCommand]); func command(named: String) -> SlashCommand?; func matches(prefix: String) -> [SlashCommand]; static let standard: SlashCommandRegistry }`
    - The standard set, in list order:
      - `compact` (`Compact the chat now`, takes an argument);
      - `new` (`Start a new chat`);
      - `model` (`Switch model, or open the picker`, takes an argument);
      - `task` (`Open the task card`);
      - `clear-task` (`Empty the task card`).
    - The skills stage adds commands with `init`.
  - `enum SlashParse: Equatable { case command(name: String, argument: String?); case message(String) }` and
    `static func parse(_ draft: String, registry: SlashCommandRegistry) -> SlashParse`
    - A leading `//` gives `.message` with one `/` dropped.
    - A leading `/` whose first word (up to whitespace) is **exactly** a known name gives `.command`, with the
      trimmed rest as the argument (nil when empty).
    - Anything else gives `.message(draft)`.
  - `@MainActor protocol SlashCommandHost: AnyObject { func compact(hint: String?) -> String?; func openTask(); func clearTask(); func newChat(); func switchModel(matching: String?) -> String? }`
    - `ChatSession` conforms. The composer reaches it as `host as? SlashCommandHost`. A host without it has no
      commands, so its drafts go as messages.
  - `AppModel.bestModelMatch(_ query: String) -> ModelEntry?`
    - It lowercases and strips non-alphanumerics, then tries an exact name or id, then a prefix, then all query
      words contained.
    - Ties go to the first in `models`. Rows with a `disabledReason` are skipped.
    - No match: `No model matches “<name>”.`. With no name, it sets `pickerOpen` to true.
  - **The list** (`slash-list`, rows `slash-row-<name>`) shows while the draft starts with a single `/` and has no
    whitespace yet. It sits above the field through `suggestionOverlay(isPresented:edge: .top)` and is filtered by
    prefix.
    - ↑ and ↓ move the selection.
    - Return runs the selected command with no argument.
    - Tab completes the draft to `/<name> `.
    - Esc closes the list (and does not stop a running reply).
  - **Send:** a `.command` runs, never reaches the model, and clears the draft. Its returned line shows through
    `showError`. A `.message` sends as today. Commands also work while a reply is generating; `/compact` queues then
    (Task 11).
  - **MetalUI:** if `suggestionOverlay` or the key routing falls short, log the gap, report it, and ship typed
    commands without the list.

- [ ] **Step 1: Write the failing tests.**
  - The parser:
    - `pathIsMessage` (Review Focus 4): `/Users/max/notes.txt what is this?`.
    - `doubleSlashSendsLiteral` (Review Focus 4): `//compact now` gives `.message("/compact now")`.
    - `exactFirstWordOnly`: `/compacting` and `/COMPACT` are messages.
    - `commandWithArgument`: `/compact   focus on tests` gives the argument `focus on tests`.
    - `commandWithoutArgument`.
  - The list:
    - `slashOpensList`.
    - `filtersAsYouType`: `/c` gives `compact` and `clear-task`.
    - `arrowsMoveSelection`, `tabCompletes`, `returnRunsSelected`, `escClosesWithoutStopping` and
      `spaceClosesList`.
  - The commands:
    - `newCommandOpensNewChat`.
    - `modelCommandSwitchesBestMatch`, `modelCommandWithoutNameOpensPicker` and `modelNoMatchShowsLine`.
    - `taskCommandExpandsCard`, and `clearTaskCommandEmptiesCard`.
    - `compactCommandShortChat`: shows `Nothing to compact yet.`.
    - `commandsNeverSentToModel`: the params file has no generate for any command.
    - `compactingLabelShown`.
  - `registryAcceptsNewCommand`.
- [ ] **Step 2:** Run the tests and see them fail.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter BismuthKitTests`. It passes.
- [ ] **Step 5:** Commit: `feat: slash commands with a filtered list above the composer`.

---

## Finishing

### Task 15: Measure

Each item appends a line to `perf-history.jsonl`, tagged `run=compaction`, with the load average on each line.
Before running, check for leftover processes of your own by scratchpad path. LLM timings run when the load is under
3. Delete traces and scratch output afterwards.

- [ ] **Step 1: Per-step TTFT with and without the card,** with cached prompt tokens per step, on Nemotron 4B at 8K
  (the Task 3 bench, 3 reps), re-run on the merged branch.
  - Then the same on Qwen3.6, which is optional and skipped if less than 26 GB is free.
  - The plain-KV case is recorded as not run unless a plain-KV model is already in the library. Never download one
    into another app's library.
- [ ] **Step 2: Compaction time** on Nemotron 4B at 8K (Qwen3.6 optional), from a chat that has filled the context
  with real tool steps.
  - Record the summary prefill ms, the generation ms and the total.
  - Record the context freed, as the estimate before minus after, in tokens and as a percentage of `ctx`.
  - Pass: after a compaction the prompt is ≤ 55% of `ctx`.
- [ ] **Step 3: Frames while compacting,** in the real app with the frame recorder, then
  `bismuth-bench frames <dump>`. Pass: no frame over budget.
- [ ] **Step 4: Per-step app cost** in a release build: card render, planner and estimate on a 1,000-block chat.
  Pass: under 2 ms on the main actor per step.
- [ ] **Step 5:** Commit the bench changes (`bench: compaction timings`) and delete the scratch output.

### Task 16: Live checks and the hands-on list

**Files:**
- Create:
  - `Tests/BismuthKitTests/LiveCompactionTests.swift`, gated by `BISMUTH_LIVE=1`
  - `docs/compaction-hands-on.md`

- [ ] **Step 1: Live tests** on Nemotron 4B at 8K. Two attempts each; record which passed.
  - `liveResearchRunCompactsAndRecalls`:
    - The fixture is 10 local text files of about 5,000 chars each, each holding one code word, made at test time
      and deleted afterwards.
    - The task is "Read every file in <folder> and list each file's code word."
    - The run compacts at least twice and finishes. After each compaction the card's goal and open plan items are
      present; check them from the recorded `taskCard` params.
    - A follow-up asks "What was the code word in file 1?". There is a `recall` call, and the answer contains the
      word.
  - `liveCardNotAnswered`: across the run, no reply starts with an acknowledgement of the card.
  - `liveQwen36Compaction` (optional): the same run on Qwen3.6, skipped when memory is short.
- [ ] **Step 2: Write `docs/compaction-hands-on.md`** in the style of `docs/images-hands-on.md`. It covers:
  - a real web research task that compacts, with the divider, Show summary and `Compacting…` with Stop;
  - Stop during `Compacting…`;
  - the card strip and panel, with an edit by you that the model then follows;
  - `/clear-task` and Undo clear;
  - `/compact` with a hint, during a run and between runs, and `Nothing to compact yet.`;
  - `/new`, `/model qwen` and `/model`;
  - `/Users/…` and `//` sent as messages;
  - the command list keys;
  - the step limit setting, including No limit;
  - editing an early message in a compacted chat;
  - the context hint;
  - reopening a compacted chat after a relaunch;
  - the commands to run the gated live tests.
- [ ] **Step 3:** Commit: `test: live compaction checks; docs: compaction hands-on list`.
