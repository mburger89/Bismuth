# Stage 1 follow-ups

Everything deferred while building stage 1, grouped by area, one line each with why it matters. Items marked (user) need
a decision from the owner. Add issues from the hands-on pass (`docs/stage-1-hands-on.md`) at the end.

## Open decisions (user)

- [ ] (user) Import Qwen3.6-35B-A3B into LM Studio (`lms import`, writes to the LM Studio store) for a head-to-head: today Bismuth has no LM Studio comparison for the hybrid MoE model, only Bismuth-alone numbers.
- [ ] (user) Re-measure the head-to-head on a quiet machine: every run so far had load average 3 to 12 from other sessions, so the TTFT and tok/s margins (+/- 3%) are provisional.

## Fit-badge results (2026-12-07, ctx 8192, f16 KV)

Bismuth estimate (GGUFReader + FitEstimator) against `lms load <key> --estimate-only -c 8192`. Only Nemotron is in LM Studio's library, so it is the only model with a reference.

| Model | Bismuth total | LM Studio estimate | Difference | Within 15% | Badge shown |
|---|---|---|---|---|---|
| NVIDIA Nemotron 3 Nano 4B Q4_K_M | 3.77 GiB (4,045,032,448 B) | 3.07 GiB | +22.7% | no (fail, conservative side) | fits |
| Qwen3.6-35B-A3B UD-Q4_K_M | 23.0 GiB (24,693,430,560 B) | not in LM Studio | n/a | n/a | fits |
| Qwen3.8-27B OBLITERATED Q4_K_M | 18.7 GiB (20,065,485,856 B) | not in LM Studio | n/a | n/a | fits |
| Inkling 2 Mini | 10.1 GiB (10,812,575,328 B) | not in LM Studio | n/a | n/a | fits |
| Qwen2.5-Coder 7B | 5.8 GiB (6,226,577,920 B) | not in LM Studio | n/a | n/a | fits |

