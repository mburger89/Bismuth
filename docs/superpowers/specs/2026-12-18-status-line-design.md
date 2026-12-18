# Status line under the prompt

Short design, approved 2026-12-18.

## Why

The user wants a Claude-Code-style status line under the prompt, so the model, the folder, how full the context is and
how fast replies come are always in view. The context bar also helps with long chats that stop.

## The line

```
Qwen3.6 35B-A3B · ~/Projects/site · Ctx ▇▇▇░░░░ 42% · 38 tok/s
```

- **Model**: the loaded model's name. Clicking it opens the model picker.
- **Chat folder**: shown only when the chat works in a folder. Home is shortened to `~`.
- **Context**: a small bar and percent of the context window the last prompt used (the same measure compaction
  uses). Amber from 70%, red from 85%.
- **Speed**: tokens per second of the last reply. Hidden until a reply has run.

Separators are a dim `·`. One line; when it doesn't fit, the folder shortens first, then the model name.

## Where

- Mac window: directly under the prompt box.
- iPhone: under its prompt box (values come from the Mac in the chat's flags; v3 phones only).
- `bismuth-cli`: the same line, dimmed, printed after each reply.

## Approaches

- One line below the prompt (chosen): always visible, matches what the user showed.
- Items in the window's title bar: rejected; far from where the user types.

## Left out

- Approval mode: the user doesn't want it here.
- Subscription limits (5h/7d): local models have none.
- Subagent count: subagents are a future feature (`docs/future-features.md`); the count goes at the end once they exist.

## Constraints

- Redraws only when a value changes; never on a keystroke (keystroke budget unchanged).
- No prompt text added (`NoContentSteeringTests` unchanged).
