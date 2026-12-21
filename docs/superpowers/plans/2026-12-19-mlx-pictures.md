# Pictures for MLX models — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An MLX model that can see gets pictures in Bismuth the way a GGUF model with a projector does.

**Architecture:** `MLXFolder` decides from the files alone whether a folder can see. The MLX helper loads such folders with `VLMModelFactory`, renders the prompt itself as today with the family's picture marker in place of each picture, and hands the resulting tokens to the model's own `UserInputProcessor` through a tokenizer shim, which loads the pictures and expands the markers. The app asks one question, `ModelEntry.canSee`, instead of looking for a projector file.

**Tech stack:** Swift 6.1, mlx-swift-lm 3.33 (MLXVLM), Swift Testing.

**Spec:** none; the user asked for this in chat on 2026-12-19 and chose to skip the design questions. This plan is the authority. The measurements it rests on are in "What was measured".

## What was measured (Qwen3.5-4B-MLX-4bit, 2026-12-19, debug build)

- Our own rendering plus the shim gives the same tokens and text as calling Qwen's preprocessing directly; two pictures keep their order; a picture in an earlier message works.
- Text-only chat through the VLM factory matches the LLM factory: same load time, same memory, same greedy output. The vision part loads on the first picture and takes about 0.72 GB.
- 1344x756 costs 1008 tokens, 896x504 448, 448x252 112, 64x64 64. The library caps a picture at 1280 tokens by default.
- Cancelling during a picture prompt stops it in about 0.7 s.

## Global constraints

- The MLX helper never links llama.cpp; the llama helper never links MLX.
- No text is added to a prompt beyond the family's own picture marker. `NoContentSteeringTests` stays green and its allowlist unchanged.
- stderr lines never contain prompts, replies or picture paths.
- A text-only request to a model that can see behaves exactly as before: same tokens, same speed.
- The wire protocol stays compatible: new fields are optional.
- Tests use temp folders and made-up files; no test reads the real model folders unless `BISMUTH_LIVE=1`.
- A model Bismuth can't show pictures to says so as today ("This model can't see images."); it never crashes the helper.
- Plain, short user-facing text. No private paths or names in committed files.

## Review focus

1. A conversion that kept `vision_config` but dropped the vision weights: must count as text-only and load as it does today. (Task 1)
2. The user's own text containing the marker string (`<|image_pad|>` pasted into chat): must not shift which picture goes where. (Task 2)
3. A picture file that is gone or unreadable when the request runs: a clear error, and the next text message works. (Task 2)
4. A picture in an older message while the newest has none: still sent in the right place. (Task 2)
5. Switching from an MLX model that can see to one that can't, in a chat with pictures: the text in the pictures is sent instead, as for GGUF. (Task 1)

---

### Task 1: The app knows which MLX models can see

**Files:**
- Modify: `Sources/BismuthCore/Models/MLXFolder.swift`, `Sources/BismuthCore/Models/ModelEntry.swift`, `Sources/BismuthCore/Models/ModelCatalog.swift` (the two `.mlx` entries)
- Modify: `Sources/BismuthKit/App/AppModel.swift` (`currentModelCanSee`, `imageNotice`), `Sources/BismuthKit/App/ModelPickerView.swift` (eye icon), `Sources/BismuthKit/Serve/ServeHost.swift` (image refusal)
- Test: the existing MLXFolder, ModelCatalog, ModelEntry, AppModel notice, picker and ServeHost image tests

**Interfaces — produces:**
- `MLXVisionFamily` (new, `Sources/BismuthCore/Models/MLXVisionFamily.swift`): `public struct MLXVisionFamily: Sendable, Equatable { public let marker: String; public static func family(for modelType: String) -> MLXVisionFamily? }`
- `MLXFolderInfo.vision: MLXVisionFamily?` — non-nil means the folder can see. New last init parameter, default nil.
- `ModelEntry.seesWithoutProjector: Bool` (stored, decoded with `decodeIfPresent ?? false`) and `public var canSee: Bool { projectorURL != nil || seesWithoutProjector }`

**Marker table** (model_type → marker):

| model_type | marker |
|---|---|
| qwen2_vl, qwen2_5_vl, qwen3_vl, qwen3_vl_moe, qwen3_5, qwen3_5_moe, qwen3_8, qwen3_8_moe | `<\|vision_start\|><\|image_pad\|><\|vision_end\|>` |
| gemma3 | `<start_of_image>` |
| gemma4, gemma4_unified | the image token's text, as Gemma 4's own chat template writes it |
| mistral3 | `[IMG]` |

(The backslashes are only Markdown escapes.) `paligemma`, `idefics3` and `pixtral` build their own prompt in the library and stay text-only. Other families get a row only if Task 2 proves their processor on the shim.

- [ ] **Step 1: Failing tests for detection.** Made-up folders in a temp dir. A folder can see when all hold: its `model_type` is in the table; `config.json` has a `vision_config` object; `preprocessor_config.json` or `processor_config.json` exists; and a weight name contains `vision_tower`, `vision_model`, `vision_encoder`, `vision_embedder` or `visual.`. Weight names come from `model.safetensors.index.json`'s `weight_map`, else from each safetensors header.
  Cases: index with vision weights → non-nil; index without → nil; no index, header with → non-nil; header without → nil; no `vision_config` → nil; no processor file → nil; `paligemma` → nil; header length field of `UInt64.max`, 0, or past the end of the file → nil, no trap.
