# Stage 2 follow-ups

Everything deferred while building stage 2 (tools and permissions), grouped by area, one line each. Source: the stage 2
ledger and final-review triage. Add issues from the hands-on pass (`docs/stage-2-hands-on.md`) at the end of the
relevant section.

## 1. Before release

- [ ] Re-run the frame check (Task 16 Step 5) with the GPU idle. ComfyUI must not be running. Log GPU utilisation before launch. The last run failed strictly because of `nextDrawable` stalls under a foreign GPU job (R22).
- [ ] Run the Qwen3.6 live test once about 26 GB is free (skipped twice: 17 GB free, swap 2.7/4 GB).
- [ ] Do the hands-on pass in `docs/stage-2-hands-on.md`: full screen, cold-start activation with another app frontmost, Mission Control/Exposé/Dock list, Cmd-`, corner pixel, second display, left Dock (R11).

## 2. Security hardening

- [ ] `approvedLocalHosts` never expire within the browser's lifetime: scope them to the current top-level load (a cross-chat redirect into an approved local host is possible; needs a prior explicit local approval).
- [ ] A DNS timeout in the R21 local-address check runs the load instead of asking; make it ask.
- [ ] Unknown tool names fail open in `historyHasResult` (the taint history check); make them fail closed. Only matters after a tool rename.
- [ ] DNS rebinding, and page fetch/XHR to the LAN, are not covered by R21 (later stage).
- [ ] TOCTOU between the path check and the open in `read_file`; the opened path is the resolved one, and `O_NOFOLLOW` would close the gap.
- [ ] Hidden-text detection gaps: `visibleClone` fails open on a count mismatch; opacity, offscreen and `font-size:0` hiding are not detected.
- [ ] The google result-host regex matches `google.evil.com`; anchor it.
- [ ] `env -i` plus `setsid` escapes the process-group sweep (deliberate, stays sandboxed); the sweep also has no explicit uid filter (implicit via EPERM).

## 3. Correctness and robustness

Parser (Task 5):
- [ ] Qwen parameter scan is not bounded to `</function>`; hex-float coercion; trim; no O(piece) perf test.
- [ ] Implicit `</think>` reclassify drops consumed tool_call bytes from the thinking display.
- [ ] R18: a reply that is exactly one tool-shaped JSON block gets run as a call (narrowed to offered tool names).

Engine (Tasks 1, 2, 4):
- [ ] No present-`toolFormat` decode test; an unknown `toolFormat` throws (engine and app ship together, accepted).
- [ ] Strict `ToolStatus`/`PermissionLevel` decode: a future status would fail an old build's load.
- [ ] Tool-name escaping in the grammar assumes identifiers; no empty-tools or escape test.
- [ ] The GBNF grammar is rebuilt on every generate; the format probe renders twice and only probes a plain template.
- [ ] Grammar root allows one call then EOG, so multi-call replies need extra steps (plan-mandated).
- [ ] The lazy grammar trigger can fire inside `<think>` for hermes/generic thinking models; none in the library today, recheck when one is added.
- [ ] `qwenXML` is not exercised end to end by the fake engine (live tests cover it); the fake engine only speaks `.generic`.

Permissions and settings (Tasks 6, 12, 14):
- [ ] An unknown level or `searchEngine` raw value still sets the whole permissions file aside.
- [ ] The default home in decode ignores the store's home; pass it via `decoder.userInfo`.
- [ ] `denyList` callers must pass `BismuthPaths.dataDirectory(environment)`; easy to forget.
- [ ] Turn: the parser is on by default (Ask first + standard registry), so every reply's pieces go through `parser.feed`; measure (Task 16 found no cost on warm replies).
- [ ] An Always rule is stored even if Stop follows (intended: the user clicked Always).
- [ ] A failed block now persists if the reply then stops.
- [ ] Item 6 of the final fix wave (re-read current permissions for scopes after an approval) has no dedicated test.

Browser (Tasks 9, 10, 11, 16a):
- [ ] Mute pin is main-frame only: iframes and WebAudio are not muted (autoplay is blocked).
- [ ] A non-refusal `-999` waits for the timeout.
- [ ] Fallback search results are indistinguishable from real ones (no flag).
- [ ] Page parts cache is keyed by URL (SPA staleness).
- [ ] Same-URL same-document back waits for the timeout.
- [ ] A mismatched back returns the landed page title to the model (rare drift).
- [ ] Search sets links after an await, relying on lease serialisation.
- [ ] `HiddenBrowser` window: pin `isFloatingPanel`/`worksWhenModal` in a test; use `#require` instead of a force-cast; type `windowForTesting` as `NSPanel`.

