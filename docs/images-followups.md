# Image input follow-ups

Everything deferred while building image input (attaching images, text recognition, vision models, the projector download
and `web_look`), grouped by area, one line each. Source: the image input ledger and the final review triage. Add issues
from the hands-on pass (`docs/images-hands-on.md`) at the end of the relevant section.

## 1. Deferred by the final review

- [ ] M4: the fit estimate ignores the projector. `FitEstimator.estimate` and `AppModel.estimate` don't count the roughly 0.9 GB projector plus about 0.6 GB of encoder buffers (measured: +502 MB eager on the 2B model, +594 MB after the first image). A tight Mac is told a vision model fits, then pays about 1.5 GB more on the first image. Add the projector's file size and an allowance when `projectorURL != nil`.
- [ ] M5: the original image is sent as-is when it already fits (`ImageIntake.swift`). A JPEG of 1,344 px or less with an EXIF orientation tag reaches mtmd/stb unrotated, and a format stb can't decode (CMYK or 12-bit JPEG) makes the engine throw "Couldn't read image" as -32003 on every send while the image is in the window. Always make the model copy through ImageIO as upright 8-bit PNG, or map engine image-read failures to the text path the way -32004 is mapped.
- [ ] M7: the token estimate assumes Qwen-style 28 px patches (`ImagePolicy.estimatedTokens`). A sibling `mmproj` of another family can cost far more (Pixtral: 16 px patches, no merge, about 3x), so the `ctx/8` cap would not hold. Have the engine report `mtmd_helper_get_n_tokens` per image, or enforce the cap in the engine and fall back to text.
- [ ] M2 late-text write-back: recognition that finishes after the send wait (3 s) is dropped (`ComposerModel`), so the model is told "[Text in image "<name>" wasn't read in time.]" and later turns never get the text. Write the text into the sent block through a `ChatSession` method and persist it.

## 2. Known OCR limits

- [ ] Code punctuation is approximate: a space inserted before `(` or after `:`, and a capital `K` read as `k`. A model that can see also gets the image, so it is not fooled; a text-only model reads what was recognised.
- [ ] The first recognition on a Mac can take minutes (23 to 153 s seen) while macOS sets up; a send waits at most 3 s.
- [ ] Not changed on purpose: no OCR tiling, the 1.5x upscale, the 1000 px floor, auto language (rulings P8, P13, 5b).

## 3. Test flake watch

Load-sensitive, not linked to the image work. Re-run once on a failure; any other failure is real.

- [ ] `DurabilityTests.theRecordsModelIsTheOneThatAnswered`
- [ ] `ToolTurnTests.stopWhileWaitingForTheEngineReturnsTheComposer`
- [ ] `SettingsWindowTests.failedWriteStillDecidesOnTheEdit`
- [ ] `SettingsWindowTests.rapidEditsCoalesceToTheLastValue`
- [ ] `PermissionsStoreTests` leaks `$TMPDIR/bismuth-perm-*` folders (stage 2 debt); delete them when you see them.

## 4. Follow-ups from the ledger triage

Chat file and storage (Tasks 1, 4):
- [ ] `knownBlockKeys` is a shared set; no test for `projectorPath` and `paths`.
- [ ] "Image N" repeats after a delete or a concurrent ingest (cosmetic name).
- [ ] A store write failure shows as `.unreadable` and is not logged (rare: disk full; wording only).
- [ ] The `typeHint` parameter is effectively dead (`imageExtensions` is used by `attach(files:)`).
- [ ] The 8.3 ms ticker bar may flake under load (test only).
- [ ] Abandoned-draft files of a saved chat stay until the chat is deleted (a never-saved chat is swept at launch).

