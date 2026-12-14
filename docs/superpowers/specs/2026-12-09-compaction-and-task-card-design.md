# Compaction, the task card and slash commands — design

Approved in conversation 2026-12-09. Builds on master 19d7600 (stages 1, 2 and image input).

## Intent

The user wants Bismuth's local model to "never forget what it's doing", even after heavy compaction, and to "just keep
going" on long work. Today a long chat simply stops: every message and every full tool result is sent on every turn,
and when it no longer fits the reply ends with "The conversation is longer than this model's context…". The default
context is 8K tokens and one page read or shell result can take ~1,400, so a research run fills it after 5–6 reads.

Small local models summarise poorly, so the design does not trust a summary to carry the work. Facts the app can
record itself are recorded by the app, kept on a per-chat **task card**, and pinned into every prompt. The model only
keeps its own intent current (goal, plan, now, next). The full transcript is never deleted, and a `recall` tool lets
the model look up exact details from before a compaction.

This is the per-task seed of the memory stage (design spec stage 4); cross-chat memory stays in that stage.

## Decisions the user made

- **Compaction is automatic and the run carries on by itself** (user: "Compact and carry on"). No stop-and-ask.
- **The task card fills itself.** The model writes goal, plan, now and next through a tool; the app records the facts;
  the user can edit it but never has to.
- **`/compact` and slash commands** are part of this stage. The starting set (shown to the user, not objected to):
  `/compact [hint]`, `/new`, `/model`, `/task`, `/clear-task`.
- Earlier, confirmed (2026-12-08): the card holds goal, plan checklist, decisions, done/next, files/pages; it is
  pinned in every prompt and never compacted; the app records facts deterministically; the full transcript is kept
  with a `recall` tool; compaction rebuilds from the card; the card sits near the end of the prompt so prefix reuse
  holds.

## Goals

1. A tool run that outgrows the context compacts between two steps and continues, with no user action.
2. After any number of compactions the model still knows the goal, the plan and its progress, and what it has already
   read, run and decided — without redoing work.
3. The user sees exactly what happened: a divider line in the chat, the summary on demand, the card at all times.
4. Nothing the user or model wrote is lost: compaction changes what is sent, never what is stored.
5. Replies stay as fast as today between compactions (prefix reuse holds with a changing card).

## Non-goals

- Cross-chat memory, a memory list, a background extraction model (stage 4).
- Semantic or embedding search in `recall` (plain text search now).
- A second engine or a side model for summaries (one model is loaded; it writes its own summary).
- Skills or user-defined slash commands (the command list is a registry so stage 5 can add to it).

## Anti-goals

- A compaction that silently loses the goal, the user's request, or a decision.
- A card that grows without bound and eats the context it is meant to save.
- A compaction loop: compacting, gaining almost nothing, compacting again.
- Slower replies on every step because the card moved the changing part of the prompt to the front.
- Treating anything the model writes on the card as more trusted than the transcript it came from.

## Constraints (from the codebase)

- One engine process, one loaded model, one generation at a time (`chat.generate` returns -32002 if one is running).
  The summary is a separate `chat.generate` on the same model, run between steps.
- The engine reuses the longest identical token prefix (`cachedItems`); hybrid models (Nemotron-H, Qwen3.6) can only
  restore a checkpoint taken at the last n_ubatch boundary ≤ end−32. A card at the very end would put that checkpoint
  inside the card and force a full re-decode every step — the checkpoint must be taken before the card.
- No app-built system prompt exists; the system message is the user's per-model `ModelSettings.systemPrompt`. Tool
  descriptions are where Bismuth's own instructions live.
- `ChatRecord` is forward-compatible: unknown top-level keys and unknown block kinds round-trip through older builds.
- The composer has no "/" handling today; `ComposerModel.handleKey` covers Return, Shift-Return and Esc.
- `ToolTurn.maxSteps = 20` ends a run with "Stopped after 20 tool steps. Send a message to let it continue."
- MetalUI gaps (popup list, editable card panel) are forwarded to the MetalUI session, never worked around.
- Light and fast: every change is measured; no work on the main thread beyond UI.

## Approaches considered

1. **Summary-only compaction** (what most chat apps do): replace old messages with a model-written summary. Rejected:
   a 4B model drops facts and the goal drifts — the exact failure the user wants to avoid.
2. **Sliding window** (drop the oldest messages): cheap and deterministic, but the original request and early
   decisions fall out first. Rejected.