Reading: Bismuth over-estimates Nemotron by 0.70 GiB. Its fixed 512 MiB slack and 512 MiB compute buffer are 1 GiB of the total; without the slack the
difference is +6.5%. Over-estimating is the safe direction and the verdict (fits) is the same, but the 15% bar is missed on small models where the fixed
terms dominate. Follow-ups: [ ] shrink or scale the fixed slack with model size (or compare after a real load, using the engine's reported buffer sizes);
[ ] get LM Studio references for the other models once they are importable (see decisions). Verdicts used this Mac's real GPU working-set limit.

## Hands-on smoke (autopilot on the bundle, 2026-12-07)

- Nemotron 4B: pass. App exited 0, reply saved (1,854 chars), no leftover processes. Streaming window 415 frames at 60 Hz, 0 over budget, max 5.0 ms, p99 2.65 ms.
- Qwen3.6-35B-A3B: first run with a 300-word prompt hit my 400 s limit while the Mac swapped hard (swap rose to 27 GB with other sessions running; frames show 23 s, 39 s and 40 s stalls caused by memory pressure, not the UI), so it ended with thinking only. Second run with a two-sentence prompt: pass. Exit 0, reply saved (thinking 1,568 + answer 270 chars), no leftover processes, load 66 s, streaming 408 frames, 4 over budget (max 71.6 ms build spike mid-reply, p99 7.8 ms).

## Engine

- [ ] Cancel clears a valid prefix cache: the next turn re-decodes the whole prompt (slower follow-up after Stop).
- [ ] Cancel-before-register race and a leaked pending id on bad params: rare, but can leave a stuck request.
- [ ] Late `chat.cancel` leaves the id in the fake engine's CancelSet; the fake is more permissive than the real engine in places (tests can pass where the real engine would not).
- [ ] `parse_special` on user text is a template-injection surface (plan-mandated): a user can type special tokens; decide whether to escape them.
- [ ] `contextLength` 0 means the full trained context; the UI always passes a value, but a direct caller could allocate a huge KV cache.
- [ ] `lastLevel` in the llama log callback is unsynchronized: worst case a mislabeled log level.
- [ ] Hello timeout is 10 s: a slow cold start on a busy machine could be reported as a dead engine.
- [ ] The fake sleeps before exit and a one-year timeout in JSONRPCConnection differ from the real no-timeout behaviour; align them.
- [ ] Tests: `liveCancelThenFollowUpReusesPrefix` does not discriminate on hybrid models; `liveExitsCleanlyOnEOF` can flake on partial reads; the stop-during-spawn test is probabilistic; the truncated-GGUF test prints llama stderr noise.

## Core data

- [ ] `ModelCatalog`: mtime is ignored when reusing the cache (a replaced file with the same size keeps stale info); a mid-scan unplug can overwrite the cache with fewer entries.
- [ ] `ModelCatalog`: a `*.gguf` directory marks its root failed on every scan; Ollama partial failures do not mark the root failed; a header failure overwrites cached info; an empty mount point looks like an empty library.
- [ ] `ModelCatalog` offline detection for non-canonical `.folder` roots (`/var` vs `/private/var`).
- [ ] GGUF reader: nested arrays throw `.truncated` (mislabeled), no hostile-length tests, digest is not validated, unused `fileManager` parameter, an array allocation per read.
- [ ] `FitEstimator`: KV cost is over-counted for sliding-window and hybrid models (only attention layers hold KV); also the fixed slack issue above. Overflow clamp has no boundary tests.
- [ ] Search is not resident: every query reads chats from disk; build a resident index before the chat count grows (also measure the double `RawJSON` decode at launch with about 1000 chats).
- [ ] `RawJSON` turns `1.0` into `1`; the case-sensitive `-of-` split-GGUF match misses upper-case names.
- [ ] Settings merge cannot remove a key (latent); anchor-dropped unknown blocks are deleted without an aside copy (as ruled).
- [ ] `ThinkingSplitter`: `trimLeading` stays armed across a following think block; an orphan `</think>` in a non-reasoning reply that mentions it is misread as reasoning.
- [ ] Edit and rerun destroy the replaced turns with no history; keep a revision trail (memory stage).
- [ ] `ISO8601DateFormatter` was created per call (now cached; the thread-safety comment is soft): confirm under load.

## App / UI

- [ ] M2: quit gives no feedback while the app waits (up to 2.5 s) for the engine to stop.
- [ ] M6: the message editor has no keyboard shortcuts for confirm and cancel.
- [ ] M7: truncating later messages on edit has no confirmation.
- [ ] M9 and M11 from the final review (minor polish items not itemized in the ledger): re-read the final review notes before the next UI batch.
- [ ] Autosave builds a snapshot on the main actor every 2 s (cost grows with chat size) and the sidebar redraws every 2 s while streaming.
- [ ] Stop during a load only gives feedback; it does not cancel the load.
- [ ] An error notice is persisted into the chat file and shows again after relaunch.
- [ ] `ensureLoaded` can act on a stale target (re-read `currentModel` in the drain loop); a repeated select queues a duplicate load; duplicate detached store builds.
- [ ] Autopilot dev hook: silent when there is no current chat and has no timeout on the generating poll.
- [ ] `.assistantText` spacer branch is dead; `NoticeRow` wrapping of long errors is unverified; `ChatColumn.init` mutates `host.ui.composer.host`.
- [ ] Qwen3.6 streaming has occasional 50 to 70 ms build spikes mid-reply that are unattributed: add per-block frame markers to find the cause.
  - 2026-12-08 re-run with MetalUI #510 work counters, on Nemotron 4B because there wasn't enough memory for Qwen. With `METALUI_TRACE_RETAINED=1` on, 26–35 frames per run took 43–82 ms; the time went to the trace's own symbol lookup (`RetainedTrace.writerCause`), and those frames' work counters matched a normal fast frame's. With the retained trace off: 0 over budget, p99 5.1–5.6 ms. Reported to MetalUI. Still to do: re-measure Qwen on a quiet machine with only FrameTiming on, and never use the retained trace for timing.
- [ ] Hands-on pass findings go here.

## Bench / perf

- [ ] Load time is not comparable between Bismuth and LM Studio in `bismuth-bench` and is not in the verdict.
- [ ] Bench runs Bismuth first (thermal order effect) and uses a crude token estimate.
- [ ] A signal while an `lms` child runs can leave the model or server loaded; possible double `client.stop`; cleanup is registered even without `--lmstudio`.
- [ ] Bench should print `cachedPromptTokens` and assert it is small, and the pooled frame-analyzer rows duplicate the slow-frame list (ordinal is by `startMs`).
- [ ] Linear `ChatLog.append` depends on optimizer behaviour; `ChatLogPerfTests` (BISMUTH_PERF=1) is the guard, run it in the perf routine.
- [ ] Re-run the whole head-to-head on a quiet machine (see decisions); also run the Qwen3.6 vs LM Studio comparison after the import.
- [ ] Memory pressure: loading the 35B model on a busy 32 GB Mac pushed swap to 27 GB and froze the UI for tens of seconds; consider warning in the picker when free memory is short.

## Packaging / distribution

- [ ] M10: no LICENSE, third-party notices (llama.cpp is MIT and needs its notice) or app icon: required before any distribution.
- [ ] `bundle-macos.sh` has no `pipefail`, does not assert that MetalUI's resource bundle is present, and the bundle test leaves `build/bundle-scratch` and does not assert that the UI binary has no llama link.
- [ ] No notarisation or DMG (stage 1 signs ad hoc, or with `BISMUTH_SIGN_IDENTITY`).
- [ ] Tracked planning docs under `docs/superpowers` contain home paths (ruling R8): scrub before any public push.

## MetalUI (forward to the MetalUI session)

- [x] No built-in fenced-code highlighter: resolved by MetalUI's `BasicCodeHighlighter` (3e5bf07a, with #507 fence streaming); fences use it via `bismuthCodeHighlighter`.
- [x] No `.sheet(isPresented:)` / `.sheet(item:)`: resolved by MetalUI `.sheet` (1bc6115c); the "Needs higher GPU limit" explanation is now a `.sheet(item:)`.
- [x] `.popover(...)` cannot be chained twice on one element: resolved by MetalUI popover chaining (9d5b51e4). Bismuth's picker and settings popovers stay on their own buttons, which is the natural layout.
- [ ] Per-block frame markers or build attribution in the frame timing dump would let spikes be traced to a view.

## From the final re-run (2026-12-07)

- [ ] Bench verdict uses exact `>=`: Nemotron printed FAIL on a tok/s tie (42.61 vs 42.61). Compare within a stated tolerance.
- [ ] Qwen3.6 "prompt tok/s" reads ~22.8k while TTFT is ~512 ms for ~510 tokens: the prefill rate looks computed over cached/uncached tokens wrongly. Fix the metric.
- [ ] Frame dump has only five markers; add per-block markers (block closed, fence opened, table opened) so a slow frame can be tied to what changed.
- [ ] Qwen3.6 vs LM Studio: hard-linked into `~/.lmstudio/models/unsloth/Qwen3.6-35B-A3B-GGUF/`, but LM Studio's daemon hasn't rescanned, so `lms ls` doesn't list it. Rescan (restart LM Studio), then `bismuth-bench run --lmstudio --lmstudio-model <key>`.

## From the fence-highlighter re-run against MetalUI #507 (2026-12-07)

- [ ] `swift build -c release --build-tests` fails ("unable to resolve module BismuthCore") without `-Xswiftc -enable-testing`. Document or fix.
- [ ] With `-c release -Xswiftc -enable-testing`, 44 BismuthKitTests fail on both MetalUI master and #507, for example topBarShowsPickerAndLoadState and tooBigModelRowIsDisabled. The debug run of the same master passes all 123. Find out why release breaks them.
- [ ] Fence highlighter, 100 KB fence, p95 is about 6.6 ms per token and the worst token about 20 ms. The remaining cost is MetalUI replaying the paint of unchanged chunks. Re-measure if MetalUI changes that.