Engine (Tasks 2, 3):
- [ ] Unused `usesMRope`; redundant SHA id; the M-RoPE precheck never fires; no generate-level no-projector test; Menlo fixture.
- [ ] Status 1 from an image chunk is ambiguous: it is mapped to failure (cache and checkpoint cleared), which is safe, but the user may see an error line instead of the context-full line. The clean split (`mtmd_encode_chunk` plus `mtmd_helper_decode_image_chunk`) is a small engine change.
- [ ] The `isImage: false` `mediaOutcome` branch is test-only (dead).
- [ ] The context-full check counts positions, not cells; the bad-projector live test loads on CPU. The noKVSlot catch covers it.
- [ ] A hybrid checkpoint off the `n_ubatch` boundary on new-image turns costs one extra pass; measure on Qwen3.6.
- [ ] Live `cached > 0` does not prove image reuse; an empty image id could match (make `""` never match); per-batch map allocation and an unreachable `return 0`; tok/s mixes units; the text-identity test reuses 0; a weak comment.

Recognition (Task 5):
- [ ] A lone "." merges into a row; no tight-spacing test; `warmUp` does not report success.
- [ ] `Task.detached` drops cancellation (bounded by the gate); fixture helper coupling.
- [ ] The gate test passes if the gate is skipped; white fill hides light text on transparent images (rare).

Projector download (Task 6):
- [ ] Loose name match; the architecture fallback is dead (one known projector).
- [ ] The download stream buffer is unbounded (about 900 MB worst case; a local SSD outpaces the network so it stays small). Add back-pressure, or write in the delegate.
- [ ] A late index failure after the rename self-heals on the next press; the size-only shortcut comment; the index read-modify-write is unlocked (one download per model).

Composer and intake (Tasks 7, 8):
- [ ] No test that a seen image with no text adds nothing.
- [ ] Dropped links get no MIME or status check, and the fetch loop runs per byte (off main, bounded at 20 MB). Check status and `Content-Type: image/*` first and read in chunks.
- [ ] An unbounded pending wait on a trickling fetch: give the fetch a 30 s resource timeout (a custom `URLSession`).
- [ ] `reserve()` during the send wait; misleading text with no attachment target; a silent drop of unknown extensions; an unscaled fallback if `modelCopy` fails.
- [ ] A loose over-cap test bound; `StubImageProtocol` statics (the suite is `.serialized`).

Thumbnails and views (Task 9):
- [ ] HStack indent; `thumbnailCacheKeepsForty` asserts constants; a convoluted assertion; `loadFull` has no stale guard (a stale full image shows the placeholder until reopened); the tooltip is only via `.help`.
- [ ] Dead `isCancelled` checks; fixed sleeps in tests.

`web_look` (Task 10):
- [ ] No page-moved test; the `imageForModel` doc note; an orphan JPEG on stop (deleted with the chat); the RED step was compile-only.
- [ ] Partial-resolve badges are all `seen`; look copies count toward the 50 MB trim; `generateParams` reentrancy; a check-then-send race on a file that vanishes (needs a hand-deleted file).

Lazy projector (Tasks 11, 11b):
- [ ] A repaired projector is not picked up until params change; the retry uses a turn step; no stop or mid-tool-turn tests; `failedFlag` visibility.
- [ ] The autopilot image hook can hang; the "chip added" label; `lastMediaMs`; `linesExact`; noisy perf lines; bench decode duplicate (dev and bench only).

Docs and live tests (Task 12):
- [ ] The badge uses `images.first`; no recognise-level hex test; index arithmetic.

## 5. From the fix-wave re-review

- [ ] The I3 regression test (`ProjectorTests`, cancel then restart) doesn't force the order that showed the bug, so it can pass against the old fixed `.part` path. Wait for the second download's first progress chunk, then cancel the first and await it, then await the second.
- [ ] The launch sweeps assume one app instance per data folder. A second instance (a dev build next to `build/Bismuth.app`, or `swift run` without `BISMUTH_DATA_DIR`) deletes the first one's in-progress `.part` file and its draft folders older than 60 s.
- [ ] I1 has no engine-level test: `VisionPromptTests` stops at the rendered prompt.
- [ ] Tool definitions (including MCP tool descriptions and schemas) are not neutralised for `<__media__>`. A tool description containing it would still break image sends on that model.
- [ ] `LiveToolTests.swift` (stage 2) still throws its own `Skip` as an Error, so a missing model fails the test instead of skipping it. Use `.enabled(if:)` as `LiveImageTests` now does.
- [ ] Hands-on watch: when a `web_look` is the newest image, the budget keeps it and can send the user's own multi-screenshot message as text mid-turn (ruling P15).
