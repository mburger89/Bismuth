# Suggested next steps under a reply — design

Short design, approved by the user 2026-12-18. User request: "If a model supports it can we have it recommend what to do next at the end of a
response". The user picked approach A.

## Why

After a reply the user often has to think up the next message. A few suggested next steps, one click away, keep work
moving — without changing the answer itself.

## What changes

1. **A side request after the reply.** When a reply finishes (not stopped, not paused, not an error), Bismuth sends the
   same loaded model one small extra request: the chat so far (as the model already has it, so the prompt cache is
   reused) followed by a short request for up to 3 next steps the user might take, as a JSON list of short strings.
   Thinking off, at most 120 tokens, the model's normal sampling. The answer is never touched.
2. **Buttons under the reply.** Up to 3 suggestions show as small buttons under the newest reply. A click puts the text
   in the message box (not sent), so the user can edit it first. They disappear when the user sends anything, and only
   the newest reply has them. They are not saved with the chat.
3. **Cheap and out of the way.** The side request starts only when the engine is idle, is cancelled the moment the user
   types, sends, or another request needs the engine, and never queues behind or delays a reply. If the output isn't a
   list of 1–3 short strings (each at most 80 characters), nothing is shown.
4. **Which models.** On by default for models that can do it; a model counts as unable after its output fails to parse
   3 times in a row (remembered per model, reset when the user turns it on again in that model's settings).
5. **Settings:** "Suggest next steps after a reply" (on by default), plus the per-model switch in model settings.
6. **Phone and terminal:** the phone shows the same buttons (a tap fills its message box); the terminal prints them as
   `Next: 1) … 2) … 3) …` and `/next N` fills the prompt line.

## Approaches

- A, a separate request after the reply (chosen): the answer is untouched; costs a few seconds of idle engine time.
- B, ask the model to end every reply with next steps — rejected: changes every answer (no-steering rule).
- C, a model's own suggestion feature — rejected: almost no local model has one.

## Constraints

- No-steering rule: the side request's text is app text for an app feature, sent in a separate request whose output
  only fills buttons; it goes on `NoContentSteeringTests`' allowlist on purpose, and a test proves the answer's prompt
  never contains it.
- Speed: no effect on typing or streaming; a suggestion request never delays the next user message.
- Privacy: the request goes only to the local model.
- Wire: optional fields; an older phone or terminal shows nothing.

## Left to the builder

The exact request wording (short, functional, in the allowlist), how the request reuses the prompt cache, button layout
in MetalUI, and tests.
