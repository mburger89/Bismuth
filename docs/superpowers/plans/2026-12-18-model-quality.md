# Models Run as Well as in Unsloth Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The same model file runs in Bismuth as well as in Unsloth Studio. Models see the pictures they read, with the
image tokens their projector needs. Each model gets its family's recommended sampling (or its file's), with a presence
penalty, and switches sets with Thinking. A new model starts at the largest context that fits, up to 32,768. Reasoning
is kept between the tool steps of a turn. The task card rides in the newest tool result, so the user's message stays
the last user turn. The card also tells the model how full its context is.

**Architecture:** The tool-images design comes first, as the reused tool-images plan (Tasks 1 to 7). The engine sets
the projector's image-token minimum and reports what each picture really cost (Task 8). A shared `ModelFamily`
recognises a model from its architecture, its names and its template (Task 9). A pure `RecommendedSettings` resolves
each setting from, in order, a custom flag, the family table, the file's keys and today's defaults. Context comes from
a fit rule over `FitEstimator` (Tasks 10 to 12). `AppModel.modelSettings(for:)` returns the resolved settings
everywhere (Tasks 13 and 14). Reasoning goes to the template as `reasoning_content` (Task 15). The card always takes
the renderer's `.appendedToLast` path (Task 16), then gains a context line and mark notes (Task 17). A scripted
side-by-side run closes the batch (Task 18).

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, swift-jinja (prompt rendering), llama.cpp b13468 (mtmd,
sampler chain), mlx-swift-lm (`GenerateParameters`), BismuthWire (shared with the phone), SwiftUI (phone, the
BismuthMobile repo).

