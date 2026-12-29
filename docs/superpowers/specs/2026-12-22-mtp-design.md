# MTP (draft-ahead writing): design

Direction approved by the user 2026-12-22, after a throwaway test on their models. This document is the written form.

## Intent

Some models ship an extra layer (MTP) that guesses the next few tokens. The model checks all the guesses in one pass and
keeps the ones it would have written anyway. The text is the same; it arrives faster. The user also wants the results as
the bar for a Bismuth engine of its own (a separate project, Qwen3.8 first).

## What was measured

M6, 32 GB, llama.cpp b13468, 8k context, replies of 80 to 160 tokens, temperature 0.7, top-k 20, top-p 0.95. Every MTP run
wrote the same tokens as the normal run with the same seed; so did Qwen3.5 9B and Qwen3.6 35B at temperature 0.

| Tokens per second | Normal | 1 ahead | 2 | 3 | 4 |
| --- | --- | --- | --- | --- | --- |
| Qwen3.8 27B, code | 9.6 | | 17.3 | 20.3 | 23.3 |
| Qwen3.8 27B, thinking | 9.6 | | 17.7 | 20.1 | 22.6 |
| Qwen3.6 35B, code | 46 | 54 | 62 | 56 | |
| Qwen3.6 35B, prose | 46 | 55 | 57 | 52 | |
| Qwen3.6 35B, thinking | 45 | 57 | 66 | 71 | |
| Qwen3.6 35B, 3,817-token prompt | 43 | 48 | 54 | 55 | |
| Qwen4 35B, code | 37 | 42 | 43 | 41 | |
| Qwen4 35B, thinking | 37 | 50 | 61 | 64 | |

Reading the 3,817-token prompt took about 0.2 s longer. Not measured: pictures, tool calls, long chats, more than 4 ahead.

## Goals

- MTP is on by itself when the model has it and it fits. Nothing to set up; it can be turned off per model.
- The same text as without it, for the same seed and settings, except where two choices are almost tied (agreed 2026-12-22)
  or where one sits right at the edge of what the sampling settings allow (seen at the min-p cutoff).
  MTP needs the hidden state of every prompt token, so llama.cpp runs its last steps on more rows and through other GPU
  kernels, which round differently (scores moved by up to 0.006 on the 9B). With the same rows the scores are bit-identical.
- Never noticeably slower than without it.
- Stop, reply limits, tool-call grammar, chat reuse (checkpoints), read-ahead, pictures and videos all keep working.

## Non-goals

- MTP in the MLX engine. Other draft methods (separate draft models, n-gram, DSpark). Downloading MTP files.
- More than an on/off switch in the window. The first design had none; the user asked for it on 2026-12-22: "Faster
  replies (MTP)" in the model's settings, on by default. `BISMUTH_ENGINE_MTP=0` still turns MTP off for measuring and support.
- Anti-goal: shrinking a user's context to make room for MTP.

## Approaches

1. **Inside `bismuth-engine`, driving llama.cpp's public MTP calls (chosen).** Keeps our checkpoints, pictures and stream
   handling. We own a small round loop, and it carries over to our own engine.
2. **Ship llama.cpp's server.** Has MTP already, but replaces our chat reuse, picture handling, tool format and error paths.
3. **Build llama.cpp's `common` library into the helper.** Its driver is C++ with no stable interface and is not in the
   prebuilt framework, so we would have to build and track it ourselves.

## Design

### Which models

- **Built in:** architecture `qwen35` or `qwen35moe`, `<arch>.nextn_predict_layers` above 0, and a tensor whose name ends in
  `nextn.eh_proj.weight` really present (some files keep the key and drop the tensors).
- **Beside it:** architecture `qwen4exp` with an `mtp-*.gguf` in the same folder, whose architecture is `qwen4exp`, that has the
  tensor, and whose name after `mtp-` matches the model's name with the quantization and shard suffixes removed. Several
  matches: the smallest file.
- Any other architecture runs as today. The list is explicit because other families drive MTP differently in llama.cpp
  (Gemma 4 shares memory, Step chains several heads) and were not tried.