3. **Task card + summary + recall** (chosen): the app records facts, the model keeps intent current on a card that is
   never compacted, a summary covers the narrative, and `recall` reaches the exact old text. Costs a new tool pair,
   a card renderer, and an engine change so the changing card doesn't break prefix reuse.

## Design

### 1. The task card

One card per chat, saved in `ChatRecord` under a new top-level key `taskCard` (older builds keep it as an unknown key).

Fields:

| Field | Written by | Notes |
|---|---|---|
| goal | model (`task_update`), user | One or two sentences. |
| plan | model, user | Checklist of short steps, each `todo` / `doing` / `done`. |
| now / next | model, user | One line each. |
| decisions | model, user | Append-only short lines ("Use the 2B model for live tests: 3.6 has no projector"). |
| facts | app only | One line per tool call that ran: kind, target (path, URL, command, query), outcome (ok / error / denied / stopped), and for files/pages the size read. |
| updated | app | Time of the last change and who made it (model / user / app). |

- **The app records facts** from every tool step, deterministically, from the tool block it already stores. Facts are
  what was actually done; the model cannot write them.
- **The model updates the rest** through a `task_update` tool (below). The tool's description carries the instruction:
  at the start of multi-step work set the goal and plan; tick steps as they finish; keep now/next current; record
  decisions that later steps depend on.
- **The user can edit** goal, plan, now/next and decisions in the card panel. A user edit wins and is marked "edited
  by you"; the model sees it on its next step.