- [ ] **Step 2: Run, see them fail.** `swift test --filter MLXFolder`
- [ ] **Step 3: Implement.** The header read takes 8 bytes of little-endian length plus that much JSON, refuses lengths over 64 MiB, and never reads tensor data.
- [ ] **Step 4: Failing tests for the app side.** `ModelEntry` round-trips `seesWithoutProjector` and decodes an old cache entry as false; the catalog sets it for a sighted MLX folder in both a plain root and the Hugging Face cache; the picker shows the eye (`model-can-see-<id>`) for one; `currentModelCanSee` is true for a selected, unloaded one; `imageNotice` can suggest one; `ServeHost` accepts pictures for one and refuses them for a text-only MLX model.
- [ ] **Step 5: Implement.** Replace `projectorURL != nil` with `canSee` at those places only. Keep `projectorURL` wherever the file itself is meant (loading, memory estimate, downloads).
- [ ] **Step 6: Run the touched suites green, commit.** `feat: MLX models that can see are recognised from their files`

### Task 2: The MLX helper reads pictures

**Files:**
- Create: `Sources/BismuthEngineMLX/MLXPictures.swift` (shim, preparation, counts)
- Modify: `FolderTokenizerLoader.swift`, `MLXModelLoader.swift`, `MLXGeneration.swift`, `MLXEngineServer.swift` (all in `Sources/BismuthEngineMLX`), and `MLXVisionFamily.swift` if a row changes
- Test: `Tests/BismuthEngineMLXTests/MLXPicturesTests.swift`, `LiveMLXEngineTests.swift`
- Reference: the working spike, `../spike-mlx/Sources/BismuthEngineMLX/MLXVisionSpike.swift`. Take the approach, not the code: it has force-unwraps and prints.

**Interfaces:**
- Consumes: `MLXFolderInfo.vision`, `PromptRenderer.insertingMarkers(_:marker:)`, `EngineReply.imagePaths(in:)`, `EngineReply.imageError(for:canSeeImages:)`
- Produces: `PreparedTokens` (a lock-guarded box the shim's `applyChatTemplate` returns and clears; with nothing set it forwards to the real tokenizer), and
  `MLXPictures.prepare(context: ModelContext, prepared: PreparedTokens, tokens: [Int], imagePaths: [String], limits: UserInput.Processing) async throws -> (input: LMInput, imageTokens: [Int]?)`

- [ ] **Step 1: Failing unit tests, no weights.** For each family in the table: the library's real processor, built from a small literal config, with a fake tokenizer that knows the family's special tokens and a generated 640x360 picture. One picture: the prepared input has pixels, and the marker became more than one image token. Two pictures: both markers expand, in order. A family that accepts only one picture, or whose processor re-encodes the prompt so our tokens change, leaves the table (its models stay text-only); say so in the report.
- [ ] **Step 2: Failing tests for errors.** A missing file and a file that isn't a picture both throw "Couldn't read image <file name>."; after either, `PreparedTokens` is empty.
- [ ] **Step 3: Implement the shim and `prepare`.** The box is set and consumed inside `container.perform`, so two requests can't mix. `imageTokens` comes from the picture grids when the input has them, else is nil.
- [ ] **Step 4: Loader and server.** `folder.vision != nil` → `VLMModelFactory`; everything else as today. If the VLM load fails, fall back to the LLM factory when the type is registered there, and report `canSeeImages: false`. `LoadResult.canSeeImages` is true only for a model loaded that way. For the Qwen families also report `imageTokenPixels` (patch size x merge size from `vision_config`) and `imageMinTokens` (next step). `generate` inserts markers only when the request has pictures; `GenerateResult.imageTokens` carries the counts; `contextFull` is judged on the expanded prompt length.
- [ ] **Step 5: Choose the Qwen minimum by measurement.** The llama engine pads Qwen pictures to at least 1,024 tokens, because fewer made the model misread them. On the 4B model, greedy, ask for the words and colours in six generated 448x252 pictures (a short word on a coloured background), once with the library's own minimum and once with `minPixels` set to 1,024 tokens' worth. Keep the 1,024 minimum if it reads more of them correctly, else the library's own, and record both scores in the report.
- [ ] **Step 6: Live tests** (gated by `BISMUTH_LIVE=1`, 4B model): one picture; two in order; a picture in an earlier message with a text question after; a text-only request giving the same greedy tokens as the LLM factory; a missing picture file then a working text message; cancel during a picture prompt returns `cancelled` within 2 s.
- [ ] **Step 7: Run green, commit.** `feat: MLX models see pictures`

### Task 3: Through the app, and the docs

**Files:** `Tests/BismuthKitTests/LiveMLXAppTests.swift`, `README.md` and any user doc that says MLX models can't see, `docs/superpowers/specs/2026-12-13-mlx-engine-design.md` (one line pointing here)

- [ ] **Step 1: Live app tests** (gated): the real helper through `ChatSession` with the 4B model. An attached picture is answered about. `read_file` on a picture shows it to the model. A chat with a picture switched to a text-only model sends the recognised text.
- [ ] **Step 2: Docs.** Say which MLX families can see pictures, and which of them were tried on a real model.
- [ ] **Step 3: Full suite, commit.** `docs: MLX models and pictures`
