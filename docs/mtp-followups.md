# MTP: numbers, limits and what's left

MTP (draft-ahead writing) as built from `docs/superpowers/specs/2026-12-22-mtp-design.md`.

## Numbers

Tokens per second, MTP off -> on:

| Model | Code | Thinking | Prose |
| --- | --- | --- | --- |
| Qwen3.8 27B | 9.6 -> 21.3 | 9.6 -> 20.5 * | 9.8 -> 15.1 |
| Qwen3.6 35B | 46.7 -> 68.3 | 46.5 -> 65.9 | 47.1 -> 52.4 |
| Qwen4 35B * | 37.5 -> 60.7 | 37.6 -> 56.5 | 37.3 -> 42.0 |

\* Measured before the last planner change, which made prose 8 % faster on the other two models.

- Qwen3.6 after a 3,711-token prompt: 44.0 -> 48.7 tokens per second; time to first token 3.68 s -> 3.92 s (+6.6 %).
- Memory on Qwen3.8 27B: MTP added 153 MiB (288 MiB reserved by the fit rule).
- The bar was 1.8 times on Qwen3.8 27B and 1.2 times on Qwen3.6 35B over the three replies together, and at most 10 %
  more time to first token. Met: about 1.9 and 1.3 times.

### How they were measured

M6, 32 GB, 8k context, 200-token replies, temperature 0.7, top-k 20, top-p 0.95, one model loaded at a time. A run is
the median of 3 replies after a warm-up reply:

    bismuth-bench run --model <file> --ctx 8192 --gen-tokens 200 --reps 3 --warmup --sampled \
        --prompt-file Bench/prompts/code.txt --mtp off        # then --mtp auto

`thinking.txt` adds `--thinking`; `prose.txt` is the prose column; `Bench/prompts/make-long.sh` writes the long prompt. A
release build is needed. `BISMUTH_ENGINE_MTP=0` turns MTP off and `1` to `7` fixes how far it guesses.

How exact the figures are:

- Most cells are the mean of two runs' medians.
- Some rows combine off and on from different sessions: what was measured again after the last planner change has its
  on figure from that later session.
- Memory pressure reached level 2 with the 35B models. During Qwen3.6 about 2.4 GB of other apps' memory was swapped
  out; its off timings on the short replies still stayed within about 1 %.
- The 27B's "about 1.9 times" uses a thinking figure from before the last planner change.

## Up to 7 instead of 4

2026-12-23, M6, 32 GB, macOS 27.3.1 (not comparable with the table above), 8k context, temperature 0, replies of 320 tokens,
up to 4 against up to 7 in turns. Tokens per second, mean guesses in a guessing round, share of guesses kept.

| Qwen3.8 27B | Up to 4 | Up to 7 | Speed |
| --- | --- | --- | --- |
| Tool call | 26.4, 4.0, 90 % | 31.7, 6.5, 82 % | +20 % |
| Structured data | 24.4, 4.0, 81 % | 28.4, 6.6, 71 % | +16 % |
| Code editing | 23.2, 4.0, 82 % | 23.9, 5.7, 69 % | +3 % |
| Explanation | 16.0, 3.8, 49 % | 16.3, 4.0, 48 % | +2 % |
| Code | 19.1, 3.9, 59 % | 19.0, 4.8, 52 % | 0 % |
| Story | 13.0, 3.4, 35 % | 12.7, 3.3, 35 % | -2 % |

The mean of the six went from 20.4 to 22.0 tokens per second. The story loses in its first reply after a load (-4 %) and
about nothing after it. Qwen3.6 35B (mixture of experts), code and story: unchanged. All replies were the same at both.

Memory: the model's rollback snapshots take 34 MiB more than a context without them at 4 and 54 MiB at 7 (Qwen3.8 27B;
16 and 26 MiB on Qwen3.6 35B), the same at 8k and 32k context. The engine's footprint is about 25 MiB higher, within the
256 MiB the fit rule keeps for MTP.

## Near ties

The text is the same as without MTP for the same seed and settings, except where two choices are almost tied (agreed
2026-12-22), or where a word sits right at the edge of what the sampling settings allow: a tiny shift in its score then
decides whether it can be picked at all (seen once, at the min-p cutoff). After such a word the replies go on
differently. MTP needs the hidden state of every prompt token, so llama.cpp runs its last steps on more rows and through
other GPU kernels, which round differently (scores moved by up to 0.006 on Qwen3.5 9B). With the same rows the scores are
bit-identical. `LiveMTPTests` accepts a difference only when it shows a near tie or a cutoff at the first differing
token.

## Known limits

- A prompt that ends with a picture gets no guessing for that reply, and later turns guess again only once the chat is
  read again from before that picture. Chat templates normally end a prompt in text.
- A separate MTP file whose input width differs from the model's can't read pictures: guessing stops after a picture.
- MLX models run without MTP.
- Each model with MTP has a switch in its settings, "Faster replies (MTP)", on by default. Like the context length, a
  change applies at the next load.
- At most 7 tokens ahead: on Metal a batch of 9 rows costs far more than one of 8 (measured with llama.cpp b13468).
- A loaded model keeps MTP on or off as it was loaded. A change of the Mac's memory limit, or an `mtp-*.gguf` added
  beside it, takes effect at its next load; picking it again does not reload it, which would stop a running reply.
  Picking it again after changing its switch does reload it, unless that would not change whether MTP is asked for.
- Between turns the model's cache is not rolled back by a few tokens: a turn that parts from the cache near its end reads
  from the checkpoint, as without MTP.
- `ModelCatalog.siblingMTP` reads the header of the `mtp-` file at every scan and doesn't cache the result. On a slow
  drive this only makes the list refresh slower.

## Left to try

- The draft-vocabulary trim (`d2t`) that llama.cpp can load for Qwen MTP files: a smaller output table for guessing.
- Prose, which gains the least.
- Guessing after a prompt that ends with a picture.
- A separate MTP file with another input width after a picture.
- MTP for MLX models.
- The first reply after a load: the planner still climbs, and tries deep rounds that a story does not repay.
