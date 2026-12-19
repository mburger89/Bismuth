# The model knows how much context it has left — design

Short design, approved by the user 2026-12-18. User request 2026-12-18: "a feature that will enable a model to be aware of how much context it has
left". The user picked A and B.

## Why

Bismuth knows how full the context is (the status line's bar), but the model doesn't until compaction removes old steps,
so it can't wrap up or save notes in time.

## What changes

1. **A line on the task card, every step:** `Context: 18,400 of 32,768 tokens used (56%).` Numbers use the app's
   grouping, the percentage is rounded down, and the figure is the same estimate the status line shows (prompt so far,
   before this step's reply). The card sits in the newest tool result (model-quality design, ruling 3), so the line
   changing each step keeps the prompt cache.
2. **A note when it crosses a mark:** the first tool result after the context passes 70 %, 85 % and 95 % gets, in front:
   `[Bismuth: context 85% full; older steps will be compacted at 100%.]` (with that mark's number). Each mark fires once
   per stretch; after a compaction the count starts again.

## Approaches

- A, a card line (chosen): always known, ~15 tokens.
- B, notes at marks (chosen with A): a heads-up the model can't miss.
- C, a `context_status` tool: rejected — small models rarely call it.

## Constraints

- No-steering rule: both texts state facts about the app; they go on `NoContentSteeringTests`' allowlist on purpose. No
  instruction like "wrap up now".
- A chat with no task card (tools off) gets the note only.
- Builds with the model-quality batch (it moves the card); one task in that plan.

## Left to the builder

Where the marks are tracked, number formatting helper reuse, and tests.
