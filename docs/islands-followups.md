# Islands follow-ups

Everything left open after giving Bismuth the island look. Add issues from the hands-on pass (`docs/islands-hands-on.md`) at the end.

## Measurements

Measured 2026-12-12 on the Task 6 speed check: Nemotron 3 Nano 4B Q4_K_M, one 300-word reply (about 10 s of streaming), 60 Hz display, screen unlocked, ANECompilerService 0%, no Comfy window, release builds from `scripts/bundle-macos.sh`, 1-minute load average 1.3 to 2.2 before each frame run (5-minute 2.6 to 4.2), each run under `gpu.lock`, order master, on, off, off, on, master. Master is b2e68e6; branch is 537cfe4.

| Variant | Frame runs (over budget / streaming frames) | Max frame ms | p50 / p99 ms | Idle CPU (30 s, app + helper) | Footprint after stream (app + helper) |
|---|---|---|---|---|---|
| master | 1/443, 0/456 | 25.7, 11.3 | 6.6 / 10.5, 6.0 / 9.0 | 0.27% (1 run) | 535, 544 MB |
| branch, Glass on | 0/490, 2/431 | 9.6, 191.3 | 6.1 / 8.2, 6.4 / 10.2 | 0.30% (1 run) | 679, 581 MB |
| branch, `BISMUTH_GLASS=0` | 1/1609, 1/419 | 24.0, 229.7 | 7.2 / 9.4, 6.1 / 9.2 | 0.50% (1 run) | 536, 596 MB |

- Gate not met on a strict reading: Glass on had 0 frames over budget in run 1 and 2 in run 2 (one 19.8 ms, one 191.3 ms build frame 33 ms later). The same kind of single build hitch (24 to 230 ms, no drawable skips, encode under 2 ms) also appeared on master (25.7 ms) and on the branch with Glass off (24.0 ms and 229.7 ms), so it is not specific to glass; p50 and p99 are the same within noise across all three. The controller decides what to do (re-run, blur change, or accept).
- Frame time is build plus encode; the bench's analyzer reports p50, p99 and max, not p95, and no `drawableSkips` line.
- Typing latency: no composer typing or keystroke latency measurement exists in `bismuth-bench` or the tests, so it was not measured (the Glass-off within 2 ms p50 gate is open).
- Footprint is the last `footprint` sample (every 2 s) of the app plus its engine helper before the app quit after the reply; model weights are mapped and not counted. Run-to-run spread is about 50 MB, larger than the master/branch difference, except one Glass-on run at 679 MB.

## Deferred

Review minors, copied from the task ledger.

- Task 1: minor (deferred): appearance init copies field by field; appearance not `private(set)` (cheap: protects the `glass && glassEnabledAtLaunch` invariant; no outside writer exists); relaunch assertion depends on the environment; no RED evidence (process). First-frame glass default carried to Task 3 (done: `adoptSavedGlass` runs before `App()`).
- Task 2: minor (deferred): `backdropsAreSkippedWhileTheStyleHolds` checks `==` only (rename to `...EqualWhileTheStyleHolds` or add a build counter); loose clip assertion.
- Task 3: minor (deferred): titleLightsSpacer test restates the formula (use a literal); loose >= inset checks; TitleIsland == app-only needs a comment; no RED evidence.
- Task 3: minor (deferred): statusTextShrinksBeforeTheModelName passes without layoutPriority(1). Hands-on must carry the real hide/show (orderOut) check.
- Task 4: minor (deferred): cardsUseTheCardFill light+glass-on only (fragile vs islandFill); composer box/slash list cardFill unasserted; stale "Adapted from Alloy" SHAs in ChatView/ComposerView/Equatables; viewport ends 11pt above bar's bottom; transcript test name overstates.
- Task 5: minor (deferred): nested VStacks/indent in SettingsWindow; clear strip background unasserted; barIsSolid hardcodes light controlFill; contrast of text on glassRim selected tab unmeasured (final review).

Final-review minors that can wait:

- `statusTextShrinksBeforeTheModelName` passes without `layoutPriority(1)`: use a long model name plus a long status together, and add a `model-settings` width check at 700.
- Decide whether Alloy's 82 pt lights reserve should close up in full screen (`titleBarInsets.top == 0 ? gutter : titleLightsSpacer(...)`); the spec says "same look as Alloy", so it stays for now.
- `start()` writes `appearance.glass` unconditionally (guard with `if appearance.glass != g`); `setGlass`'s `await MainActor.run` is redundant, and a save failure lands in `settingsSaveError`, shown in the model-settings UI.
- The transcript keeps its 11 pt top inset when the task strip shows (`ChatView.swift:124`): inset only when the transcript is the island's first child.
- Stale "top bar" wording in comments: `ModelPickerView.swift:4,86`, `ModelSettingsView.swift:4`, `ToolBlockView.swift:176`, `AppModel.swift:47,664`, `main.swift:13`.
- Inconsistent island identifiers: `island.title`/`island.sidebar`/`island.chat` vs `island-settings`/`island-settings-title`.
- Perf watch for Step 2: the composer bar's `.thickMaterial` samples the scrolling transcript each streaming frame (fallback `.medium`); the chat island's rounded `clipShape` over the transcript; `PillButtonStyle` on Attach/Send is rebuilt per keystroke (counts toward the Glass-off typing gate).
- Contrast, measured at the final review (all pass 4.5:1): the unselected Settings tab ink (textPrimary at 0.64) is the tightest at 4.87:1 in light mode over a black desktop; the selected tab text on glassRim is 11.3-11.6:1 light and 8.3-8.6:1 dark.
