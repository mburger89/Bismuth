# MLX engine (design)

Approved direction 2026-12-13: the user chose approach 1 (a second helper process) and the first-version scope below. Research with sources: `2026-12-13-mlx-engine-research.md` (same folder).

## Intent

Bismuth runs models through its own engine (`bismuth-engine`, a helper process) built on llama.cpp, so it reads GGUF files only. MLX (Apple's `mlx-swift`) is the second engine planned since the stage 1 decision on 2026-12-07: native to Apple silicon, often a little faster, and the format many new models appear in first (`mlx-community` on Hugging Face). The user downloaded the first MLX test model, `mlx-community/Qwen3.5-4B-MLX-4bit`, into the Hugging Face cache.

## Goals (first version)

- MLX-format models (a folder with `config.json` and `*.safetensors`) appear in the model picker beside GGUF models, found in the Hugging Face cache and in LM Studio's library, and chat works with them: streaming, Stop, thinking (in the thinking card) and tool calls (through the existing tool loop, permissions and sandbox).
- The local server serves MLX models like GGUF ones, with no server changes beyond what the engine boundary needs.
- Bismuth's model settings (sampling, thinking switch, context length) apply to MLX models.
- A measured comparison against llama.cpp on the same model family, decode and prompt speed, reported, not gated.

## Non-goals (later steps)

- Pictures with MLX models (MLX builds image tokens itself; a different flow from llama.cpp's).
- A grammar that forces the tool-call format (needs a spike: `LogitProcessor` or `MLXGuidedGeneration`).
- Reusing the model's work across turns beyond what comes cheaply (the hybrid Qwen3.5 layers cannot be trimmed like llama.cpp's cache; prefix reuse and checkpoints need their own design).
- Downloading models inside Bismuth.
- Changing anything about GGUF models or the llama.cpp engine.

## Anti-goals

- The app process linking MLX (the UI never links a model engine: a model crash must not take the chats down).
- MLX and llama.cpp in one process.
- Slower GGUF chats, or GGUF behaviour changing in any way.
- Bismuth text steering what the model says (the CLAUDE.md rule; `NoContentSteeringTests` stays green).

## Approaches

1. **A second helper, `bismuth-engine-mlx`, speaking the same engine protocol (chosen).** The app picks the helper by model format. Isolation for crashes and for MLX's process-wide state; the two GPU stacks never share a process.
2. MLX inside the existing helper next to llama.cpp: one process, but two Metal stacks in one process is undocumented. Rejected.
3. MLX in the app process: violates the app/engine split. Rejected.

## Design

### Packages and build

- Add `mlx-swift-lm` `.upToNextMinor(from: "3.33.0")` (brings `mlx-swift` 0.33.x) and `swift-transformers` `from: "1.3.0"` (tokenizers): the same pins the Plexus app on this Mac builds with. Products: `MLXLLM`, `MLXVLM` (Qwen3.5 is a vision-language model and loads through the VLM factory even for text), `MLXLMCommon`.
- New target `BismuthEngineMLX` and executable `bismuth-engine-mlx`. Only they link MLX. `BismuthEngine`/`bismuth-engine` and the app are unchanged in what they link.
- Builds with plain `swift build` (works on this Mac's Xcode 27 toolchain with the Metal toolchain installed, as Plexus shows). `scripts/bundle-macos.sh` copies the new helper into `Contents/Helpers/` and `mlx-swift_Cmlx.bundle` (holding `default.metallib`) where MLX finds it, and fails the bundle if the metallib is missing.

### The engine boundary

- `bismuth-engine-mlx` speaks the existing `EngineWire` protocol over stdio exactly as `bismuth-engine` does (hello, load, generate with streamed pieces, cancel, unload, the stop reasons and errors), so `EngineClient`, the turn line, the chat and the server need no MLX-specific code paths beyond choosing the helper.
- Shared protocol logic stays in `BismuthCore`; anything both engines need (prompt rendering with swift-jinja, the tool-format detection and stream translation to the canonical `<think>` / Hermes `<tool_call>` text) moves to or stays in a place both can link without linking llama.cpp or MLX.
- `EngineLocator` finds the right helper per model; the app runs at most one helper at a time (switching from a GGUF to an MLX model stops one helper and starts the other, the same path as a model switch today plus the process swap).

### Models

- `ModelCatalog` learns an MLX model kind: a directory whose `config.json` has a `model_type` the MLX registry supports, with weight files (`*.safetensors`) and tokenizer files. Sources: the Hugging Face cache (`~/.cache/huggingface/hub`, following symlinks; snapshot folders) and LM Studio's library (its MLX folders). Read-only, as for GGUF.
- `ModelEntry` records the format (`gguf` or `mlx`); the picker shows MLX models with a small "MLX" tag; the memory-fit check uses the folder's weight size.

### Prompts, thinking and tools

- Prompts are rendered by Bismuth's own `PromptBuilder` path (swift-jinja with the model's `chat_template.jinja`) and handed to MLX as token IDs (`generate(promptTokens:)`), so templates, the thinking switch and tool declarations behave as with GGUF.
- Output is detokenized incrementally and translated to the canonical stream: Qwen3.5's own tool-call format (`qwen3_5`, XML-style) becomes Hermes `<tool_call>` JSON; thinking becomes `<think>`. Use mlx-swift-lm's parsers only if they fit the streaming translator; the canonical stream is Bismuth's.
- Sampling: temperature, top-p, top-k, min-p, repetition settings, stop on end-of-generation, from the model's saved settings as today.

### Memory and lifecycle

- Load, unload (`Memory.clearCache()`), and an MLX GPU cache limit derived from Bismuth's existing memory budget. Cancellation lands between tokens. A crash of the MLX helper is handled by the existing crash recovery.

### Testing and measurement

- Unit tests for discovery (MLX folder detection, HF cache snapshots, LM Studio MLX folders) with fixture folders, and for the Qwen3.5 stream translation (thinking, tool calls, split pieces).
- A test that runs a tiny MLX GPU operation in the helper (catches a missing metallib).
- Gated live tests (`BISMUTH_LIVE=1`, the shared GPU lock) with Qwen3.5-4B-MLX-4bit: plain chat, thinking on/off, a tool call through the real tool loop, cancel, and one server request.
- Measurement: Qwen3.5-4B in MLX against a GGUF of the same model if one is on disk (else the nearest equivalent), decode tokens/s and time to first token, on a quiet Mac.

## Calls made after the builder check (the planner's own; the user can overrule)

1. **Which loader.** For text chat, use mlx-swift-lm's LLM factory when the folder's `model_type` is registered there (Plexus runs Qwen3.5 this way); otherwise its VLM factory with text-only input. Pictures stay out of v1, so the vision tower is never needed.
2. **Which models appear.** Every MLX folder whose `model_type` mlx-swift-lm can load appears in the picker. Chat and streaming must work for all of them. Thinking and tool calls must work for the families whose templates Bismuth already understands, judged from the chat template exactly as `ToolFormatDetector` does for GGUF: Qwen-style XML (`<function=` / `<parameter=`), Hermes `<tool_call>` JSON, and `<think>` blocks. Qwen3.5 is the verified family. Other families get plain chat, with tools offered only when their format is detected, as with GGUF today. mlx-swift-lm's own parsers are not used. The canonical stream comes from Bismuth's translators.
3. **No reuse across turns in v1.** Every generate call renders the whole prompt again (`cachedPromptTokens` reports 0, and the task-card checkpoint is unused). Qwen3.5's recurrent layers can't be trimmed, so correct reuse needs recurrent-state checkpoints. That is the deferred piece. Long agent runs on MLX will be slower per step than GGUF, and the measurement shows by how much.
4. **Context length.** The helper enforces the model's context-length setting itself. It counts prompt and generated tokens and returns `contextFull` at the limit, the same stop reason llama.cpp gives, so compaction and the server work unchanged. No rotating or `maxKVSize` cache (it would silently drop tokens and corrupt the hybrid layers). `LoadResult.contextLength` reports the setting, capped by the model's `max_position_embeddings`. `kvCache` and `gpuLayers` don't apply to MLX: the helper ignores them and the model settings view hides them for MLX models.
5. **Shared prompt code.** The swift-jinja rendering and the tool-format detection move into a target that links neither llama.cpp nor MLX. Both helpers use it. The llama-only fallback (`llama_chat_apply_template`) stays in `BismuthEngine`. For MLX, the template comes from `chat_template.jinja`, else `tokenizer_config.json`'s `chat_template`, and BOS and EOS come from the tokenizer config. A folder with no template uses the same ChatML fallback GGUF uses, and the load result says so (`chatTemplateFallback`).
6. **The Hugging Face cache.** List one entry per repo: the snapshot `refs/main` points to (else the newest snapshot), following symlinks into `blobs/`. The entry id is repo-based (`hf:<org>/<repo>`), so settings and the server's model name survive a revision change. GGUF files in the Hugging Face cache are not listed in v1 (a follow-up). `ModelEntry` gains a format (`gguf` or `mlx`) and a root URL for folder models. The fit estimator, picker and server list read both kinds through it.
7. **Memory.** The fit check estimates weights (the sum of the `*.safetensors` sizes) plus the KV cache for full-attention layers, computed from `config.json` (layers, KV heads, head dim, at the chosen context), plus a flat 10 % headroom for recurrent state. Bismuth's `MemoryBudget` already sets the limit. The helper sets `Memory.memoryLimit` to that budget's GPU working set and keeps `Memory.cacheLimit` small (a few hundred MB), so freed buffers are given back.

## Left to the builder

Exact type names; where shared prompt code lives (a new small target or `BismuthCore`); how the helper is chosen in `EngineLocator`; fixture layout.

Pictures for MLX models were added later: see `docs/superpowers/plans/2026-12-19-mlx-pictures.md` and "Pictures" in `docs/mlx-followups.md`.
