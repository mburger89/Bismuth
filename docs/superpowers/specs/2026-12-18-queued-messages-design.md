# Queued messages and steering

Approved approach: one queue per chat, kept on the Mac, shown and used from the Mac window and the iPhone app alike
(2026-12-18).

## Why

While Bismuth works on a reply, the user often thinks of the next thing to say, or sees the reply heading the wrong way.
Today Send does nothing while a reply runs: the draft just stays in the box, and the only way to change course is Stop,
then retype. The user wants to keep typing, have the message wait in plain view, and choose to steer the running reply
with it. The phone should behave the same way ("keep parity as much as possible").

## Goals

- **Send during a reply queues the message.** It appears in a queue just above the prompt box, in order.
- Each queued message has **Steer** and **Delete (×)**. Clicking (tapping) its text **pulls it back** into the box to
  edit, taking it out of the queue.
- **When a reply ends, the queue goes next** — whether the reply finished, failed or was stopped. All queued messages go
  together as **one** user message (one answer, not a chain of replies). Stop therefore doubles as "send now".
- **Steer** puts that one message into the reply that is running, at its next pause, and the reply carries on with it in
  view.
- Each chat has its own queue. Switching chats keeps it (replies already keep running in the background).
- **Every way in works the same** (user, 2026-12-18): the Mac window, the iPhone app and the terminal attach
  (`bismuth-cli`) all queue, show the queue, steer, delete and pull back. A message queued from any of them shows on all
  of them.

## Non-goals

- A separate "Send now" button (user: Stop does that, and the queue takes over).
- Keeping the queue across quitting Bismuth. The draft is memory-only today; the queue follows it. **Correction to what
  was said in the conversation:** the draft is *not* saved with the chat, so the queue isn't either.
- Reordering queued messages.

## Anti-goals (failure even if it works)

