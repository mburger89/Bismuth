# DFlash 2 for Qwen3.8 27B: design

The user asked for this as a switch that is off by default, after seeing the measurements below, and approved this design
(2026-12-23).

## Why

DFlash 2 is a small separate model that guesses the next seven tokens in one go. Like MTP it changes only the speed: the model
checks every guess and keeps what it would have written anyway. It guesses English and code better than the model's own MTP
layer and several other languages worse, so it is the user's choice, not the default.

## What was measured

M6, 32 GB, macOS 27.3.1, llama.cpp b13468, our own conversion of the drafter, Bismuth's sampling, replies of 300 tokens, two or
three seeds a text. Compared with Bismuth's MTP at up to 4 guesses, by mean time per token:

| Texts | Speed with DFlash 2 |
| --- | --- |
| Tool call, structured data, thinking | +46 to +49 % |
| Code, code editing | +24 to +26 % |
| Explanation, story | +14 to +16 % |
| French | +11 % |
| Chinese, German, Japanese | -9 to -16 % |
| All 11 | +8.8 % (the 7 English ones +28 %, the 4 others -7 %) |

The replies were the same tokens. The drafter added 1.7 GB of memory at 8K context and 2.3 GB at 32K. **Not measured:** against
MTP at up to 7 (merged since; it helps tool calls and data most), the makers' own file, pictures, and Bismuth itself.

## Goals

- One switch per model, off by default, that says plainly what it is good and bad at.
- One click to get the file. The download is checked, and can be cancelled.
- The same text as without it, with the same exception for near ties as MTP.
- If it can't be used, replies go on with MTP as today, and the panel says why.
- Stop, reply limits, tools, chat reuse, read-ahead, pictures and videos keep working.

## Non-goals

- Other models. DFlash 2 files exist for some; each needs its own measurement first.
- Choosing between MTP and DFlash 2 by itself. Tried: Japanese still lost 5 % and French lost its gain.
- The MLX engine, and a switch in the iPhone app or the terminal. They get the speed, because the Mac writes the reply.
- Finding DFlash files the user already has in another app's library.
- Anti-goal: shrinking the context to make room for it.

## Approaches

1. **A second drafter in `bismuth-engine` (recommended).** llama.cpp b13468, which Bismuth already ships, has the calls. The round
   loop, sampling and rollback of MTP stay as they are; only who makes the guesses changes. No new dependency.
2. **On by default for Qwen3.8 27B.** More people would get it, but it slows German, Japanese and Chinese and starts a 1.1 GB
   download nobody asked for.
3. **Wait for Dendrite.** No work here, but no date either. The settings, the download and the file would be needed there too.

## Design

### In the model's settings

Under "Faster replies (MTP)", only for a model it fits:

```
  [on ]  Faster replies (MTP)
         Guesses a few words ahead. Uses a little more memory.

         Even faster in English and code (DFlash 2)
         Slower in some languages, such as German, Japanese and Chinese.
         Uses about 2 GB more memory.
         [ Get it (1.1 GB) ]
```

- **Get it** starts the download and becomes a progress bar with Cancel, as "Get image support" does. When it is done, the
  switch takes the button's place **and is on**: getting the file is asking for it.
- With the file there, the row is a switch and a small "Delete file" button. Deleting turns the switch off. While a loaded model
  uses the file, Delete is disabled.
- It needs "Faster replies" on. With that off, the switch is greyed out and keeps its value.
- It applies at the next load, like MTP and the KV cache. The existing line about that covers it.
- If the switch is on but DFlash 2 isn't in use, one line says so: "Not enough memory at this context length. Using MTP."
  or "Couldn't start DFlash 2. Using MTP."

### The file

- `Qwen3.8-27B-DFlash2-Q4_K_M.gguf`, 1,143,006,816 bytes, from the makers' own `incoai/Qwen3.8-27B-DFlash2-GGUF` (Apache 2.0), at a
  fixed revision (`144eb06583b4fb0b6e54bc814b16a206a240f4d2`) with its SHA-256
  (`d169ad335929adc0d77e10e2523f968f3e75f547637ad739b0a137ccde111b5f`) in the app. The licence goes into the app's notices.
- It goes into Bismuth's own folder, `Drafters/`, never another app's library. One file serves every Qwen3.8 27B on the Mac.
- `ProjectorDownload`'s streaming, hashing and clean-up are shared, not copied. Free space is checked first.

### Which models

A GGUF model of architecture `qwen35` with 5,120-wide embeddings, 64 layers besides the MTP layer, and a name that contains
"Qwen3.8" and "27B" (ignoring case, spaces and hyphens). The name is needed because Qwen3.5 27B may have the same shape. Fine-tunes
match; the further one is from the original, the fewer guesses are right, but the text is never affected. The engine also
checks that the vocabulary and the layers the drafter reads match.

A file of architecture `dflash` is never listed as a chat model, wherever it is.

### Who decides

The app, in `LoadParams`: a new optional `dflash` path beside `mtp`. It is sent when both switches are on, the file is there, and
the estimate with it `.fits` at the context already chosen: the file, five layers of KV cache at f16 and 512 MiB. That gives 1.8 GB at
8K and 2.3 GB at 32K, where 1.7 and 2.3 GB were measured. MTP is sent as well, as the fallback, when it fits by today's rule.

The engine starts one drafter: DFlash 2 if it can, else MTP, else none. It never loads both. It reports which one runs, and why DFlash 2
does not. `BISMUTH_ENGINE_MTP=0` turns off both.

### In the engine

- A `Drafter` protocol with what `writeAhead` and the prompt reading already use: `covers`, `follow`, `draft`, `mark`, `rewind`.
  `MTPDrafter` conforms as it is. `DFlashDrafter` is new and written from the measuring tool's driver.
- It reads the model's inputs at five layers straight from the GPU buffer, and guesses a block of 7 at once. The number is fixed:
  4 guesses cost as much as 7 and were rarely better. The planner stays with MTP.
- It needs no saved hidden state, so its mark is only a position. Its cache keeps everything (no sliding-window pruning), so it can
  go back to a checkpoint. If it can't cover the prompt, that reply is written without guesses, as with MTP.
- Pictures and videos: it follows the same decoded rows as text. This is untested, so it has its own live test.

## Proof

1. **First, before any app work:** the makers' file in the engine, on a branch. Same text with and without it, and speed against
   MTP at up to 7. **Stop line: the 7 English texts must be at least 10 % faster by mean time per token**, or it is not added.
2. Unit tests: matching, the fit rule, falling back, settings that survive an older and a newer build, download, cancel, delete.
3. Live tests, on against off with the same seed: plain, tool call with grammar, Stop, reply limit, second turn from the
   checkpoint, read-ahead, a picture, a video.
4. In the real app: get the file, chat with tools, delete the file.

## Calls made while writing (please check)

- Getting the file turns the switch on. - Seven guesses always. - The original makers' file, not the `z-lab` copy, whose files
  differ. - It depends on "Faster replies". - No switch on the phone or in the terminal.
