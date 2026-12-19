# Qwen4 support — short design

Approved by the user 2026-12-18 (answers to three questions: update llama.cpp, download Q4_K_M, keep it on the
external models drive).

## Intent

The user wants Bismuth to run Qwen4 (Qwen4-35B-A3B, released 4 Dec 2026), proved with a real chat and a tool call.

## What already works (research, 2026-12-18)

- llama.cpp b13046 (bundled) has the Qwen4 architecture (PR #33626, first in b12969).
- Chat format is the Qwen3.5/3.6 XML tool call (`<tool_call><function=…><parameter=…>`) with `<think>`; Bismuth's
  `ToolFormatDetector` picks `.qwenXML` and `ToolCallParser` reads it. The generation prompt ends in `<think>`, which
  `PromptRenderer` already treats as "opens thinking".
- Split GGUFs list once (shard 1) with summed size; the `mmproj-*.gguf` sibling is paired for pictures.
- Default context is 8192, so the 1M-token training length is never allocated by default on the GGUF path.

## Changes

1. **Update llama.cpp** from b13046 to the newest release (b13468 at time of writing) for the later Qwen4 fixes
   (fused QKV, sparse-attention selection, PLE, vision K/V cast, Metal flash-attention gather). Update the binary
   target URL and checksum in `Package.swift`; fix any API drift in `Sources/BismuthEngine`.
2. **Never list MTP sidecars.** `mtp-*.gguf` files (speculative-decoding heads shipped next to Qwen4) are not chat
   models. `isListableGGUF` drops them in every root (folders, Hugging Face cache, LM Studio, Hermes), like
   `mmproj` files.
3. **Lazy loading stated, not assumed.** Set the model params' lazy mode to auto explicitly when loading, so Qwen4's
   ~20B-parameter n-gram table stays on disk (memory-mapped) instead of resident.
4. **No silent 1M context.** Any path that asks the engine for "the model's own context" (a request of 0) gets the
   same default as new chats (8192, or the trained length if smaller) — notably the MLX loader. Users can still set a
   larger context by hand; nothing caps what they choose.

## Non-goals

- MLX Qwen4: mlx-swift-lm has Qwen4 only on main (PR #871); wait for a tagged release, then add `qwen4_moe` /
  `qwen4_exp` to the supported MLX types. Recorded in docs/future-features.md.
- MTP speculative decoding, a reasoning-effort control, a memory-fit warning.

## Approaches

- Update llama.cpp now (chosen by the user) vs. keep b13046 and only add the small fixes. Updating picks up
  correctness fixes for Qwen4 at the cost of an API-drift check and a full test run.

## Proof

Real-model hands-on with Qwen4-35B-A3B Q4_K_M on a 32 GB Mac (temporary data folder, model folder pointed at the
download): it lists once with pictures available and no MTP entry; a chat replies with thinking; a tool call
(read a file) runs and the answer uses it; memory stays within the machine.