Shell (Task 8):
- [ ] The sandbox profile is visible in `ps` argv.
- [ ] UTF-8 can be split at the output cut edges.
- [ ] `terminate()` runs a blocking sweep on the cooperative pool.
- [ ] Linux `CLOEXEC` in `GroupSpawn` is unverified.
- [ ] The credential-store deny-list (R12) cannot be overridden yet; tell the user when a read is refused for that reason.

File tools (Task 7):
- [ ] An empty file returns a "0 lines; offset 1 past end" error instead of an empty success.
- [ ] A trailing `\n` is kept on the last line of a file without a final newline.
- [ ] A large offset scans from the start (time unbounded, memory bounded).

App UI (Tasks 12, 13, 15):
- [ ] Rebuild test guards only the outer equatable.
- [ ] "Show all" lays out the whole result (bounded by the budget).
- [ ] The global-level label and badge can be stale until re-appear (Task 15 was to read `AppModel.permissionSettings.level` after the settings merge; check it is done).
- [ ] An evicted thumbnail shows a placeholder until re-appear.
- [ ] `onWait`/`onGranted` hop ordering is cosmetic.
- [ ] The "waiting" test is simulated.
- [ ] `DurabilityTests.theRecordsModelIsTheOneThatAnswered` flaked once (pre-existing).
- [ ] `stopWhileShellRunsKillsIt`: capture errno before `#expect`.
- [ ] The reopen test builds its record by hand, so the `permissionLevel` save path is less covered.

Settings (Task 14):
- [ ] `editDuringAlwaysRuleKeepsBoth` does not truly interleave (end-state only).

## 4. Performance and measurement

- [ ] `FrameRecord` should measure build from `drawableAcquired` to `paintEnd` and report `FrameTimingSample.drawableWait` separately. That field already exists in MetalUI; today `buildNs` starts at `buildStart`, which is before the acquire (`FrameTimingRecorder.swift:58`).
- [ ] Re-run Task 16 Step 2 on a release build (it ran on debug). Reword the attribution: the 15 ms slack exceeds the bar, so say "consistent with WebKit" and tighten.
- [ ] The perf-history headline should record max/fail count, not the median.
- [ ] "Spikes in encode" is unverified (the dumps were deleted).
- [ ] Pre-warm the tool prompt prefix at model load: the first reply costs +987 ms cold TTFT with tools (946 vs 36 prompt tokens); warm is +2.6 ms.
- [ ] Long replies (190 s, about 4.3k frames) showed build time growing to 59 to 73 ms; the diagnosis found no regression (same on master) and attributed slow frames to `nextDrawable` stalls. Confirm on a quiet GPU.
  - 2026-12-08 re-run (`stage2-comfy-idle`, 1bd1dd2 on MetalUI 973ecce1) with ComfyUI open but idle: four runs of about 3.2k–3.5k streaming frames each. The two runs that passed had 0 frames over budget; the two that failed had 1 and 3 (max 24.8 ms, p99 about 9.7 ms). No `nextDrawable` stalls and no build growth over the reply. The 4 slow frames were build time (15–23 ms), with the GPU at about 98% from inference throughout. So ComfyUI *generating* caused the earlier failure. Still open: those few 17–25 ms build frames, which the per-block markers (below) would attribute.

## 5. Tests to add

- [ ] No Kit-level R20 test (the exfil guard is only tested at policy level).
- [ ] No test that scopes are re-read after an approval.

## 6. MetalUI

- [x] Record 498: picker identifier on the title. When it merges, drop `.labelsHidden()` on the permission-level picker. Done: dropped; the title "Permission level" now shows left of the menu on the same row.
- [ ] MetalUI record 499 (`perf/drawable-backpressure`): skip a frame rather than block on `nextDrawable` while the GPU is behind, and add a `drawableSkips` count. Re-measure once it merges.

## 7. Rulings made during stage 2

One line each: what was decided and what it costs if wrong.

