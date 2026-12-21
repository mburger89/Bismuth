# Side-by-side picture check

Six simple pictures (a ball and a box, morning or evening) plus a shot list. Frames 2 and 5 don't match the list.
The model must name them, write fixed prompts, and build a contact sheet. No private images are used.

- `make-frames.swift <dir>` draws `frame-1..6.png` and `script.txt` (CoreGraphics only). `task.txt` is the prompt.
- `run-check.sh <app> <model file> <label> [--projector mmproj.gguf] [--history file] [--cap-minutes 40] [--keep dir]` runs it on a
  fresh temp data folder, scores it, appends one line to `Bench/results/perf-history.jsonl`, and deletes the temp folders (`--keep dir` first copies the run to `dir/<label>`: files, chat, logs).
  It asks the app for the model's id first, so a file listed under Hermes or LM Studio works.
- `run-check.sh --score <folder>` scores a folder holding `work/`, `chat.json`, `engine-err.log`, `meta.json`
  (or `reply.txt` instead of `chat.json`, for a run done by hand).
- `run-check.sh --record-manual unsloth-studio '<metrics JSON>'` records a hand-scored run.
- Scores: mismatchesFound (of 2), falseFlags, fixedPrompts (frame 2 says green, frame 5 says morning), contactSheet,
  finished, steps, toolCalls, compactions, loopPauses, wallSeconds, contextLength.
