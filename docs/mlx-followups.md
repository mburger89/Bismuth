# MLX engine: follow-ups

What the MLX engine leaves out on purpose, what is known to be limited, and the measurement. The reviewers' deferred minors are added at the end by the controller. Add what the hands-on pass (`docs/mlx-hands-on.md`) finds.

## Left out on purpose

- **Pictures** are no longer left out: see "Pictures" below. Still text-only in MLX: Mistral 3, Pixtral, PaliGemma (it always fails text-only, `imageRequired`, so it stays out of `MLXFolder.supportedModelTypes`), Idefics3. `glm_ocr` and `fastvlm` are unverified text-only.
- **A tool-call grammar.** `toolGrammar` in the wire protocol is ignored by the MLX helper. Tool calls are parsed from the model's text only.
- **Reuse across turns.** `cachedPromptTokens` is 0 and every step re-reads the whole prompt. There is no prompt cache in v1.
- **Downloads.** Bismuth does not fetch MLX models; use `hf` or LM Studio.
- **GGUF files in the Hugging Face cache.** Listed since adding models by hand (`docs/add-models-followups.md`).

## Known limits

- **Stop during a long prefill** now cancels the generating task, and mlx-swift-lm's chunked prefill checks `Task.checkCancellation()` between chunks, so Stop lands at the next chunk boundary. Unit-tested with a fake chunk loop only; confirm with a real 32k prompt in the hands-on pass.
- **The supported-type list is static.** `MLXFolder.supportedModelTypes` must be refreshed when the mlx-swift-lm pin moves. `MLXRegistryTests` catches a removed type, not a new one.
- **Inkling-format MLX models** are translated but unverified live.
- **An empty prompt** has no guard in the helper yet.
- **Unit tests are missing** for `stopTokens` and `EOSBanProcessor`.
- **Signing.** Hardened-runtime signing of the MLX helper with a real identity is unverified.
- **Picker spacing.** The MLX tag's spacing in the picker is for the next UX pass.

## Measurement

Machine: M6, 32 GB (quiet: the other sessions were paused; the top process was under 13 % CPU). Date: 2026-12-13. The screen was locked, which does not affect engine-only runs. Both helpers run the same `bismuth-bench run` with `--ctx 4096 --gen-tokens 128 --reps 5`, temperature 0, one engine process per run. Run order: mlx512, gguf512, gguf512, gguf2048, mlx2048 (the first gguf attempts failed because `bismuth-engine` was not built, so the order was not a clean alternation).

Models: MLX is `mlx-community/Qwen3.5-4B-MLX-4bit` (4-bit, about 5.3 bpw). GGUF is `unsloth/Qwen3.5-4B-GGUF` `Qwen3.5-4B-Q4_K_M` (about 4.8 bpw). Same model, slightly different quant.

Medians over 5 reps (load is one number per run):

| Run | Load ms | TTFT ms | Prompt tok/s | Decode tok/s | Footprint MB (excl. mmap) | Resident MB |
| --- | --- | --- | --- | --- | --- | --- |
| MLX, 512 prompt tokens (after the timing fix) | 192 | 275 | 1859 | 53.4 | 3561 | 2147 |
| GGUF, 512 prompt tokens, run 1 | 8517 (cold file cache) | 394 | 2500 | 46.8 | 424 | 3036 |
| GGUF, 512 prompt tokens, run 2 | 208 | 392 | 2513 | 46.7 | 406 | 3035 |
| MLX, about 2000 prompt tokens (after the timing fix) | 185 | 1010 | 1952 | 51.2 | 3614 | 2447 |
| GGUF, about 2000 prompt tokens | 200 | 1502 | 1487 | 45.7 | 409 | 3039 |

What holds up: decode speed. MLX is about 14 % faster than GGUF at the same model (53.4 against 46.7 tok/s at 512, 51.2 against 45.7 at 2000). Loads are alike once the file cache is warm (about 190 to 210 ms). Footprint is not comparable by column: MLX holds its weights as process memory (about 3.5 GB footprint), llama.cpp mmaps them (about 0.4 GB footprint, about 3.0 GB resident).

Timing fix: the first MLX numbers left the prefill out (`MLXGeneration.run` started its clock after `TokenIterator`, whose constructor prefills). The start time is now taken before the iterator is built (test `timingsIncludePrefill`), and the two MLX prompt-speed rows were re-run on the same quiet machine with the same command (2026-12-13, after the fix). They now include prefill as the GGUF engine measures it: MLX prefill is about 1860 to 1950 tok/s against GGUF's 2500 at 512 and 1487 at 2000, so MLX decodes faster but prefills slower than GGUF at 512 and faster at 2000. Decode figures are unchanged within noise.

The comparison is reported, not gated.

## Pictures

- Can see: Qwen2-VL, Qwen2.5-VL, Qwen3-VL, Qwen3.5, Qwen3.8 (and their mixture-of-experts versions), Gemma 3, Gemma 4. Decided from the model folder's files (`MLXFolder.vision`).
- Tried on real model files: only Qwen3.5 4B and 2B (4-bit). The others passed with the library's own picture processors on made-up small configs, without a model. Gemma 3 and Gemma 4 have not been run on real weights.
- Cost: a Qwen picture is at least 1,024 tokens (the helper raises small ones; measured to read small text) and at most about 1,280 (the library's budget). Measured on the 4B model: 1,032 for a 448 x 252 or 1,600 x 900 picture, 1,225 for 1,500 x 1,500. The app's estimate matches within 5 % (`imageMinTokens`, `imageTokenPixels` and `imageMaxTokens` in the load result).
- Pictures are read again on every reply (no prompt cache), so each picture in the chat adds about 1,030 tokens of prefill to every reply.
- Phone photos with an orientation tag always get an upright copy before they are sent (both engines ignore the tag).
- Follow-up: the helper gives the first picture's vision tower a one-off load (about 0.7 GB, on the first picture).
