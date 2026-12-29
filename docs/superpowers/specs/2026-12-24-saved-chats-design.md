# Saved chats in shared pieces: design

The user asked for read chats to be kept on disk, picked approach 3 (shared pieces) and approved this design (2026-12-24).

## Why

Before a model can answer, it has to read the whole chat. Bismuth keeps the result for one chat, in memory. Going back to
another chat, changing models or restarting the app means reading everything again: about 21 s for 4,200 tokens on Qwen3.8 27B.
Putting the saved state back took about 0.13 s in our test, and the model then wrote the same 40 tokens.

## Goals

- Going back to a chat, or reopening one after a restart, starts answering without reading the old part again.
- A new chat doesn't read the instructions and tool descriptions again when another chat with the same model already has.
- The same text as without it, with the existing exception for near ties. MTP and DFlash 2 keep working after a restore.
- Never in the way: no reply waits for a save, and any problem with a save means reading the chat as today.
- A firm size limit. Deleting a chat deletes what was saved for it alone.

## Non-goals

- The MLX engine (it has no reuse between prompts yet), and models with sliding-window memory. They work as today.
- Requests without a chat: the local model server, summaries, benchmarks.
- Sharing saves between models, cache types or llama.cpp versions; the saved state doesn't fit across them.
- A setting for the size of a piece. Compression: it saved about 5 %.
- Anti-goal: writing hundreds of megabytes after every tool call.

## Approaches

1. **One file per chat, saved on leaving it.** Least work. Nothing is shared, so each chat stores the common start again, and a
   crash loses the open chat's save.
2. **One file per chat, saved after every reply.** Survives a crash, but writes 300 to 440 MB each time.
3. **Shared pieces, as oMLX does. Picked by the user.** Only what is new gets written, and chats share what they have in common.
   The most work. The gain is limited on hybrid models such as Qwen3.8 27B, because 157 MB of each save can't be split.

## What is saved

Measured on Qwen3.8 27B with the q8 cache: about 35 MB per 1,000 tokens that can be split by position, and a fixed part of
157 MB that is only valid at one exact position. Other models may have no fixed part.

- **Piece:** the splittable part for 512 positions, about 18 MB. Its name is a hash of the save key, the piece before it and its own
  tokens, so the same beginning gives the same pieces in every chat. A picture is never split: the piece ends before or after it.
- **Point:** a place a chat can go on from. It holds the fixed part, the positions after the last whole piece, the drafter's
  hidden state and the list of pieces before it. Models with no fixed part can go on from any piece, so their points are small.
- **Drafter part:** MTP and DFlash 2 have a cache of their own, and without it the restored chat would be written at the slow
  speed. It is cut at the same positions and kept beside the model's. A drafter that only keeps a window of recent positions
  can't be cut: its cache is copied whole when the point is taken, and stored with the point. If the drafter part is missing,
  the restore still happens, without guessing for that reply.

The **save key** covers the model file (path, size, date), cache type, llama.cpp build, drafter file, image support file and format
version. Changing the context length keeps the saves if the chat still fits, except on models that work differently at different
lengths (long and short rope factors): for those the length is in the key.

Points kept:

- **The start**, one per set of instructions and tools, where the first message begins. Only when it is 1,000 tokens or longer.
- **One point per chat: the newest place the next prompt will still match.** The end of the reply is no use on hybrid models,
  because the next prompt writes earlier turns differently.
  - After a reply without tools, it is the checkpoint the engine already takes shortly before the end of the prompt.
  - After a reply with tools, that checkpoint no longer matches. If the read-ahead has finished, its checkpoint is used, and
    nothing is read twice. Otherwise it is the checkpoint of the turn's first prompt, and only the turn with the tools is read
    again. For this the engine keeps a copy of the fixed part from the start of a turn that uses tools (157 MB of memory on the
    27B, freed after the save).
  - Models with no fixed part have no checkpoints. They save the whole prompt and go on from the last piece that matches.

Example: ten chats of 8,000 tokens, 2,000 of them shared, take about 3.9 GB, against 4.4 GB as whole files.

## When

- **Save:** 20 seconds after a reply, or after the read-ahead that follows it, if nothing else has started. Also when another chat or
  a model change needs the engine, and on quit; these don't wait for a read-ahead. Not between tool calls. The start is saved the
  first time it is read.
- The engine copies the state out of the model's memory (under 0.1 s in the test) and writes the files in the background. The next
  request may start while it writes. A second save waits for the first. Quitting and changing models wait at most 5 seconds
  (2 today) and drop what is unfinished.
- **Not saved:** a chat that would take more than half the limit (about 65,000 tokens on the 27B), and any chat while the Mac is
  short of memory, because the copy needs as much memory as the chat takes on disk. Such a chat keeps an older save if it has one.
- **Restore:** at the start of a request, only when memory has less of the prompt than the disk does and the disk saves at least
  1,000 tokens. The order is: memory, the chat's point, the start.
- A crash costs at most the last reply's save.

## How

- `bismuth-engine` saves and restores, because only it can reach the state. The app sends the folder, limit and on/off with
  `LoadParams`, and a chat id with `GenerateParams`. Without a chat id only the start may be used, and nothing is saved.
- llama.cpp can save the fixed part alone, but the splittable part only whole. Its data is a list of positions followed by each
  layer's rows, so the engine cuts the rows into pieces itself, and joins them again before handing them back in one call. No
  change to llama.cpp is needed.
- That layout is internal to llama.cpp. The reader accepts only the layout of the build we ship, and checks every count and size.
  Anything unexpected turns saving off for that model until the next load, with one line in the log.
- Where the start ends is found by writing the prompt with a different first message and comparing the tokens. The first read is
  split there once, which costs one extra short pass.
- Files go in `SavedChats/<save key>/` in the data folder, written under a temporary name and then renamed. Every file carries
  its length and a checksum. A bad or missing file means a normal read, and is deleted.
- One index file per chat lists the pieces it uses. A piece with no chat or start left is deleted.
- **Limit: 5 GB.** Over it, the chats not used for longest lose their saves first, then unused starts. The chat being saved is
  never the one removed. Nothing is saved when the disk has less than 10 GB free.

## Privacy

The files hold the chat's tokens, so they are as private as the chats. Only the user's account can read them, they are left out
of Time Machine, and nothing is sent anywhere. Deleting a chat removes its index at once and its unshared pieces with it. Turning the
switch off deletes every save.

## In Settings

```
  [on ]  Keep read chats on disk
         With GGUF models, going back to a chat can start faster.
         Uses up to 5 GB. Turning this off deletes what is kept.
         Using 2.3 GB                                [ Clear ]
```

One switch for all chats, on by default. No other new interface; the iPhone app and the terminal benefit because the Mac does the reading.

## Checks

First, before anything else is built, on a small hybrid model and then the 27B: cut a state into pieces, join it, restore it, and
compare the bytes and the next 40 tokens with a normal read, with MTP, with DFlash 2 and with a picture. **If the state can't be
cut reliably, work stops and the user chooses again.** Approach 1 is then the fallback. If only a drafter's part fails, the user is
told what it costs in speed before work goes on.

After that:

- Unit tests for cutting and joining, hashes, the limit, deletion with shared pieces, and damaged, missing or half-written files.
- The first word after switching chats, after a restart, and in a new chat, against reading as today.
- Reply speed after a restore, with each drafter.
- Switching away right after a reply that used tools: how much is read again on return.
- The time a save holds up the next request, memory while saving, and megabytes written per reply.

## Left to the builder

File layout, the names of types and messages, the hash and checksum used, and how writing is scheduled in the background.
