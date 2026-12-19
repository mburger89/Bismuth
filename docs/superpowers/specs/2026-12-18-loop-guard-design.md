# Loop guard — design

User request 2026-12-18: "a way to tell when a model is reading a file too many times or has found itself in a loop and
break it out of that loop". The user chose: nudge, then skip, then pause; watch repeated tool calls, back-and-forth
cycles and repeating text.

## Intent

Local models get stuck: they re-read an unchanged file "to confirm", alternate between the same two steps, or repeat a
sentence until the token limit. Today only `read_file` gets a note (`RepeatRead`, "you already read this file at step
N"), which models can ignore; nothing else stops a loop before the step limit. The guard should notice a loop, tell the
model plainly, and if it keeps going, hand control to the user — without ever judging what the model says.

## Goals

- **Repeated step** — the same tool, the same arguments and the same result (Bismuth's own notes left out) as an earlier
  step in this reply:
  - 2nd time: the result gets a note in front: `[Bismuth: this exact call already ran at step N with the same result.]`
    (`read_file` keeps its existing wording).
  - 3rd time: Bismuth does not run it; the result is only
    `[Bismuth: skipped — this exact call already ran 2 times with the same result (steps N, M). Its result is above.]`
  - 4th time: the reply pauses (below).
- **Cycle** — the last steps form a short pattern (2 to 4 steps long) that repeated with the same results: the first
  repeat of the whole pattern gets the note on its last step; the next full repeat pauses the reply.
- **Repeating text** — while a reply streams, the same stretch of text (at least 20 characters) repeats back to back 5
  times, or one token repeats 50 times: that generate stops there, the repeats beyond the first two are dropped from the
  shown text, and the reply pauses.
- **Pause** — the reply stops and the chat shows a notice: `The model is repeating itself.` with **Continue** and
  **Stop**. The composer stays usable: a typed message steers the model (the existing queue/steer). Continue resumes the
  reply with counts kept (a further repeat pauses again). The phone shows the same notice and buttons; `bismuth-cli`
  prints it and takes `/continue`. The status line is unchanged.
- Counts are per reply run: a new user message or a steer starts fresh.

## Non-goals

- No change to the step limit, compaction or the task card.
- No judging of content, topic or quality; only exact repetition is detected (no-steering rule). The two notes are
  functional app text and go on the `NoContentSteeringTests` allowlist on purpose.
- No fuzzy "similar" detection; no per-model tuning UI.

## Approaches

1. Notes only — cheapest, but the user's complaint is that models ignore notes.
2. Pause at the first sign — safe, but interrupts the user for loops a note would have fixed.
3. **Nudge, then skip, then pause** — chosen: the model gets two chances to recover on its own, then the user decides.

## Calls made in this design (the builder may refine the exact numbers if tests show false positives)

- "Same result" compares the result text exactly, after removing Bismuth's own notes.
- A skipped call counts as a step for the step limit (it is a step the model asked for).
- Tools with side effects (`run_shell`, `write_file`, …) are treated the same: an identical call with an identical result
  is skipped on the 3rd time, since the model already has that result.
- Repeating-text thresholds (20 characters × 5, one token × 50) are starting values; tests with real list- and
  table-like replies must show they don't fire on normal output.

## Left to the builder

Where the detector lives (likely `BismuthCore`, pure and testable, fed by the step loop and the stream), the notice's
MetalUI layout, the wire command for Continue (optional fields / new command, no version bump; the phone shows the
buttons only when the Mac says it can pause), and the exact test cases.