**Spec:** `docs/superpowers/specs/2026-12-18-model-quality-design.md` (approved 2026-12-18, with its "Rulings after the
builder check"), `docs/superpowers/specs/2026-12-18-tool-images-design.md` (approved 2026-12-18) and
`docs/superpowers/specs/2026-12-18-context-awareness-design.md` (approved 2026-12-18). Tasks 1 to 7 reuse
`docs/superpowers/plans/2026-12-18-tool-images.md`, Tasks 1 to 7. Executors of those tasks read that plan's task text
as well as this plan's refinements.

## Global Constraints

- **Build order.** This batch builds after `feat/loop-guard` merges into master, and before effort levels
  (`2026-12-18-effort-levels.md`). Feature branch `feat/model-quality` from that merge; the phone branch
  `feat/model-quality` in BismuthMobile. The effort plan adopts `ModelFamily` (Task 9), `GenerateParams.preserveThinking`
  and the render parameter order (Task 15), and `RemoteProtocol.version = 4` (Task 1), as listed under "For the plans
  that follow".
- **No steering.** Sampling values, context length and reasoning passed back are not prompt text. `NoContentSteeringTests`
  stays green. In this plan its allowlist loses one frame, `card: plan nudge` (Task 16), and gains exactly two, the
  context line and the mark note (Task 17). No other allowlist edits. The model's reasoning is the model's own words,
  allowed without a frame like its replies.
- **Values the user changed by hand are never overwritten.** Only **Use recommended** resets them.
- **Sampling values come only from the table below**, each with its source. Bismuth uses Unsloth's published values as
  facts and does not copy Unsloth's code.
- Copy, verbatim from the specs: `Recommended for <family>` (for example `Recommended for Qwen4 (thinking)`),
  `From the model file`, `Custom`, `Use recommended`, the context line `Context: 18,400 of 32,768 tokens used (56%).`
  (numbers vary), the mark note `[Bismuth: context 85% full; older steps will be compacted at 100%.]` (70, 85 or 95).
  The tool-images copy is as listed in that plan's Global Constraints. Copy this plan decides (R2): the slider label
  `Presence penalty`, the suffix ` (no thinking)`, and the family display names in Task 9.
- Context: a new model's default is the largest step that fits (`FitEstimator` verdict `.fits`). The steps are 8,192,
  16,384 and 32,768, plus the trained length when it falls between them. It is capped at the trained length and at
  32,768. It is never below 8,192, or below the trained length when that is smaller.
- `RemoteProtocol.version = 4`; `phoneVersions = 2...4` (Task 1). Sampling stays off the phone and terminal wire.
- `ComposerKeystrokeCostTests` budget of 47 element requests per keystroke holds for an empty chat and with a
  resolved-settings model chosen.
- Tests never touch the user's settings, models, home folder, Keychain, zsh or the real engine. They use the fake engine
  as `ToolTurnTests` does, temp dirs, `MemorySecretStore` and `ScriptedPtySpawner`. Test images and GGUF/MLX fixtures are
  made in code. Live tests stay gated as today.
- Never write another app's config or model library (Unsloth Studio, LM Studio, Ollama, Hugging Face cache). Model files
  are read in place.
- Every build and test goes through the shared build lock, with focused filters and at least 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter "<X>"`. The wire package and the phone kit run the same way,
  with `--package-path` or from their folder.
- Worktrees go in the usual worktrees folder, `worktrees/bismuth/quality-<n>`. The phone works in
  `worktrees/bismuthmobile/quality-7`, with `BISMUTH_WIRE_PATH` pointing at the feature branch's `Packages/BismuthWire`.
- No bare `git stash`. Never commit `.superpowers/`. MetalUI gaps go to the MetalUI session and are not worked around.
  No private paths or session links in committed text.
- Commit trailers: the session's standard co-author trailers.

## Sampling table

The values are temperature / top_p / top_k / min_p / presence, with top_k 0 meaning off (Unsloth's -1). Sources are in
github.com/unslothai/unsloth at commit `075885c2ddf7dd2ed868a36213759bbb9f173432`:
- **[J]** `studio/backend/assets/configs/inference_defaults.json`
- **[Q]** `studio/frontend/src/features/chat/utils/qwen-sampling-table.ts` with `_QWEN3_THINKING_SAMPLING` in
  `studio/backend/utils/inference/inference_config.py`
- **[D4]** unsloth.ai/docs/models/qwen4

Spec ruling 5: where code and docs disagree, the code wins.

| Family | Thinking on | Thinking off | Source |
|---|---|---|---|
| Qwen2.5 | 0.7 / 0.8 / 20 / 0 / 0 | same | [J] |
| Qwen3 (also Coder, Next, VL) | 0.6 / 0.95 / 20 / 0 / 0 | 0.7 / 0.8 / 20 / 0 / 0 | [Q] |
| Qwen3.5, Qwen3.6, Qwen3.8 | 0.6 / 0.95 / 20 / 0 / 1.5 | 0.7 / 0.8 / 20 / 0 / 1.5 | [Q] (presence in both modes); [J]; ruling 5 over the Qwen3.6 doc page |
| Qwen4 | 1.0 / 0.95 / 20 / 0 / 0 | 0.7 / 0.8 / 20 / 0 / 1.5 | [Q], [D4] |
| Qwen4, file type IQ1_S (24), IQ1_M (31) or IQ2_XXS (19) | as Qwen4, but min_p 0.01 and presence 1.5 | same change | [Q], [D4] |
| Gemma 2, Gemma 3, Gemma 4 | 1.0 / 0.95 / 64 / 0 / 0 | same | [J] |
| gpt-oss | 1.0 / 1.0 / 0 / 0.01 / 0 | same | [J] (the docs' min_p 0.0 loses, ruling 5) |
| DeepSeek R1, DeepSeek V3 | 0.6 / 0.95 / 0 / 0.01 / 0 | same | [J] |
| DeepSeek V4 | 1.0 / 1.0 / 0 / 0 / 0 | same | [J] |
| Llama 3 (3, 3.1, 3.2, 3.3) | 1.5 / 0.95 / 0 / 0.1 / 0 | same | [J] |
| Llama 4 | 1.0 / 0.9 / 0 / 0.01 / 0 | same | [J] |
| Inkling 2 | no set (file keys, else today's defaults) | | — |
| Today's defaults (no family, no file keys) | 0.7 / 0.95 / 40 / 0.05 / 0 | same | `ModelSettings.swift` |

The presence penalty covers the last 64 tokens, llama-server's `repeat_last_n` default
(github.com/ggml-org/llama.cpp `tools/server/README.md`). Repetition penalty stays off, as Studio never fills it ([J]).

## Rulings made while planning

- **R1 How a family is recognised: `ModelFamily.of(architecture:names:template:)`** (Task 9). Each input is normalised:
  lowercased, with `_ - . ` and space removed and a trailing `text` dropped. So `qwen3_5_moe` becomes `qwen35moe`,
  `gemma3_text` becomes `gemma3`, and `Qwen3.6-35B-A3B` becomes `qwen3635ba3b`. Rules are checked first to last:
  1. A name containing `deepseekr1` gives DeepSeek R1, whatever the architecture (distills).
  2. Architecture: `qwen2`, `qwen2vl`, `qwen25vl` with a name containing `qwen25` → Qwen2.5 (else none). `qwen3`,
     `qwen3moe`, `qwen3next`, `qwen3vl`, `qwen3vlmoe` → Qwen3. `qwen35` and `qwen35moe` give Qwen3.8 when a name contains
     `qwen38`, Qwen3.6 when it contains `qwen36`, else Qwen3.5. `qwen38`, `qwen38moe` → Qwen3.8 (MLX). `qwen4`,
     `qwen4exp` → Qwen4. `gemma2` → Gemma 2. `gemma3`, `gemma3n` → Gemma 3. `gemma4`, `gemma4v`, `gemma4unified` →
     Gemma 4. `gptoss` → gpt-oss. `deepseek2`, `deepseek3`, `deepseek32`, `deepseekv2`, `deepseekv3` → DeepSeek V3.
     `deepseek4`, `deepseek41`, `deepseek4v`, `deepseek41v` → DeepSeek V4. `llama` with a name containing `llama3` →
     Llama 3 (else none). `llama4` → Llama 4. `inkling2`, `inkling2v` → Inkling 2.
  3. A template with both `<|content_thinking|>` and `<|content_invoke_tool_json|>` → Inkling 2 (the
     `ToolFormatDetector` markers, as effort-levels R3).

  The names are GGUF `general.name` and the entry's display name (the file or folder name). The architecture names were
  checked against the strings in the llama.cpp b13468 build Bismuth links, and the MLX names against
  `MLXFolder.supportedModelTypes`. `AppModel` caches the family per model id and clears the cache where `models` is
  assigned.
- **R2 Settings layout.** At the top of the sampling group sit a source line (12 pt, `.mutedInk`, id `sampling-source`)
  and a `Use recommended` button (id `use-recommended`) on one row. The line reads `Custom` when any sampling field is
  custom. Otherwise it reads `Recommended for <family>`, `From the model file`, or nothing (today's defaults). The family
  label adds ` (thinking)` or ` (no thinking)` only for families whose two sets differ (Qwen3, Qwen3.x, Qwen4).
  `no thinking` is the words Thinking off already uses. The button is disabled when nothing is custom. It clears every
  custom flag, sampling and context length, so the model goes back to all recommended values; a context change applies
  at the next load, as the panel already says. `Presence penalty` is a slider (0 to 2, step 0.05, id
  `presence-penalty`) after Min P. There is no per-field marker. Setting a slider, the Top K stepper or the context
  picker marks that field custom. Thinking, KV cache and the system prompt are never custom-tracked.
- **R3 Custom flags, and settings from older builds.** `ModelSettings.custom: Set<SettingField>?` is saved with the
  settings. An entry written by an older build has no key (nil). Its flags are worked out when it is read: a field is
  custom when its saved value differs from the old default (0.7 / 0.95 / 40 / 0.05; context `min(8192, trained)`). The
  set is written back at the next save. Nothing is rewritten at launch, so there is no migration (ruling 2), and a value
  the user changed before this build is kept (non-goal 4).
- **R4 Resolution happens on every read.** The store keeps what was saved. `AppModel.modelSettings(for:)` returns
  `RecommendedSettings.resolve(...)`: custom fields as saved, other sampling fields from the recommended set for the
  saved Thinking value, and a context length that is not custom from the fit rule. So a Thinking switch is not a custom
  change and moves only the fields that are not custom. A budget re-check or a KV change can change the resolved
  context, which applies at the next load (`isCurrentlyLoaded` compares load params as today).
- **R5 Fit rule.** `RecommendedSettings.fitContext` uses `FitEstimator.estimate` (or `estimateMLX`) at the saved KV
  cache type and takes the largest step with verdict `.fits`. It never takes `.fitsIfLimitRaised`, so a new default
  never asks for the limit sheet. With no info it gives `ModelSettings.defaultContext(trained: 0)`. The engines'
  "no particular context" fallback (`defaultContext`) is unchanged.
- **R6 File keys.** GGUF: `general.sampling.temp`, `.top_p`, `.top_k`, `.min_p` (the keys b13468 defines; it has no
  presence key). MLX: `generation_config.json` `temperature`, `top_p`, `top_k`, `min_p`, `presence_penalty`. A key out
  of range is dropped on its own. The ranges are temperature 0 to 2, top_p and min_p 0 to 1, top_k 0 to 1000 (a
  negative top_k means off, so 0), and presence 0 to 2. The catalog's cached GGUF info is re-read once
  (`ModelCatalog.lazyScanVersion` goes to 3). MLX folders are read at every scan already.
- **R7 Image-token minimum per projector.** llama.cpp b13468's `mtmd_context_params` has `image_min_tokens` (default:
  from the projector's metadata), and the library warns "Qwen-VL models require at minimum 1024 image tokens to function
  correctly on grounding tasks". `ProjectorTokens.minimumImageTokens(projectorType:)` gives 1,024 for the projector
  types `qwen2vl_merger`, `qwen2.5vl_merger` and `qwen3vl_merger` (GGUF key `clip.projector_type`), else nil (llama.cpp's
  own default). `VisionSupport` sets it, and `LoadResult.imageMinTokens` reports it from the header read at load.
- **R8 What a picture costs (spec ruling 6).** The engine reports the KV cells each image took
  (`GenerateResult.imageTokens`). The app keeps them per sent path until the next load. Before a path is measured, a
  user image costs `max(estimate, minimum)` and a tool picture `max(2308, minimum)`; 2308 is the estimate for a
  1,344 × 1,344 picture. Pictures stay pictures newest first while their total stays within half the context; the
  newest always stays. The two-message cap (`ImagePolicy.imageMessageCount`) goes. Older pictures fall back to text as
  today.
- **R9 Reasoning.** `reasoning_content` is passed on every assistant message after the newest user block (the current
  turn), whatever the template (spec ruling 4); a template that does not read it renders as before. `preserve_thinking`
  is set to true only when the model's family has `preservesThinking` (Qwen3.8, Qwen4) and the template text contains
  `preserve_thinking`; otherwise it is left undefined. Earlier turns' reasoning is never passed, so preserve mode keeps
  the current turn's reasoning only, as the spec's goal 4 says. If a render with either variable throws, the renderer
  renders once more without both, so it never falls to legacy or ChatML.
- **R10 Card placement (spec ruling 3).** `PromptRenderer.render(card:)` always appends `"\n\n" + card` to the last
  message, which is the newest tool result or the user's message before any tool step. Only when there are no messages
  does the card become its own user message. `CardPlacement`, the probe's card step and its texts go. The hybrid
  checkpoint stays correct: `stablePrefix` is the text shared with the card-less render. That text now ends inside the
  last message, before the card, and is a prefix of the next step's prompt, which renders that message without a card.
  `LlamaGeneration` keeps its `cardHeaderMargin` cut, unchanged. Task 16 pins the prefix property per template.
- **R11 Presence penalty in the engines.** llama.cpp adds `llama_sampler_init_penalties(n_vocab, 64, 1.0, 0.0,
  presence)` after the grammar and the EOS ban and before top_k, and before greedy when the temperature is 0 or below.
  This is llama.cpp's own order. It runs only when the presence is finite and above 0. MLX passes
  `presencePenalty: Float(p)` with `presenceContextSize: 64`; mlx-swift-lm composes its penalty processor before
  Bismuth's EOS ban.
- **R12 MLX equivalents.** Family recognition runs on `model_type` (R1). File keys come from `generation_config.json`
  (R6). The fit rule uses `estimateMLX`. Presence goes through `GenerateParameters` (R11). Reasoning and the card use the
  shared `PromptRenderer` (R9, R10). MLX models have no projector (`canSeeImages` false), so R7 and R8 do not apply.
- **R13 Local model server.** `ServeHost` resolves settings for the request's Thinking value
  (`app.modelSettings(for:thinking:)`). It reads `presence_penalty` from Chat Completions requests (the Responses API
  has no such field). It sends `preserveThinking: nil` and no card, as today.
- **R14 Context awareness.** The card line uses the session's last measured prompt tokens (the figure behind the status
  line's percent) and `app.imageContextLength`, with `TaskFact.grouped` for the numbers and the percent rounded down.
  It rides only on a card that exists and never makes a card by itself, so a chat with tools off gets no line (spec
  constraint 3). The marks live on `ChatSession`, are not saved, and reset when a compaction finishes. When one step
  passes several marks, one note fires with the highest mark, and the lower marks count as fired.
- **R15 Test shapes.** Pure resolution, family and table logic is tested in BismuthCore with literal `GGUFInfo` values.
  Engine rendering is tested with the template fixtures (`qwen3.6`, `qwen4-effort`, `inkling2`, `nemotron3-nano-4b`,
  `qwen2.5-coder`). Session behaviour is tested through the fake engine's recorded params. The UI is tested with
  `TestWindow` over `ModelSettingsView`. Live tests (`LiveCardTests`, `LiveVisionTests`) run only in Task 18 on the
  test Mac.

## Review Focus

1. Settings saved by an older build where the user changed some values (temperature 0.3, context 16K) and left the rest
   should keep the changed values as `Custom`, while the untouched ones follow the recommended set. Nothing is lost on
   first launch. *Tests in Tasks 12 and 13.*
2. A Mac too small for even 8,192 at this model, a model trained on 4,096, or an unknown trained length should give the
   floor context (the trained length when smaller), never 0 and never above trained. The badge works as today. *Tests in
   Task 12.*
3. A template that throws when it gets `reasoning_content` or `preserve_thinking` (an odd or strict template) should
   still render with its own template, never legacy or ChatML, and never fail the reply. *Test in Task 15.*
4. A model file whose `general.sampling.*` or `generation_config.json` holds nonsense (NaN, temperature 50, top_k -1, a
   string) should drop that key alone, keep the others, and never crash or make a slider go out of range. *Tests in
   Task 11.*
5. A long picture task with a Qwen-VL projector on a small context (8,192, at least 1,024 tokens a picture) should keep
   the newest picture as a picture and turn older ones into text before the context fills. It should never get a
   `contextFull` loop from images counted too low. *Tests in Task 8.*

Tasks 1 to 7 also carry the tool-images plan's own Review Focus 1 to 5 and the tests it pins.

---

### Tasks 1 to 7: Pictures from tools (reused)

Each of these is the same-numbered task of `2026-12-18-tool-images.md`, with its files, interfaces, tests, runs and
commit message, refined as below. That plan's rulings R1 to R7 and Global Constraints hold, except where this plan
replaces them (branch, worktrees, build order).

- **Task 1: Wire v4 and record fields.** Unchanged. The version test becomes `versionsAre4And2to4`; master is still at
  v3 after the loop guard, which keeps v3.
- **Task 2: `read_file` reads images.** Unchanged.
- **Task 3: Image reads in chat turns.** Keep the loop guard's notes in `ToolTurn.run` as merged; R5's "no repeat-read
  note for an image" applies beside them. Add `LoopGuardTurnTests` to Step 4's filter.
- **Task 4: Hidden state, saved, and the new-chat setting.** Unchanged.
- **Task 5: The Mac window, Hide and Show.** Unchanged, including `ComposerKeystrokeCostTests` in Step 4.
- **Task 6: Control server, pictures for phones.** Unchanged.
- **Task 7: iPhone app (the BismuthMobile repo).** Unchanged, in `worktrees/bismuthmobile/quality-7`.

### Task 8: The projector's image-token minimum, and what each picture really costs

**Files:**
- Create: `Sources/BismuthCore/Models/ProjectorTokens.swift`
- Modify: `Sources/BismuthCore/Models/GGUFReader.swift` (`string(_:url:)`; `architecture(url:)` uses it),
  `Sources/BismuthCore/Engine/EngineWire.swift` (`LoadResult`, `GenerateResult`),
  `Sources/BismuthEngine/VisionSupport.swift` (`contextParams`, `MediaPrompt.imageTokenCounts`),
  `Sources/BismuthEngine/EngineServer.swift` (load reports the minimum; generate reports the counts),
  `Sources/BismuthEngine/LlamaGeneration.swift` (the result carries `media?.imageTokenCounts`),
  `Sources/BismuthCore/Images/ImagePolicy.swift`, `Sources/BismuthCore/Compaction/PromptEstimate.swift`,
  `Sources/BismuthCore/Chat/ChatLog.swift` (`wireMessages`, `recordImageDelivery` pass the costs),
  `Sources/BismuthKit/App/AppModel.swift`, `Sources/BismuthKit/App/ChatSession.swift` (`generateParams`,
  `resolveImages`, after each chat generate), `Sources/BismuthFakeEngine/main.swift`
- Test: `Tests/BismuthCoreTests/Models/ProjectorTokensTests.swift`, `Tests/BismuthEngineTests/VisionParamsTests.swift`,
  `Tests/BismuthCoreTests/Images/ImageCostTests.swift`, `Tests/BismuthKitTests/ImageCostTurnTests.swift`; extend
  `Tests/BismuthCoreTests/Images/ImagePolicyTests.swift`

**Interfaces — Consumes:** Task 3 (`hasModelImage`, the `read-` snapshot files). **Produces:**
```swift
public enum ProjectorTokens {
    public static let qwenVLTypes: Set<String> = ["qwen2vl_merger", "qwen2.5vl_merger", "qwen3vl_merger"]
    public static func minimumImageTokens(projectorType: String?) -> Int?   // 1024 for qwenVLTypes, else nil
}
// GGUFReader: the string value of `key`, reading the header only up to it; nil when absent or not a string.
public static func string(_ key: String, url: URL) throws -> String?
// LoadResult: public var imageMinTokens: Int?       (init parameter last, default nil; absent on the wire → nil)
// GenerateResult: public var imageTokens: [Int]?    (init parameter last, default nil; one per path of
//   `messages.flatMap { $0.imagePaths ?? [] }`, in that order; nil for a text-only request)
// VisionSupport: the params it creates the context with (testable without a projector)
static func contextParams(projectorType: String?, threads: Int32, marker: UnsafePointer<CChar>?) -> mtmd_context_params
// ImagePolicy
public struct ImageCosts: Sendable, Equatable {
    public var minimum: Int                 // 0: no projector minimum
    public var measured: [String: Int]      // sent path → KV cells, from the engine
    public init(minimum: Int = 0, measured: [String: Int] = [:])
    public func tokens(path: String?, estimate: Int) -> Int   // measured[path] ?? max(estimate, minimum)
}
public static let toolPictureEstimate = 2308   // estimatedTokens of a 1,344 × 1,344 picture
/// What a block's pictures cost when sent as pictures: each user image `costs.tokens(path: context.path(a), estimate:)`,
/// a tool picture `costs.tokens(path: context.lookPath(file), estimate: toolPictureEstimate)`.
public static func blockCost(_ block: ChatBlock, _ context: ImageSendContext) -> Int
// imageMessageIndices(in:available:contextLength:cost: (ChatBlock) -> Int) — R8; imageMessageCount is removed
// ImageSendContext gains `costs: ImageCosts` (init parameter last, default ImageCosts())
// PromptEstimate.estimate(…, imageCosts: ImageCosts = ImageCosts()) — per-path cost instead of the flat share
// AppModel
private(set) var loadedImageMinTokens: Int                 // from LoadResult, 0 when nil; reset on unload and failure
@ObservationIgnored private(set) var imageCosts: [String: Int]   // cleared at every load
func noteImageCosts(paths: [String], tokens: [Int]?)        // ignored unless counts match the paths
// Fake engine script keys: "loadImageMinTokens": Int → LoadResult.imageMinTokens;
//   "imageTokensEach": Int → GenerateResult.imageTokens, one entry per sent image path
```
Behaviour: at load, when `projectorPath` is a projector, `EngineServer` reads `clip.projector_type` with
`GGUFReader.string` and returns `imageMinTokens`. `VisionSupport.init` builds its params with `contextParams`, which sets
`image_min_tokens` only when the minimum is non-nil. `ChatSession.generateParams` builds `ImageSendContext(…, costs:
ImageCosts(minimum: app.loadedImageMinTokens, measured: app.imageCosts))`. `resolveImages` walks newest first,
stopping at half the context by the same costs instead of at two messages. After a chat generate,
`app.noteImageCosts(paths:tokens:)` records the counts. `ImagePolicy.fits` and `sendLongestSide` floor each estimate at
the minimum.

- [ ] **Step 1: Write failing tests.** Core: `qwenVLMergersNeed1024` (the three types → 1024; `"gemma3"`, nil → nil),
  `stringKeyReadsProjectorType` (a fixture GGUF with `general.architecture` `clip` and `clip.projector_type`
  `qwen3vl_merger` → that string; a missing key → nil), `measuredCostWins` (`tokens(path: "a", estimate: 50)` with
  `measured["a"] = 1100` → 1100), `minimumFloorsTheEstimate` (minimum 1024, estimate 50 → 1024),
  `noCountCapOnPictures` (five user image messages at 300 tokens each, context 8,192 → all five kept),
  `newestAlwaysKept` (one picture of 5,000 tokens at context 8,192 → kept), and `toolPictureUsesItsEstimate` (an
  unmeasured tool picture costs `max(2308, minimum)`). Engine: `contextParamsSetMinimumForQwenVL` (`image_min_tokens ==
  1024` for `qwen3vl_merger`; for nil it equals `mtmd_context_params_default().image_min_tokens`). **Review Focus 5:**
  `minimumDemotesOlderPicturesOnSmallContext` (context 8,192, minimum 1024, six tool pictures → the three newest stay
  pictures and the rest become `[Earlier image from this tool result.]`; the `PromptEstimate` total is at least 6 ×
  1,024 when all six are counted). Kit: `engineCountsAreRememberedPerPath` (`imageTokensEach: 1500`, then the next
  step's `PromptEstimate` uses 1500), `countsClearedOnReload`, and `loadMinimumReachesTheSession`
  (`loadImageMinTokens: 1024`).
- [ ] **Step 2: Run** `--filter "ProjectorTokensTests|ImageCostTests|ImagePolicyTests|VisionParamsTests|ImageCostTurnTests"`.
  Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ProjectorTokensTests|ImageCostTests|ImagePolicyTests|VisionParamsTests|ImageCostTurnTests|GGUFReaderTests|ProjectorTests|PromptEstimateTests|ReadFileImageTurnTests|ComposerImageTests|ChatLogTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Pictures: the projector's token minimum and each picture's real cost`.

### Task 9: `ModelFamily`, the shared family recognition

**Files:**
- Create: `Sources/BismuthCore/Models/ModelFamily.swift`
- Test: `Tests/BismuthCoreTests/Models/ModelFamilyTests.swift`

**Interfaces — Produces** (effort levels adopts this; see "For the plans that follow"):
```swift
public enum ModelFamily: String, Sendable, Equatable, CaseIterable, Codable {
    case qwen25, qwen3, qwen35, qwen36, qwen38, qwen4, gemma2, gemma3, gemma4, gptOSS,
         deepseekR1, deepseekV3, deepseekV4, llama3, llama4, inkling2
    /// R1. nil when nothing matches.
    public static func of(architecture: String?, names: [String?], template: String?) -> ModelFamily?
    /// of(architecture: info?.architecture, names: [info?.name, displayName], template: info?.chatTemplate)
    public static func of(_ model: ModelEntry) -> ModelFamily?
    /// "Qwen2.5", "Qwen3", "Qwen3.5", "Qwen3.6", "Qwen3.8", "Qwen4", "Gemma 2", "Gemma 3", "Gemma 4", "gpt-oss",
    /// "DeepSeek R1", "DeepSeek V3", "DeepSeek V4", "Llama 3", "Llama 4", "Inkling 2"
    public var displayName: String
    public var preservesThinking: Bool      // qwen38, qwen4
    static func normalised(_ text: String) -> String
    public static func templateHasPreserveThinking(_ template: String?) -> Bool   // contains "preserve_thinking"
}
```

- [ ] **Step 1: Write failing tests:** `normalisation` (`qwen3_5_moe` → `qwen35moe`, `gemma3_text` → `gemma3`,
  `gpt-oss` and `gpt_oss` → `gptoss`), `qwen36ByName` (`qwen35moe` with `"Qwen3.6-35B-A3B"` → `.qwen36`; with
  `"Qwen3.8-27B"` → `.qwen38`; with `"model"` → `.qwen35`), `qwen38MLX` (`qwen3_8_moe` → `.qwen38`), `qwen4Archs`
  (`qwen4`, `qwen4exp`), `qwen3Variants` (`qwen3`, `qwen3moe`, `qwen3next`, `qwen3vl`, `qwen3vlmoe` → `.qwen3`),
  `qwen25NeedsItsName` (`qwen2` with `"Qwen2.5-7B-Instruct"` → `.qwen25`; with `"QwQ-32B"` → nil), `gemmaVersions`
  (`gemma2`, `gemma3n`, `gemma3_text`, `gemma4v`, `gemma4_unified`), `gptOSSBothSpellings`, `deepseekR1DistillByName`
  (`llama` with `"DeepSeek-R1-Distill-Llama-8B"` → `.deepseekR1`; `qwen2` with `"DeepSeek-R1-Distill-Qwen-7B"` →
  `.deepseekR1`), `deepseekArchs` (`deepseek2` → `.deepseekV3`; `deepseek41` → `.deepseekV4`), `llama3NeedsItsName`
  (`llama` with `"Meta-Llama-3.1-8B-Instruct"` → `.llama3`; with `"Mistral-Nemo"` → nil), `inklingByTemplate`
  (architecture `"llama"`, a template with both markers → `.inkling2`), `unknownIsNil` (`"phi3"`, nil, an empty
  string), `displayNames` (all sixteen strings above), `preserveFamilies` (only `.qwen38` and `.qwen4`), and
  `ofEntryUsesDisplayName` (an entry whose `general.name` is nil and display name is `Qwen3.6-35B-A3B-UD-Q4_K_M.gguf`
  → `.qwen36`).
- [ ] **Step 2: Run** `--filter ModelFamilyTests`. Expect failures.
- [ ] **Step 3: Implement** R1 as an ordered rule list.
- [ ] **Step 4: Run** `--filter ModelFamilyTests`. Expected: PASS.
- [ ] **Step 5: Commit** `Models: recognise a model's family`.

### Task 10: Presence penalty through the wire and both engines

**Files:**
- Modify: `Sources/BismuthCore/Engine/EngineWire.swift` (`Sampling`), `Sources/BismuthEngine/LlamaGeneration.swift`
  (`makeSampler` built from `samplerStages`), `Sources/BismuthEngineMLX/MLXSampling.swift`
- Test: `Tests/BismuthEngineTests/SamplerStagesTests.swift`, extend `Tests/BismuthEngineMLXTests/MLXSamplingTests.swift`,
  `Tests/BismuthCoreTests/Engine/SamplingWireTests.swift`

**Interfaces — Produces:**
```swift
// Sampling: public var presencePenalty: Double?   (init parameter after minP, default nil; absent on the wire → nil;
//   nil, 0 or non-finite means off)
// LlamaGeneration
enum SamplerStage: Equatable {
    case grammar, eosBan, penalties(lastN: Int32, presence: Float), greedy
    case topK(Int32), topP(Float), minP(Float), temperature(Float), dist(UInt32)
}
static let penaltyLastN: Int32 = 64
static func samplerStages(_ s: Sampling, hasGrammar: Bool) -> [SamplerStage]   // R11 order; makeSampler maps each stage
// MLXSampling.parameters: presencePenalty Float(p) when on, else nil; presenceContextSize 64
```

- [ ] **Step 1: Write failing tests:** `stagesWithoutPresenceMatchToday` (0.7 / 0.95 / 40 / 0.05 →
  `[.topK(40), .topP(0.95), .minP(0.05), .temperature(0.7), .dist(LLAMA_DEFAULT_SEED)]`), `presenceGoesBeforeTopK`
  (presence 1.5 with grammar → `[.grammar, .penalties(lastN: 64, presence: 1.5), .topK(20), …]`),
  `greedyKeepsPenalties` (temperature 0, presence 1.5 → `[.penalties(64, 1.5), .greedy]`), `nonFinitePresenceIsOff`
  (`.nan`, `.infinity`, `-1` → no penalties stage), `mlxPresence` (`parameters(s).presencePenalty == 1.5`,
  `presenceContextSize == 64`; presence nil → `presencePenalty == nil`), and `samplingWithoutPresenceDecodes` (the JSON
  of today's `Sampling` → `presencePenalty == nil`; with it → round trip).
- [ ] **Step 2: Run** `--filter "SamplerStagesTests|SamplingWireTests"`, then `--filter MLXSamplingTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "SamplerStagesTests|SamplingWireTests|EngineClientTests|PromptBuilderTests"` and
  `--filter "MLXSamplingTests|MLXGenerationLoopTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Engines: presence penalty`.

### Task 11: The model file's own sampling keys

**Files:**
- Create: `Sources/BismuthCore/Models/FileSampling.swift`
- Modify: `Sources/BismuthCore/Models/GGUFInfo.swift`, `Sources/BismuthCore/Models/GGUFReader.swift` (`readValue` keeps
  float32 as `.float`; `build` fills `sampling`), `Sources/BismuthCore/Models/MLXFolder.swift`,
  `Sources/BismuthCore/Models/ModelCatalog.swift` (`lazyScanVersion = 3`, comment "3: also reads general.sampling.*"),
  `Tests/BismuthCoreTests/Models/GGUFFixture.swift` (`.f32(Float)`, `.i32(Int32)`)
- Test: extend `GGUFReaderTests`, `MLXFolderTests`, `ModelCatalogTests`

**Interfaces — Produces:**
```swift
public struct FileSampling: Codable, Sendable, Equatable {
    public var temperature: Double?, topP: Double?, topK: Int?, minP: Double?, presencePenalty: Double?
    public init(temperature: Double? = nil, topP: Double? = nil, topK: Int? = nil, minP: Double? = nil, presencePenalty: Double? = nil)
    public var isEmpty: Bool
    /// R6 ranges; a value out of range, non-finite or of the wrong type is dropped; a negative top_k becomes 0.
    public static func sanitised(temperature: Double?, topP: Double?, topK: Double?, minP: Double?, presence: Double?) -> FileSampling?   // nil when empty
}
// GGUFInfo: public var sampling: FileSampling?   (init parameter last, default nil)
```

- [ ] **Step 1: Write failing tests:** `ggufSamplingKeysRead` (`general.sampling.temp` f32 0.6, `top_p` 0.95, `top_k`
  i32 20, `min_p` 0 → those four values, presence nil), `ggufWithoutSamplingKeysIsNil`, `mlxGenerationConfigRead`
  (`{"temperature": 0.7, "top_p": 0.8, "top_k": 20, "presence_penalty": 1.5}` → those), `mlxWithoutGenerationConfigIsNil`,
  and `catalogRereadsOlderEntries` (a cached entry with `lazyScanVersion` 2 is read again and gains `sampling`).
  **Review Focus 4:** `nonsenseKeysDroppedOneByOne` (GGUF temp NaN, top_k -1 → temperature nil, `topK == 0`, the others
  kept; MLX temperature 50, `top_p` `"high"`, `min_p` 0.05 → only `minP`).
- [ ] **Step 2: Run** `--filter "GGUFReaderTests|MLXFolderTests|ModelCatalogTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "GGUFReaderTests|MLXFolderTests|ModelCatalogTests|MLXCatalogTests|LazyTensorTests|AddedLocationScanTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Models: read the file's recommended sampling`.

### Task 12: `RecommendedSettings`: the table, the fit rule and custom flags

**Files:**
- Create: `Sources/BismuthCore/Chat/SamplingTable.swift`, `Sources/BismuthCore/Chat/RecommendedSettings.swift`
- Modify: `Sources/BismuthCore/Chat/ModelSettings.swift`
- Test: `Tests/BismuthCoreTests/Chat/SamplingTableTests.swift`, `Tests/BismuthCoreTests/Chat/RecommendedSettingsTests.swift`,
  extend `Tests/BismuthCoreTests/Chat/SettingsStoreTests.swift`

**Interfaces — Consumes:** Task 9 (`ModelFamily`), Task 10 (`presencePenalty`), Task 11 (`FileSampling`). **Produces:**
```swift
public struct SamplingSet: Equatable, Sendable { public var temperature, topP: Double; public var topK: Int; public var minP, presencePenalty: Double }
public enum SamplingTable {
    /// The table above; nil for .inkling2. `fileType` picks Qwen4's low-bit change (19, 24, 31).
    public static func set(for family: ModelFamily, thinking: Bool, fileType: UInt32?) -> SamplingSet?
    public static func differsByThinking(_ family: ModelFamily) -> Bool
    public static let todaysDefaults = SamplingSet(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, presencePenalty: 0)
}
// ModelSettings
public enum SettingField: String, Codable, CaseIterable, Sendable {
    case temperature, topP, topK, minP, presencePenalty, contextLength
    public static let sampling: Set<SettingField>   // all but contextLength
}
public var custom: Set<SettingField>?   // init parameter last, default []; defaults(for:) gives []; nil only from older files
public static func legacyCustom(_ saved: ModelSettings, trained: Int) -> Set<SettingField>   // R3
public enum SamplingSource: Equatable, Sendable { case family(ModelFamily), modelFile, defaults, custom }
public enum RecommendedSettings {
    public static let contextCap = 32_768, contextFloor = 8_192
    public static let contextSteps = [8_192, 16_384, 32_768]
    public static func recommendedSampling(family: ModelFamily?, file: FileSampling?, thinking: Bool, fileType: UInt32?)
        -> (set: SamplingSet, source: SamplingSource)          // spec ruling 1: family whole, else file key by key, else defaults
    public static func fitContext(info: GGUFInfo?, format: ModelFormat, kvCache: KVCacheType, budget: MemoryBudget) -> Int  // R5
    /// R4. `stored` nil → defaults(for: info). `thinking` nil → the stored value. The result's custom is the stored set,
    /// or legacyCustom when it is nil. seed, maxTokens, systemPrompt, kvCache and thinking come from stored.
    public static func resolve(stored: ModelSettings?, info: GGUFInfo?, format: ModelFormat, family: ModelFamily?,
                               budget: MemoryBudget, thinking: Bool? = nil) -> (settings: ModelSettings, source: SamplingSource)
    /// Copy per R2: "Custom", "Recommended for Qwen4 (thinking)", "Recommended for Gemma 4", "From the model file"; nil for .defaults.
    public static func label(_ source: SamplingSource, thinking: Bool) -> String?
}
```

- [ ] **Step 1: Write failing tests.** Table: one test per row of the sampling table, with exact values for both modes
  (`qwen36Thinking == SamplingSet(0.6, 0.95, 20, 0, 1.5)`, `qwen36Off == (0.7, 0.8, 20, 0, 1.5)`,
  `qwen4Thinking == (1.0, 0.95, 20, 0, 0)`, `qwen4Off == (0.7, 0.8, 20, 0, 1.5)`, `qwen4LowBit` (fileType 24, thinking on →
  minP 0.01, presence 1.5), `gptOSS == (1.0, 1.0, 0, 0.01, 0)`, `llama3 == (1.5, 0.95, 0, 0.1, 0)`, and the rest),
  `inklingHasNoSet`, and `differsByThinkingFamilies` (exactly the Qwen3, Qwen3.x and Qwen4 cases). Resolution:
  `familyWinsWhole` (Qwen3.6 with file temperature 0.4 → 0.6, source `.family(.qwen36)`), `fileWinsKeyByKey` (no family,
  file `temperature 0.4, topK 30` → 0.4 / 0.95 / 30 / 0.05 / 0, `.modelFile`), `defaultsOtherwise`,
  `customFieldKept` (custom `[.temperature]` at 0.3, Qwen3.6 → temperature 0.3, the rest the family's, source
  `.custom`), `thinkingSwitchMovesOnlyNonCustom` (the same, thinking off → topP 0.8, temperature 0.3), `labels`
  (`label(.family(.qwen4), thinking: true) == "Recommended for Qwen4 (thinking)"`, `(.qwen4, false)` →
  `"Recommended for Qwen4 (no thinking)"`, `(.gemma4, true)` → `"Recommended for Gemma 4"`, `.modelFile` →
  `"From the model file"`, `.custom` → `"Custom"`, `.defaults` → nil). Fit, with an info of 10 layers, `headCountKV
  [8]`, key and value length 128, file 2 GiB, f16: `fitPicksLargestStep` (GPU 4 GiB → 16,384; 5 GiB → 32,768),
  `fitStepIncludesTrainedBetweenSteps` (trained 20,000, 5 GiB → 20,000), and `customContextKept` (custom context 65,536
  → 65,536). **Review Focus 2:** `fitFloors` (GPU 3 GiB → 8,192; trained 4,096 → 4,096 at any budget; trained 0 → at
  most 32,768; info nil → 8,192). **Review Focus 1:** `legacyEntryInfersCustom` (a stored entry decoded from JSON
  without `custom`, temperature 0.3, context 16,384, trained 262,144 → custom `[.temperature, .contextLength]`, and the
  resolved settings keep both), `legacyDefaultsFollowRecommended` (an old entry holding 0.7 / 0.95 / 40 / 0.05 and
  context 8,192 → custom `[]`, resolved to the family set and the fit context). Store: `customRoundTrips` (saved
  `[.topK]` reads back `[.topK]`; an empty set is written as `[]`, so an older-file nil never comes back after a save).
- [ ] **Step 2: Run** `--filter "SamplingTableTests|RecommendedSettingsTests|SettingsStoreTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "SamplingTableTests|RecommendedSettingsTests|SettingsStoreTests|FitEstimatorTests|SummaryRequestTests|CompactionTypesTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Settings: recommended sampling per family, the fit rule, custom flags`.

### Task 13: The app uses the resolved settings

**Files:**
- Modify: `Sources/BismuthKit/App/AppModel.swift` (`modelSettings(for:)`, the family cache, `useRecommended`),
  `Sources/BismuthKit/Serve/ServeHost.swift` (step 9), `Sources/BismuthCore/Serve/ServeRequest.swift`,
  `Sources/BismuthCore/Serve/ServeChatCompletionsDecoder.swift`, `Tests/BismuthKitTests/AppFixture.swift`
  (`GGUFWriter.write` gains `architecture`, `chatTemplate` and `extra`, and `Value` gains `.f32` and `.i32`)
- Test: `Tests/BismuthKitTests/RecommendedSettingsAppTests.swift`, extend `Tests/BismuthKitTests/ServeHostTests.swift` and
  `Tests/BismuthCoreTests/Serve/ServeDecoderTests.swift`

**Interfaces — Consumes:** Task 12. **Produces:**
```swift
// AppModel
public func modelSettings(for model: ModelEntry) -> ModelSettings                  // resolved (R4)
public func modelSettings(for model: ModelEntry, thinking: Bool) -> ModelSettings   // R13
public func samplingSource(for model: ModelEntry) -> SamplingSource
public func family(for model: ModelEntry) -> ModelFamily?                           // cached per id (R1)
public func useRecommended(for model: ModelEntry)                                   // custom = [], through updateSettings
// ServeRequest: public var presencePenalty: Double?   (chat completions `presence_penalty`)
// Test support (effort levels reuses it):
enum GGUFWriter { static func write(to: URL, name: String, fileSize: Int64? = nil, contextLength: UInt32 = 262_144,
                                    architecture: String = "qwen3moe",
                                    chatTemplate: String = "{% for m in messages %}{{ m.content }}{% endfor %}",
                                    extra: [(String, Value)] = []) throws }
```
`GGUFWriter` writes the architecture's own key prefix (`<architecture>.block_count` and the rest).
Behaviour: `settingsCache` keeps the stored settings. Every reader (`currentSettings`, `verdict`, `estimate`,
`loadParams`, `ChatSession.resolvedSettings`, the Thinking toggle, compaction) goes through `modelSettings(for:)`.
`ServeHost` uses `modelSettings(for: entry, thinking: decoded.thinking ?? stored.thinking)` and then applies the
request's temperature, top_p, presence_penalty, max tokens and seed. The fixture models are `qwen3moe`, so they now
resolve to Qwen3's set and a fit context. Kit tests that pinned 0.7 / 0.95 / 40 / 0.05 or 8,192 as "the default" (for
example `EngineTurnLineTests`) now assert the resolved values, or set the field custom when the default is not what
they test. No other expectation changes.

- [ ] **Step 1: Write failing tests:** `newModelGetsItsFamilySet` (a fixture `qwen35moe` model named `Qwen3.6 Test` →
  `generateParams` sampling 0.6 / 0.95 / 20 / 0, presence 1.5), `thinkingOffSwitchesTheSet` (→ 0.7 / 0.8 / 20 / 0 /
  1.5; the store's `custom` is still `[]`), `customSurvivesThinkingSwitch` (temperature set custom at 0.3, toggle twice
  → 0.3 each time), `useRecommendedClearsCustom`, `fileKeysForUnknownFamily` (architecture `llama`, name `Foo`,
  `general.sampling.temp` 0.4 → 0.4, source `.modelFile`), `newModelContextFollowsTheFit` (the fixture budget → the
  largest `.fits` step; `loadParams.contextLength` the same), `serveThinkingOffUsesThatSet`, `servePresenceOverrides`
  (`presence_penalty: 0.5` → 0.5), and `presencePenaltyDecoded` (the decoder test). **Review Focus 1:**
  `olderSettingsFileKeepsHandChangedValue` (a settings file written in today's format with temperature 0.3 and no
  `custom` → stays 0.3, source `.custom`; the next save writes `custom: ["temperature"]`).
- [ ] **Step 2: Run** `--filter "RecommendedSettingsAppTests|ServeHostTests|ServeDecoderTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "RecommendedSettingsAppTests|ServeHostTests|ServeDecoderTests|ChatSessionTests|EngineTurnLineTests|CompactionProgressTests|CompactionTurnTests|ChatStatusTests|ModelsSettingsViewTests|SettingsWindowTests|ImageViewTests|ComposerKeystrokeCostTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Settings: every model follows its recommended values unless changed by hand`.

### Task 14: The settings panel: source, Use recommended, presence penalty

**Files:**
- Modify: `Sources/BismuthKit/App/ModelSettingsView.swift`
- Test: `Tests/BismuthKitTests/ModelSettingsViewTests.swift` (create; TestWindow over `ModelSettingsView` as
  `ImageViewTests` does)

**Interfaces — Consumes:** Task 13 (`modelSettings(for:)`, `samplingSource(for:)`, `useRecommended(for:)`,
`RecommendedSettings.label`).

Behaviour (R2): `samplingBinding` and the context binding add their `SettingField` to `custom` on set. `KV cache` and
`System prompt` do not. The source row is `HStack { Text(label) ; Spacer() ; Button("Use recommended") }`, and the label
is left out when nil. The `presence-penalty` slider binds `sampling.presencePenalty ?? 0`.

- [ ] **Step 1: Write failing tests:** `labelShowsFamilyAndMode` (Qwen3.6 fixture → `sampling-source` text
  `Recommended for Qwen3.6 (thinking)`; Thinking off → `… (no thinking)`), `fileLabel` (→ `From the model file`),
  `noLabelForDefaults`, `dragMarksCustom` (set `temperature` → store `custom == [.temperature]`, label `Custom`),
  `useRecommendedResets` (then click `use-recommended` → temperature 0.6, label back), `useRecommendedDisabledWhenNothingCustom`,
  `presenceSliderShowsResolved` (`presence-penalty` value 1.5; set it to 0.5 → custom `[.presencePenalty]`),
  `contextPickMarksCustom`, and `kvChangeIsNotCustom`. **Review Focus 1 (UI half):**
  `customSurvivesThinkingSwitchInPanel` (custom temperature 0.3, Thinking off → the slider still shows 0.3, and
  `top-p` shows 0.80).
- [ ] **Step 2: Run** `--filter ModelSettingsViewTests`. Expect failures.
- [ ] **Step 3: Implement.** Report any MetalUI gap (a disabled button's look, the slider's range) and do not work around
  it; stop and say so in the report.
- [ ] **Step 4: Run** `--filter "ModelSettingsViewTests|ImageViewTests|ModelsSettingsViewTests|SettingsWindowTests|ComposerKeystrokeCostTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Settings: where the values came from, Use recommended, presence penalty`.

### Task 15: Reasoning kept between tool steps

**Files:**
- Modify: `Sources/BismuthCore/Engine/EngineWire.swift` (`WireMessage`, `GenerateParams`),
  `Sources/BismuthCore/Chat/ChatLog.swift` (`wireMessages`), `Sources/BismuthCore/Compaction/PromptEstimate.swift`
  (reasoning counts as message characters), `Sources/BismuthEngineCommon/PromptRenderer.swift`,
  `Sources/BismuthEngine/PromptBuilder.swift`, `Sources/BismuthEngine/EngineServer.swift`,
  `Sources/BismuthEngineMLX/MLXEngineServer.swift`, `Sources/BismuthKit/App/ChatSession.swift` (`generateParams`)
- Test: `Tests/BismuthEngineTests/ReasoningPromptTests.swift`, `Tests/BismuthCoreTests/Chat/ChatLogReasoningTests.swift`,
  `Tests/BismuthKitTests/ReasoningTurnTests.swift`

**Interfaces — Consumes:** Task 9 (`preservesThinking`, `templateHasPreserveThinking`). **Produces:**
```swift
// WireMessage: public var reasoningContent: String?   (init parameter last, default nil; absent → nil)
// GenerateParams: public var preserveThinking: Bool?   (init parameter last, default nil)
// PromptRenderer and PromptBuilder: `preserveThinking: Bool = false` right after `thinking` in render(_:tools:thinking:card:),
//   render(_:tools:thinking:), renderJinja(...) and stablePrefix(...)
// renderJinja: message objects gain "reasoning_content" when non-empty; preserveThinking sets context["preserve_thinking"] = true.
//   A throw with either present renders once more without both (R9).
```
Behaviour: in `wireMessages`, the thinking blocks of the current turn (after the newest `.user` block) are collected.
The text of one step's thinking blocks, joined by `"\n\n"` and trimmed, goes on the next assistant message that step
creates or extends. Earlier turns and covered (compacted) blocks get none. `ChatSession.generateParams` sets
`preserveThinking: true` when `app.family(for: model)?.preservesThinking == true` and
`ModelFamily.templateHasPreserveThinking(model.info?.chatTemplate)`; otherwise nil. Both engine servers pass
`p.preserveThinking == true`.

- [ ] **Step 1: Write failing tests.** Core: `currentTurnStepsCarryReasoning` (user, thinking "R1", tool call, tool,
  thinking "R2", text → the two assistant messages carry `"R1"` and `"R2"`), `earlierTurnCarriesNone` (a finished
  earlier turn's assistant has nil), `compactedBlocksCarryNone`, `twoThinkingBlocksJoin`, and
  `estimateCountsReasoning` (`PromptEstimate` of a message with 400 reasoning characters is larger by the 115% rule).
  Engine (`qwen3.6` fixture): `reasoningRendersInsideTheTurn` (system, user, assistant(call, reasoning "R1"), tool →
  contains `<think>\nR1\n</think>`), `noPreserveByDefault` (qwen3.6 never gets `preserve_thinking`; an earlier turn's
  assistant renders without its think block), `preserveSetsTheSwitch` (a minimal template printing
  `{{ preserve_thinking is defined }}` → `True` only when asked, `False` otherwise). **Review Focus 3:**
  `strictTemplateStillRenders` (a Hermes-style fixture template that raises when `message.reasoning_content` is defined
  or `preserve_thinking` is true → `usedFallback == false`, rendered without them). Kit: `qwen38FamilyGetsPreserve` (a
  `qwen35moe` GGUF named `Qwen3.8 Test` whose template contains `preserve_thinking` → recorded params
  `preserveThinking == true`), `qwen36GetsNoPreserve`, and `reasoningReachesTheEngine` (a scripted reply
  `<think>plan</think>` plus a call, then the next step's params carry `reasoningContent == "plan"`).
- [ ] **Step 2: Run** `--filter "ReasoningPromptTests|ChatLogReasoningTests|ReasoningTurnTests"`. Expect failures.
- [ ] **Step 3: Implement.** Keep the render parameter order `thinking, preserveThinking, card` so effort levels adds
  `effort` after `preserveThinking`.
- [ ] **Step 4: Run** `--filter "ReasoningPromptTests|ChatLogReasoningTests|ReasoningTurnTests|JinjaPromptTests|CardPromptTests|InklingPromptTests|ThinkingOffEffortTests|PromptBuilderTests|PromptRendererTests|ChatLogTests|ChatLogToolTests|PromptEstimateTests|NoContentSteeringTests"`,
  then `--filter BismuthEngineMLXTests`. Expected: PASS.
- [ ] **Step 5: Commit** `Prompt: keep the turn's reasoning between tool steps`.

### Task 16: The task card rides in the newest tool result; the plan nudge goes

**Files:**
- Modify: `Sources/BismuthEngineCommon/PromptRenderer.swift` (`render(card:)`, `probe()`, remove `CardPlacement`,
  `cardPlacement`, `probeCardText`), `Sources/BismuthEngine/PromptBuilder.swift`,
  `Sources/BismuthCore/TaskCard/TaskCardRenderer.swift` (remove `planNudge`, `planNudgeAfterCalls`, the
  `toolCallsThisRun` parameter and the `nudge` argument), `Sources/BismuthKit/App/ChatSession.swift` (`liveCardText`),
  `Tests/BismuthKitTests/NoContentSteeringTests.swift` (remove the `card: plan nudge` frame; the taskCard comment says the
  card rides at the end of the newest tool result or the user's message)
- Test: update `Tests/BismuthEngineTests/CardPromptTests.swift`, `Tests/BismuthCoreTests/TaskCard/TaskCardRendererTests.swift`,
  `Tests/BismuthKitTests/TaskCardTurnTests.swift`

**Interfaces — Consumes:** Task 15 (render parameters). **Produces:** `TaskCardRenderer.renderLive(_:contextLength:recent:toolsInUse:)`.
The engine wire and `GenerateParams.taskCard` are unchanged.

- [ ] **Step 1: Write failing tests.** Engine, for each of `qwen3.6`, `nemotron3-nano-4b` and `qwen2.5-coder`:
  `cardRidesInNewestToolResult` (replaces `cardRendersLastAsUserTurn`: the card follows `Buy milk` inside the tool
  result's turn, appears once, and the prompt ends with the same generation prompt as before),
  `cardRidesInUserMessageBeforeAnyTool` (system and user only → the card follows the user's text in the same turn),
  `userMessageStaysLastUserTurn` (qwen3.6: the rendered user turns that are not `<tool_response>` wrappers are exactly
  the user's message). `reasoningSurvivesTheCard` (qwen3.6, two tool steps with reasoning "R1" and "R2", card →
  both `<think>` blocks render; this fails on master, where the card's own user turn moves `last_query_index`).
  `prefixStableAcrossSteps` (kept, all `lasts`) now also asserts that `stable` does not contain `"\n\n[Task card"`.
  `placementNeedsNoProbe` replaces `appendedWhenTrailingUserThrows`: an unprobed builder appends too. Core:
  `planNudgeIsGone` replaces `planNudgeNeedsTwoCallsAndNoPlan` (a goal-only card has no `Plan:` line and no
  `task_update` text). Kit: the two nudge tests in `TaskCardTurnTests` become `noNudgeAfterTwoCalls` (the third step's
  card has no `none yet`).
- [ ] **Step 2: Run** `--filter "CardPromptTests|TaskCardRendererTests|TaskCardTurnTests"`. Expect failures.
- [ ] **Step 3: Implement** R10. Keep `stablePrefix` and `LlamaGeneration`'s checkpoint code unchanged and fix only
  their comments ("before the card turn" becomes "before the card, inside the last message").
- [ ] **Step 4: Run** `--filter "CardPromptTests|CheckpointPositionTests|CardCheckpointTests|PromptItemPrefixTests|JinjaPromptTests|InklingPromptTests|VisionPromptTests|TaskCardRendererTests|TaskCardTurnTests|SteerTests|CompactionTurnTests|NoContentSteeringTests"`,
  then `--filter BismuthEngineMLXTests`. Expected: PASS.
- [ ] **Step 5: Commit** `Task card: ride in the newest tool result; drop the plan nudge`.

### Task 17: The model knows how much context it has left

**Files:**
- Create: `Sources/BismuthCore/TaskCard/ContextMarks.swift`
- Modify: `Sources/BismuthCore/TaskCard/TaskCardRenderer.swift` (`renderLive` gains `contextUsed`, `contextLine`),
  `Sources/BismuthCore/TaskCard/TaskFacts.swift` (`contentLength` leaves the mark note out, as it does the loop guard's
  note), `Sources/BismuthKit/App/ChatSession.swift` (`contextUsed`, `contextMarks`, `liveCardText`),
  `Sources/BismuthKit/App/ChatSession+Compaction.swift` (`noteStatus` sets `contextUsed`; a finished compaction clears
  it and resets the marks), `Sources/BismuthKit/Tools/ToolTurn.swift` (the note in front of the stored result),
  `Tests/BismuthKitTests/NoContentSteeringTests.swift` (two frames, one scenario)
- Test: `Tests/BismuthCoreTests/TaskCard/ContextMarksTests.swift`, `Tests/BismuthKitTests/ContextAwarenessTurnTests.swift`,
  extend `Tests/BismuthCoreTests/TaskCard/TaskCardRendererTests.swift`

**Interfaces — Consumes:** Task 16 (`renderLive` without `toolCallsThisRun`); the status line's `noteStatus` and
`ReplyMeter.contextPercent`. **Produces:**
```swift
// TaskCardRenderer
public static func renderLive(_ card: TaskCard, contextLength: Int, recent: [TaskFact] = [], toolsInUse: [String] = [],
                              contextUsed: Int? = nil) -> String?
/// "Context: 18,400 of 32,768 tokens used (56%)." — TaskFact.grouped; percent = used * 100 / length rounded down, 0...100.
static func contextLine(used: Int, of length: Int) -> String
// The line sits right before "[End of task card]", is never cut for the budget, and never makes a card alone (R14).
public struct ContextMarks: Equatable, Sendable {
    public static let marks = [70, 85, 95]
    public private(set) var fired: Set<Int>
    public init()
    /// The highest mark ≤ percent not yet fired; marks it and every lower mark fired. nil when none.
    public mutating func crossed(percent: Int?) -> Int?
    public mutating func reset()
    /// "[Bismuth: context \(mark)% full; older steps will be compacted at 100%.]\n"
    public static func note(mark: Int) -> String
}
// ChatSession: @ObservationIgnored var contextUsed: Int?   (the last chat generate's promptTokens when > 0)
//              @ObservationIgnored var contextMarks: ContextMarks
// NoContentSteeringTests frames:
//   card("context", "Context: {N} of {N} tokens used ({N}%).")
//   toolResult "context mark note", source "BismuthCore/TaskCard/ContextMarks.swift",
//     template "[Bismuth: context {N}% full; older steps will be compacted at 100%.]\n"
```
Behaviour: `liveCardText` passes `contextUsed`, and `contextLength: app.imageContextLength`. In `ToolTurn.run`, when a
result is stored, `session.contextMarks.crossed(percent: session.contextPercent)` puts its note in front of the text,
ahead of any other note. The marks reset where the compaction's `contextPercent = nil` is set.

- [ ] **Step 1: Write failing tests.** Core: `lineFormat` (`contextLine(used: 18_400, of: 32_768) ==
  "Context: 18,400 of 32,768 tokens used (56%)."`), `percentRoundsDown` (8_499 of 10_000 → `(84%)`),
  `lineSitsBeforeClosing`, `lineNeverMakesACard` (an empty card with `contextUsed` → nil), `lineSurvivesTightBudget`
  (a card over budget keeps the line), `marksFireOnce` (70 → 70; 72 → nil; 86 → 85; 99 → 95; 99 → nil),
  `jumpFiresHighestOnly` (60 → nil, then 90 → 85, then 95 → 95), `resetStartsAgain`, and `noteText` (`note(mark: 85)
  == "[Bismuth: context 85% full; older steps will be compacted at 100%.]\n"`). Kit (fake engine,
  `reportPromptTokens`, context 10,000): `cardCarriesTheContextLine` (after step 1 reports 4,250 → step 2's
  `taskCard` contains `Context: 4,250 of 10,000 tokens used (42%).`), `firstResultAfterMarkGetsNote`
  (`reportPromptTokens: [6000, 7200, 7300]` → the result after the 72% step starts with the 70% note, and the next
  result has none), `marksResetAfterCompaction`, `toolsOffChatGetsNoLine` (no tools → `taskCard == nil` throughout),
  `factLengthIgnoresTheNote`, and NoContentSteering `contextLineAndMarkNoteAreClean` (a run that crosses 70% sends both
  texts and passes the allowlist).
- [ ] **Step 2: Run** `--filter "ContextMarksTests|TaskCardRendererTests|ContextAwarenessTurnTests|NoContentSteeringTests"`.
  Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ContextMarksTests|TaskCardRendererTests|ContextAwarenessTurnTests|NoContentSteeringTests|TaskCardTurnTests|ToolTurnTests|LoopGuardTurnTests|CompactionTurnTests|CompactionProgressTests|ChatStatusTests|SteerTests|ComposerKeystrokeCostTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Task card: the model sees how full its context is`.

### Task 18: The side-by-side check (test Mac)

No code in `Sources/`. The check runs once the branch is merged locally and green, on the test Mac, with the Unsloth
Qwen3.6-35B-A3B UD-Q4_K_M file read in place.

**Files:**
- Create: `Bench/model-check/make-frames.swift` (CoreGraphics and ImageIO only), `Bench/model-check/script.txt`,
  `Bench/model-check/task.txt`, `Bench/model-check/run-check.sh`, `Bench/model-check/README.md` (how to run it, ten
  lines)

**The task (the shape of the user's, on generated images only):**
- `make-frames.swift <dir>` draws six 1024 × 768 PNG frames of simple scenes, each with its caption burned in (for
  example `Frame 3: a red ball left of a blue box, morning`). It also writes `script.txt`, the shot list each frame
  should match. Frames 2 and 5 contradict the script (wrong colour; evening light where the script says morning).
- `task.txt`: "In this folder, read script.txt and look at frame-1.png to frame-6.png. Say which frames don't match the
  script and why. Write a corrected image prompt for each of them to prompts-fixed.txt. Then build a contact sheet,
  contact.html, that shows all six frames in a grid with their captions."

**Scoring (scripted, by `run-check.sh` from the files the run left):**
`mismatchesFound` (of 2: frames 2 and 5 named in the reply or in `prompts-fixed.txt`), `falseFlags`, `fixedPrompts`
(0 to 2), `contactSheet` (1 when `contact.html` references all six files), `finished` (the run ended idle, not on the
step limit, an error or a loop pause), `steps`, `toolCalls`, `compactions`, `loopPauses`, `wallSeconds`, and
`contextLength`.

- [ ] **Step 1: Coordinate the GPU.** Ask the main session for a go. The main session messages the local Claude sessions
  and takes turns. Check `ps` for orphaned scratch loops and record the load average. Run nothing else GPU-heavy
  meanwhile. Never use broad `pkill`; stop only the PIDs this check started.
- [ ] **Step 2: Build both sides** through the shared build lock, each in its own worktree in the usual worktrees folder,
  with the project's app bundle build. "Before" is the branch's base commit (the loop-guard merge on master); "after" is
  the merged branch.
- [ ] **Step 3: Run Bismuth, before and after, twice each.** `run-check.sh <app> <model file> <label>` generates the
  frames into a fresh temp folder. It starts the app with `BISMUTH_DATA_DIR` on a fresh temp data dir, which is
  Bismuth's own. It prepares that dir: the model's folder as a location, the model chosen, and the chat at the trusted
  level, with the frames folder readable and writable, in the file formats of `ModelLocationStore`, `SettingsStore` and
  `PermissionSettings`. It sends `bismuth-cli new "<task.txt>" < /dev/null`, which stays attached until the chat is
  idle, under a 40-minute cap. Then it scores, appends one JSON line, quits the app by its PID, and deletes both temp
  folders. Sampling and context are each build's own defaults; that is what is compared.
- [ ] **Step 4: Run Unsloth Studio by hand, once.** The user runs it, or the agent does with the user's go. Load the
  same file with Studio's own defaults, attach the six frames and `script.txt`, and paste `task.txt` with "in this
  folder" replaced by "attached". Change nothing in Studio's settings or model library. Score with the same rubric and
  append it with `run-check.sh --record-manual unsloth-studio <metrics JSON>`.
- [ ] **Step 5: Prefill cost.** `bismuth-bench run --model <file> --ctx 8192 --prompt-tokens 6000 --gen-tokens 256
  --reps 3 --run model-quality-ctx8k`, then the same with `--ctx` at the after build's resolved context and
  `--run model-quality-ctxfit`. The after side should keep TTFT and tok/s within 5% of the 8K run on the same prompt;
  report it as measured either way. Run `LiveCardTests` and `LiveVisionTests` against the same file and report their
  checkpoint reuse and image results.
- [ ] **Step 6: Record and clean up.** Every line goes to `Bench/results/perf-history.jsonl` (git-ignored) in its
  documented shape: `date`, `scenario` `agent-pictures-qwen3.6-35b-a3b-ud-q4km`, `run`
  (`before-1`, `before-2`, `after-1`, `after-2` or `unsloth-studio`), `bismuth`, `metalui`, `load`, `unit`, `metrics`
  (the scoring fields), `note`. Delete the frames, temp data dirs, logs and any traces. No private images are used at any
  point. Report the table of the five runs and the bench lines to the main session.
- [ ] **Step 7: Commit** `Bench: the side-by-side picture task` (the `Bench/model-check/` files only).

---

## Order

Tasks 1 and 2 run in parallel, then Task 3, then Task 4. Tasks 5 and 6 then run in parallel; Task 7 can start once Task 1
is merged into the branch. Task 8 follows Task 3. Tasks 9, 10 and 11 run in parallel with the picture tasks (they touch
no picture files), then Task 12 (it needs 9, 10 and 11), Task 13 and Task 14. Task 15 follows Task 8 (both edit
`wireMessages` and `PromptEstimate`) and Task 13 (`app.family(for:)`). Task 16 follows Task 15, and Task 17 follows
Task 16. Then the whole-branch review, the full suite through the lock, and a hands-on pass on the Mac with a temp data
dir: a Qwen3.6 GGUF and an MLX model, the settings panel, Thinking on and off, a picture task, and a long run crossing
70%. Then the phone, merge, Task 18, and publishing on the user's yes.

## For the plans that follow

- **Effort levels:** build after this batch. Replace its R3 family list with `ModelFamily.of(_:)` (`.qwen4`,
  `.inkling2`, `.gptOSS`); `EffortSupport.read(template:family:)` keeps its scan. Add `effort` after `preserveThinking`
  in every render signature. Its "`RemoteProtocol.version` stays `3`" becomes "stays `4`". `ModelSettings` already has
  `custom`; `effort` is not custom-tracked. Its `GGUFWriter` change is the one in Task 13.
- **Work-folder awareness:** `renderLive` no longer takes `toolCallsThisRun` and gains `contextUsed`. Its folder line
  goes before the context line, and the context line stays last before the closing.