- R1: `SearchEngine` (duckDuckGo, brave, bing, google; default duckDuckGo) is declared in Task 1 so tracks B and C share it; Task 10 adds `resultsURL`. Cost: a trivial move.
- R2: Task 5 uses literal fixture strings, not Task 3 goldens, because the tracks are parallel. Cost: a format mismatch caught by the Task 12/17 live tests.
- R3: Task 8 reuses `ServerProcess`'s `posix_spawn` process-group launch (a small shared helper is allowed); no `ProcessGroup` type exists. Cost: a small refactor.
- R4: `Package.swift` conflicts between tracks are resolved at merge by keeping both edits. Cost: none.
- R5: `grammarParsesInLlama` goes in `BismuthEngineTests`, gated by `BISMUTH_LIVE=1`, because it needs llama. Cost: none.
- R6: `PermissionsStore` mirrors `SettingsStore` (actor, coalesced off-main writes); its API may be async. Cost: Tasks 12/14 adapt to async.
- R7: The deny-list is exposed once from `Scopes` for Tasks 7, 8 and 14. Cost: none.
- R8: Commit `Package.resolved` (first remote dependency) for reproducible builds. Cost: none.
- R9: `ToolContext` gains `dataDirectory`; `PathScope.check` takes work and data directories because the deny-list needs the data dir. Cost: a small signature change for Tasks 8/12.
- R10: WebKit linked into BismuthKit loads at launch; measured in Task 16 Step 1 (no launch cost, +1.6 MB idle). Cost: would have been lazy-loading.
- R11: The in-app throttling check (full screen, left Dock, second display) goes into Task 16 Step 2 and the hands-on doc, since `swift test` cannot prove it. Cost: found only by hand.
- R12: The deny-list is extended with credential stores (`.netrc`, `.npmrc`, `.pypirc`, `.git-credentials`, `.docker`, `.kube`, `.config/gcloud`, `.password-store`, shell histories, `~/Library/Containers`, Group Containers, Accounts, browser profiles), because the model must never use the user's accounts. Cost: the model cannot read those paths even when the user wants it, and it cannot be overridden yet.
- R13: Unique call ids per chat. Cost: none recorded.
- R14: Create `Work/<chatID>` before the first tool run. Cost: none recorded (now done inside `ShellTool`'s detached run).
- R15: The parser is owned by the turn and sees only visible text. Cost: none recorded.
- R16: User Deny returns "The user denied this tool call."; a policy deny returns its own reason (the plan conflated them). Cost: none.
- R17: Fix full-screen throttling now (Task 16a, `HiddenBrowser` window level and placement), because JS-heavy pages must finish. Cost: one more small task (done: full screen 0 to 62 fps).
- R18: `hermesJSON`/generic accept a whole-reply single JSON object (bare or one ```json fence) whose name is an offered tool, decided at flush. Cost: a coder answer that is exactly one tool-shaped JSON block gets run as a call.
- R19: A turn starts tainted when the history sent to the model holds any web tool result (page text must not steer the model into unasked tools). Cost: after browsing in a chat, non-read-only tools such as shell ask even under Always rules, below Full access.
- R20: (user chose "Ask after file reads") tainted plus a file or shell result in history makes `web_open`/`web_search` ask. Cost: more prompts in mixed browse and file chats.
- R21: (user chose "Block unless asked") `web_open`/`web_follow` to localhost, `.local` or private IPs ask below Full access; redirects and subframes to local literals are refused. Cost: local dev-server browsing always asks.
- R22: Merge stage 2 despite the Step 5 strict FAIL, because the failure is pre-existing and environmental (`nextDrawable` backpressure from a foreign GPU job). Cost: a real long-reply regression could hide under the noise; mitigated by the quiet-GPU re-run and the MetalUI request.
- Unnamed, Task 4 (plan-mandated): the grammar root allows one call then EOG. Cost: multi-call replies need extra steps.
- Unnamed, Task 4 (plan-mandated, deferred): the lazy trigger can fire inside `<think>` for hermes/generic thinking models. Cost: a thinking generic model could lock into a call mid-thought.
- Unnamed, Task 11: `onWait` stays chat-level, since tool calls per chat are sequential. Cost: wrong if calls ever run in parallel within a chat.
- Unnamed, Task 17: the scoped re-review of fix round 1 is folded into the final whole-branch review. Cost: if wrong, caught at the final review anyway.
- Unnamed, final review: the parked `approvedLocalHosts`, DNS-timeout and unknown-tool-name items are real but deferred (section 2). Cost: rare; needs a prior local approval or a tool rename.