- Bismuth adds words to the model's prompt around a queued or steered message. The user's own words go in as an
  ordinary user message, nothing else (the project's no-steering rule; `NoContentSteeringTests` stays unchanged).
- A steer that throws away work the model already did: a running tool call is never cut short by a steer, and text
  already written stays in the transcript.
- A queued message lost or sent twice, including when the phone and the Mac act on it at the same moment.
- Typing in the composer gets slower (`ComposerKeystrokeCostTests` budget of 47 element requests per keystroke holds).

## Approaches considered

1. **One queue per chat on the Mac (chosen).** The Mac's chat session owns the queue; the Mac window and the phone are
   both views of it. The phone gets new commands (queue, steer, delete, pull back) and a queue snapshot plus a
   "queue changed" event. Same pattern as tool approvals (either device answers, first wins). True parity, survives the
   phone dropping off the network. Costs a protocol version bump.
2. **Each device keeps its own queue.** Less protocol work, but the queues drift apart, the Mac can't see what the phone
   queued, and a disconnected phone loses or delays its queue. Steering from the phone needs a new command anyway.
3. **Queue on the Mac, phone can only add.** Cheapest; breaks parity.

## How it behaves

### Queueing

- While a reply runs, Return (and the Send button) put the trimmed draft and its image chips into the queue and clear
  the box. Empty drafts do nothing. Slash commands still run at once, as today (they are app commands, not messages).
- The button row while a reply runs shows **Stop** as today, plus **Send** next to it when the box has text or images
  (Send queues). Esc still stops.
- A queued message with images keeps its image files in the chat's attachment store; Delete removes them, like removing
  a chip does today.

### The queue above the box

```
  ┌───────────────────────────────────────────────────────┐
  │ use the staging DB, not prod              [Steer]  [×] │
  │ then write a short summary   🖼 2         [Steer]  [×] │
  └───────────────────────────────────────────────────────┘
  ┌ Message Bismuth…                       [Send] [Stop] ┐
```

- One row per queued message, oldest first: its text (one or two lines, truncated), an image count if any, **Steer**,
  **×**. Shown only when the queue is not empty; nothing is drawn otherwise.
- Clicking the text pulls the message back: it leaves the queue and goes into the box with its images. If the box
  already has text, the queued text goes on a new line after it.
- Steer is offered only while a reply runs (see "When nothing is running" below).

### Steer

Steer takes that one message out of the queue and hands it to the running reply. Where it goes in depends on what the
reply is doing:

| The reply is… | What a steer does |
|---|---|
| Generating (thinking or writing) | The generate is cut where it is. What it wrote stays in the transcript (no "Stopped." notice). Any half-written tool call in the cut text is not run. The message goes in and the reply continues with the next step. |
| Running a tool | Waits for the tool to finish (never cuts it short); the message goes in before the next step. |
| Waiting for your approval of a tool call | Declines that call (the model sees it was denied, as with Deny), then the message goes in. |
| Loading the model, compacting, or waiting for the engine | The message goes in before the next generate. |

- **The rest of the step's tool calls don't run** (my call; the reason is the user's own example: "use the staging DB,
  not prod" must not let the remaining prod calls run first). A steer during a tool call lets that call finish and marks
  the step's later calls "Not run."; a steer during an approval declines that call and marks the later ones "Not run."
  (they don't ask); a steer during a generate runs none of the calls in the cut text, whole or half-written. Nothing
  already started is thrown away.
- **While it waits to go in** (for example behind a long tool call), a steered message stays in the queue, marked
  "Steering…" on every device. × and pull-back still work on it until it goes in; then it leaves the queue.
- In the transcript the steered message is an ordinary user message, at the point it went in. The Mac and the phone
  may show a small caption under it, "Sent while working" — display only, never part of the prompt.
- Several steers before the next step go in together as one message, in the order they were steered.
- A steer uses up one of the reply's steps like any other step (the existing tool-step limit still applies).
- Run again after a steer re-runs from the newest user message — the steer — as it does for any last message.
- If the reply ends before a steered message went in (for example Stop right after Steer), the message is not lost: it
  goes back to the front of the queue and is sent with the rest when the reply ends.

### When the reply ends

- Finished, failed or stopped: the whole queue is sent as one user message — the queued texts joined by a blank line, in
  order, with all their images — and a new reply starts. The queue is then empty.
- If the joined images would exceed the per-message limit (8) or the model's context (the existing refusal), as many
  messages as fit go together and the rest stay queued for the next reply.
- A compaction queued for after the run (`/compact` during a reply) runs first, then the queue is sent.
- **When nothing is running** with messages still queued (for example the queued send was refused): each row shows
  **Send** in place of Steer, which sends the queue as above.

### Several devices

- The queue lives on the Mac's chat session. The Mac window, and every phone following that chat, see the same list.
- Every action names the queued message by id. If two devices act on the same message, the first action wins and the
  second is a quiet no-op (it's already gone) — like approvals today.
- **The Mac decides send versus queue** (my call). Both devices use one "send" action; the Mac queues it if a reply is
  running when it arrives and sends it otherwise, so a send that lands just after a reply ended is never refused or
  stuck. A version-3 phone's send during a reply is queued, not refused.
- **Leftovers go first** (my call): a send while nothing is running and the queue is not empty sends the queue with the
  new message joined last.
- Pulling a message back on one device moves it into that device's box only.
- **Pull-back from the phone is a hand-off** (my call): the Mac marks the message "Editing on iPhone" (others can't act
  on it) and sends it; the phone confirms once it is in its box, and the Mac then drops it. If the phone disconnects
  before confirming, the message goes back to its place in the queue — never lost, never in two places.
- **Notifications** (my call): when a reply ends and the queue starts the next one at once, no "reply finished" push is
  sent for the first; the queued reply counts as started by whoever queued its first message.

## iPhone app

- Parity with the Mac: the same queue above the phone's composer, Steer and × on each row, tap the text to pull it back
  into the phone's box (text and photos), and Send while a reply runs queues instead of being refused. The "Reply
  running" row keeps its Stop.
- Protocol: `RemoteProtocol.version` 3; the Mac accepts phones 2…3. New requests: queue a message (text plus image
  uploads, like `sendImages`), steer, delete and take back (by queued id). The chat snapshot gains an optional `queue`
  (absent from older Macs), and a new `queueChanged` event carries the list. Queued images reach the phone the way it
  already shows images from the Mac (as a count and names; the phone can't download Mac images today).
- **Pull-back on the phone** works for text-only messages and for messages that phone queued itself (it keeps its own
  photos until the message leaves the queue) — my call, so no new image download path is needed. A message with images
  queued on the Mac shows Steer and × on the phone but can't be pulled back there ("Has pictures — edit it on the Mac").
- Each queued item on the wire carries its state: queued, steering, or taken (with the device that took it).
- Older pairs keep working: a version-2 phone on a new Mac keeps today's behaviour (a send during a reply is refused) and
  never sees the queue; a new phone on a version-2 Mac hides the queue and keeps refusing as today.

## Terminal attach (`bismuth-cli`)

Same behaviour, in the terminal's line-and-command style. It talks to the Mac over the same control socket and protocol
as the phone and ships inside the same app, so it always matches the Mac's version.

- Typing a line while a reply runs queues it (the Mac decides send versus queue, as for every device). `/attach` images
  queue with it.
- When the queue changes, the terminal prints it, numbered, between output lines:
  `Queued: 1 use the staging DB, not prod · 2 then write a short summary (2 images) · steering…` marks a pending steer.
- Commands (added to `/help`):
  - `/queue` — show the queue.
  - `/steer [n]` — steer with message n (no number: the oldest).
  - `/drop [n]` — delete message n (no number: the newest).
  - `/pull [n]` — pull message n back (no number: the newest) into the input line, ready to edit and send; same hand-off
    rule as the phone ("Editing in Terminal" on other devices). Messages with images queued elsewhere can't be pulled
    back here, as on the phone.
- When nothing is running and messages are still queued, `/steer` reads "Nothing is running; sending the queue." and
  sends it (the Send-in-place-of-Steer rule).

## Constraints

- No text added to the model's prompt. A queued or steered message is a plain user message; several join with a blank
  line. `NoContentSteeringTests` unchanged.
- The queue UI is its own component that reads only the queue (not the draft) and draws nothing when the queue is empty;
  `ComposerKeystrokeCostTests` budget 47 unchanged. The Send/Stop row only re-renders when "box empty ↔ not empty"
  flips.
- Tests never touch the real engine, home folder or Keychain (fake engine as the existing ChatSession tests do).
- The phone app lives in its own repo and shares the wire package; the Mac app, the terminal client and the phone change
  together, and no way in is left behind.
- MetalUI gaps (anything the queue UI needs that MetalUI lacks) go to the MetalUI session, not worked around.

## Left to the builder

- Exact row styling, truncation, and the caption's look on each device.
- How the steer cut is told apart from Stop inside the reply loop (a separate cancel reason is expected: today a cut
  generate always ends the run and adds "Stopped.").
- How the task card's "this run" tool count and the goal seeding treat a steered message (a steer is part of the same
  run, not a new one).

## Addendum: compacting progress bar (approved 2026-12-18)

- While a compaction runs, a row just above the prompt shows `Compacting` followed by a thin progress bar; it replaces
  the "Compacting…" label beside the Send button.
- Progress is real: (summary pieces done + how much of the current piece's summary is written, against its size cap) ÷
  pieces. It never goes backwards; it pauses while the model reads a piece.
- The phone shows the same row above its prompt; the Mac sends progress in 5% steps (protocol v3). The terminal keeps its
  one "compacting" status.
