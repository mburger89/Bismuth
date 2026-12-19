# Future features

Ideas the user wants later. Not planned or designed yet.

## Subagents (added 2026-12-18)

Let the model start helper agents that work on part of a task and report back. When it exists, the status line under
the prompt gets a count at its end (for example "2 agents"), shown only while some are running.

## Island content redesign (added 2026-12-18)

Keep the islands look, but design what sits inside each island better. Start by drawing five different designs in
Sketch to compare, then pick one (or mix) before any code changes.

## MLX Qwen4 (added 2026-12-18)

Wait for an mlx-swift-lm release that includes PR #871, then add `qwen4_moe` and `qwen4_exp` to
`MLXFolder.supportedModelTypes` and the VLM factory.