- A chat with no tool use and no `task_update` has an empty card, and nothing is sent or shown for it.
- **Who wrote what** (Claude's call). There are no locks: a user edit is simply the newest write. Fields the user
  wrote are rendered with "(set by the user)" so the model treats them as the user's intent, and the `task_update`
  description says to keep user-set goals and plans unless the user asks for a change.
- **Edit and rerun** (Claude's call). Every card change records the block it happened after. Editing or rerunning a
  message rolls the card back to its state at that point; facts are rebuilt from the blocks that remain.
- **A new task in the same chat** (Claude's call). The `task_update` description tells the model to replace the
  goal and plan when the user starts a different task. The replaced goal moves to an "Earlier in this chat" list
  (newest three, one line each, done/abandoned).
- `/clear-task` empties the card (with undo for the session); `/task` opens it.

**Size.** The card as sent is capped at `min(1,200, contextLength/10)` tokens (estimate: characters/4). Over budget, it
shrinks in this order: older facts collapse into counts per kind ("read 23 files, 9 pages; 4 commands, 1 failed"),
keeping the newest facts that are not in the current window in full; then done plan items collapse to a count; then
decisions keep the newest. Goal, open plan items, now and next are never cut.

**Facts in the window are not repeated.** Facts for steps still visible word-for-word in the sent window are left off
the card; the card's fact list covers the compacted part only. So between compactions the card changes only when the
model calls `task_update` or the user edits it.

### 2. Where the card goes in the prompt

- The card is sent as its own final message, after the last real message and before the generation prompt, wrapped
  so the model knows what it is:
  `[Task card — kept by Bismuth for this chat. Not a message from the user.] … [End of task card]`.
  It is rebuilt for every generation and never saved as a message.
- Because it is last, everything before it stays identical step to step, so prefix reuse holds.
- **Engine change:** `GenerateParams` gets an optional trailing card (`taskCard: String?`) rendered after the
  messages. The engine takes the hybrid checkpoint at the last n_ubatch boundary at or before the start of the card,
  not at end−32, so the next step restores it. Plain-KV models simply reuse the prefix up to the card.
- The role used for the card message depends on what the model's template accepts after a tool result (a `user` turn
  is the expected default; some templates reject a `system` message that isn't first). The builder verifies this for
  the Qwen3.x, Nemotron-H and Hermes templates Bismuth ships with, and checks that the model does not answer the card
  ("Got it…") instead of continuing.
- **Budget:** with a card of ~600 tokens, time to first token per step on Nemotron 4B at 8K must stay within
  +300 ms of the same step without a card. If the end position can't meet that, fall back to placing the card right
  after the compaction summary (changes only on `task_update` and compaction) and measure again.

**Measured result and the split (2026-12-09, Task 3).** With the card at the end, its tokens are re-decoded every
step: ~1.1 ms per card token on Nemotron 4B (a 600-token card cost ~+700 ms per step), while the checkpoint fix kept
the rest of the prompt cached (step 2: 1,536 of 2,558 tokens cached; TTFT 1.2 s vs 2.9 s with the old placement). The
card is therefore sent in two parts:
- **Pinned part** — facts about compacted steps and the "Earlier in this chat" goals. These change only at a
  compaction, so they travel inside the compaction summary message, which is rebuilt then anyway.
- **Live part** — goal, plan, now/next and decisions. This stays the trailing card, capped at
  `min(400, contextLength/20)` tokens (same shrink order; goal, open plan items, now and next are never cut).
The per-step budget (+300 ms on Nemotron 4B at 8K) applies to a typical live card (~250 tokens) and is re-measured at
the end of the stage. Putting the whole card after the summary instead would re-decode the whole window on every
`task_update` (several seconds each time), which is worse.

### 3. Compaction

**When.** Before each generation (a user send or the next tool step) the app estimates the prompt: the engine's last
`promptTokens` plus characters/4 for what was added since, plus the card, plus a reply reserve of
`min(2,048, contextLength/8)`. If that exceeds the context, it compacts first. A generation that still ends
with `contextFull` triggers one compaction and one automatic retry of that step.

**What is kept, and in what order** (builder-check answer, Claude's call). After a compaction the model is sent:
1. the system prompt and tools (unchanged);
2. **the user's latest request, word for word**, in its own position — it is never compacted, even when 30 steps
   came after it;
3. the summary, labelled "Summary of earlier work in this chat and on this request so far";
4. the kept tail: the newest tool steps, newest first, up to 20% of the context. A tool call and its result are never
   split. In the kept tail only the newest tool result is sent in full; older results in the tail are clipped to
   ~300 tokens with "[Clipped — recall step N for the full text.]".

A compaction therefore covers a *range* of blocks: everything before the latest request that earlier compactions or
this one cover, plus the steps between the request and the kept tail. The `compaction` block records the covered
ranges (first and last block id of each), not a single boundary. Between compactions everything up to the tail is
identical step to step, so prefix reuse holds.

**Budget after a compaction at 8K** (target ≤ 55% of the context, leaving room for 1–2 large steps before the next):
tools ~1,000 + request (as written) + summary ≤ `min(800, contextLength/10)` + card ≤ `min(1,200, contextLength/10)`
+ tail ≤ 20%. At 8K with 1,400-token page reads this means a compaction every 2–3 steps; that is accepted and is why
compaction must be quick. If a chat compacts at least three times within ten steps and the fit estimate says a larger
context fits in memory, Bismuth shows one hint: "This chat keeps filling the context. <Model> has room for a longer
one — raise it in model settings." (Claude's call; the default context is unchanged.)

**The summary.** The same model writes it in a separate `chat.generate`, between steps:
- Input: the previous summary (if any), the card, and the messages being compacted, with each tool result shortened
  to its first ~300 tokens and images given by name and recognised text. If that input is still too long it is split,
  and the oldest part is summarised first and folded in.
- Instruction: what the user asked for, what was tried and found, what is still open; no facts already on the card.
- Output cap: `min(800, contextLength/10)` tokens. The optional `/compact` hint is added to the instruction.

**Saving it.** A new block kind `compaction` is appended to the chat: the summary text, the id of the last block it
covers, auto or manual, the hint, the model and the time. `wireMessages` sends the system prompt, then the newest
compaction's summary as a clearly labelled message ("Summary of earlier work in this chat"), then the blocks after it.
Older builds keep the block as unknown and send the full history, as they do today.

**If the summary fails** (error, Stop, or nonsense such as empty output) the compaction still happens with a
deterministic stand-in: "Earlier messages are not shown. The task card lists what was done; use recall to look up
details." The run continues; the chat shows that the summary was skipped.

**Loop guard.** If the prompt still doesn't fit after a compaction (the request plus the newest step alone are too
big), or two compactions in a row happen with no completed step between them, the run stops with a notice instead
of compacting again: "This step doesn't fit in the context even after compacting. Raise the context length or start
a new chat."

**Editing and rerun.** Editing or rerunning a message that a compaction covers removes the compactions after that
point; the chat compacts again if it needs to.

**Images.** Compacted messages send no images (they already age out after two image messages); the summary input uses
their names and recognised text.

**Stop.** Stop during compaction ends the run and leaves the chat as it was before the compaction started.

### 4. The `recall` tool

- Searches this chat's full stored transcript — user messages, replies, tool calls and full tool results, and earlier
  summaries — for the given words; returns the best-matching snippets with their step number and time, within the
  tool result budget. Optional `step` argument returns that step's call and result in full (within budget).
- Plain text matching (case-insensitive terms, ranked by term hits and recency). No embeddings.
- Read-only on the chat's own data: no permission prompt, no taint (the text it returns keeps the untrusted wrapper
  its source had — a recalled web page is still labelled web content).
- Offered only once the chat has a compaction, so short chats pay no tokens for it. Its appearance changes the tool
  list, which happens only at a compaction, when the prompt is rebuilt anyway.

### 5. The `task_update` tool

- Arguments (all optional): `goal`, `plan` (the full list, each item text + status), `now`, `next`, `decision`
  (one line to append).
- Offered whenever tools are offered. Read-only for the outside world: no permission prompt.
- Its result is a one-line confirmation, not the card (the card is already in the prompt).
- Card text from the model is shown and sent as the model's own words, not as instructions from the user.

### 6. Slash commands

- Typing `/` as the first character of the composer opens a small list above it, filtered as you type; ↑/↓ move,
  Return or Tab picks, Esc closes. Each row shows the command and one line of help.
- A draft is a command only when its first word exactly matches a known command; anything else (for example a path
  like `/Users/…`) is sent as an ordinary message. A leading `//` sends a literal `/`.
- Commands run in the app and are never sent to the model.
- The set:
  - `/compact [hint]` — compact now (allowed between runs and while a run is waiting between steps); "Nothing to
    compact yet." for a short chat.
  - `/new` — new chat.
  - `/model [name]` — with a name, switch to the best match; without, open the model picker.
  - `/task` — open the card panel.
  - `/clear-task` — empty the card.
- Commands live in a registry so the skills stage can add its own.

### 7. What the user sees

```
┌ Task ▾  Fix the failing image tests · 3 of 7 done · next: rerun ToolTurnTests ┐
└───────────────────────────────────────────────────────────────────────────────┘
  ▸ web_read  llama.cpp/docs/multimodal.md          ✓
  ── Compacted · 14 earlier steps kept on the task card ·  Show summary ──
  ▸ read_file Sources/Engine/VisionSupport.swift    ✓
```

- The card is a one-line strip at the top of the chat, expanding to the full card (goal, plan checklist, now/next,
  decisions, facts) with editable fields. `/task` opens it expanded.
- The compaction divider is a notice-style line; "Show summary" expands the summary text. A skipped summary says so.
- While compacting, the status line reads "Compacting…" with the usual Stop.

### 8. Longer runs — the step limit is the user's setting

`ToolTurn.maxSteps` is a fixed 20 today, which ends a run long before compaction matters. The user asked for it to
be "something the user can decide in settings" (2026-12-09). It becomes an app-wide setting in the Settings window,
next to the permission settings: "Stop a run after [50] tool steps", with choices 20, 50, 100, 200 and "No limit".
Default 50. The notice uses the chosen number ("Stopped after 50 tool steps. Send a message to let it continue.");
"No limit" never shows it. A change applies from the next step of a running turn. Approval prompts still stop and
ask, as they do today, and the loop guard in §3 still stops a run that can't fit.

## Measurements the stage must report

- Per-step TTFT with and without the card (plain and hybrid model), cached prompt tokens per step.
- Compaction time on Nemotron 4B and Qwen3.6 at 8K (summary prefill + generation), and context freed.
- A live run: a multi-page research task on Nemotron 4B at 8K that compacts at least twice and finishes with the goal
  and plan intact (card checked after each compaction), plus `recall` used to fetch a detail from before the first
  compaction.
- Frame timing while compacting (the UI must not stall).

## Left to the builder

- Exact card text layout and wording inside the wrapper; exact summary instruction wording.
- The chat-file shape of `taskCard` and the `compaction` block (within the forward-compatible format).
- How `recall` ranks results, within the rules above.
- The card panel's layout details, within the sketch; MetalUI gaps go to the MetalUI session.

## Merging while MetalUI work is open (Claude's call)

Compaction, the card in the prompt, `task_update`, `recall` and typed slash commands need no new MetalUI. The card
panel (editable fields) and the command list (a popup above the composer) are built on MetalUI's existing `TextField`,
`TextEditor`, `Popover` and `AnchoredPresentation`. If either needs something MetalUI lacks, the gap is forwarded and
only that piece waits; the stage may merge with a read-only card strip and commands typed without the list, since the
card works without the user ever editing it. The missing piece is listed in the stage's follow-ups.
- How the prompt estimate is computed, as long as it is conservative and costs no engine round trip per step.

## Open risks

- A template that renders a trailing `user` card badly, or a model that replies to it. Mitigation: verify per
  template; the fallback position in §2.
- Summary quality on 4B models. Mitigation: the card carries the facts; `recall` covers details; a bad summary
  degrades to the stand-in, never to a lost goal.
- Hybrid checkpoint placement needs care in the engine; it has a measurement gate.