### Who decides

The app decides and says so in `LoadParams.mtp`; absent means off. With the model's switch off it is absent. Otherwise it is on when the estimate **with** MTP `.fits` at the
context already chosen. The context is chosen as today, without MTP. MTP adds its own file (0 when built in), one layer of
KV cache, and 256 MiB of buffers. If the engine cannot start MTP it logs one line and loads the model normally.

### A round

1. From the last token and the model's hidden state before it, the MTP layer guesses up to `n` tokens, one by one, always
   taking its top guess.
2. The model runs once over the last token plus the guesses.
3. The normal sampler chain picks at each position in order and stops at the first pick that differs from the guess. That
   pick is kept too, so a round always gives at least one token. The chain only ever sees tokens that are written, so grammar,
   penalties and the random sequence behave as they do without MTP.
4. Tokens after the last kept one are rolled back. Hybrid models can do that because the context is created with
   `n_rs_seq = 7` (rollback snapshots; 4 until 2026-12-23). If a rollback fails, the cache is emptied and the reply goes on after a re-read.
5. The MTP layer reads the kept tokens, so it is ready for the next round.

Pieces are still sent one token at a time. Stop, the reply limit, end of text and a full context are checked between the
tokens of a round, and whatever was not written is rolled back. A round never guesses past the reply limit or the context.

### How far ahead

Starts at 2 and moves between 0 and 7 (4 until 2026-12-23). The second and third rounds guess 1 and 3, so that there are costs to compare. The
planner keeps, for each depth, the share of guesses that were right (recent ones
weigh more) and, for each count, what its last 5 rounds cost. From these it works out how fast each count would write and
settles on the fastest, if that is at least 2 % faster than the current one. Now and then one round goes one deeper (every
24 rounds) or one shallower (every 96) to keep the figures fresh. 0 means normal writing, so a model MTP does not help ends up
at normal speed. At 0, a trial round whose guess was right is followed by another, so guessing comes back when it pays. What it learnt is kept between replies until the model is unloaded.

### Chat reuse, read-ahead, pictures

- The MTP layer has its own small cache that must cover the same tokens as the model's. It follows every prompt decode,
  including read-ahead, and is cut back to the same position whenever the model's cache is.
- The hidden state needed to go on is saved with the checkpoint and at the end of each reply. If a reuse point has none saved,
  zeros are used: guesses are a little worse for a token or two, the text is not affected.
- Pictures and video moments: the engine encodes the chunk and decodes it with `mtmd_helper_decode_image_chunk`, whose callback
  hands over each decoded batch, so the MTP layer reads the same embeddings.
- If the two caches ever disagree on length, MTP is off for that reply and the MTP cache is rebuilt at the next full read.

### Reporting

`GenerateResult` gains optional `draftedTokens` and `acceptedTokens` for the benchmark. Nothing new on screen: the status line's
tokens per second simply goes up.

## Proof

- Unit tests for detection, the fit rule, the planner and the round's bookkeeping.
- Gated live tests, MTP on against off with the same seed: plain, tool call with grammar, Stop mid-reply, reply limit, second turn
  from the checkpoint, read-ahead, a picture.
- Before-and-after numbers from `bismuth-bench` for Qwen3.8 27B, Qwen3.6 35B and Qwen4 35B. The bar: at least 1.8 times on Qwen3.8 27B,
  at least 1.2 times on Qwen3.6 35B, and time to first token no more than 10 % longer on a prompt of about 4,000 tokens.
- A chat with tools and a picture in the real app.

Result (2026-12-22, `docs/mtp-followups.md`): the speed bar was met, about 1.9 times on Qwen3.8 27B and 1.3 times on Qwen3.6
35B; time to first token was 6.6 % longer. The chat in the real app is still to do (`docs/mtp-hands-on.md`).

## Calls made while writing (please check)

- No on/off switch in the window. - Only the three Qwen architectures. - At most 4 ahead.
- MTP gives way to context when memory is short, never the other way round.
