# A row that says Bismuth is working: short design

Approved by the user 2026-12-23.

## Why

Between Send and the first words the Mac window shows nothing but the Stop button. With a long chat or a model that has to load that is
10 to 30 seconds of silence. The user wants to see that the prompt arrived and is being worked on.

## The row

At the end of the transcript, where the reply will appear: a gently pulsing dot, what is happening, and from 3 seconds on how long it has
taken.

```
  ●  Reading your message…  6 s
```

| What is happening | Words |
| --- | --- |
| The model is loading | Loading <model name>… |
| Another chat (or the local server) has the engine | Waiting for another chat… |
| The model reads the prompt of the first step | Reading your message… |
| The next step after a tool, until its first words | Working… |
| The model writes a tool call | Working… |

- It is there in the first frame after Send, and goes with the first piece of text, thinking or answer.
- It comes back in quiet gaps, such as between tool steps. The seconds count from the start of that wait, not of the reply.
- Hidden while something else shows the state: a tool running, an approval, a compaction, a pause for a loop, a stop. Never shown for a read-ahead.
- With Reduce Motion the dot stands still.
- VoiceOver reads the words, not every second.

## Constraints

- Display only: nothing is added to the prompt or saved with the chat (`NoContentSteeringTests` unchanged).
- The dot redraws a few times a second at most, and nothing redraws once the row is gone. Reply speed and time to first token
  don't change measurably.
- The transcript's other rows are not rebuilt by the pulse or the seconds, and a keystroke costs what it did.
- It must not break the pinning to the bottom, or move the text when the first words replace it.

## Approaches

- **At the end of the transcript (chosen):** where the user looks after Send, and where the reply comes.
- Above the prompt box, or in the status line: always in the same place, but away from the message.

## Left out

- The iPhone app: it has a spinner with "Reply running". - A progress bar for reading the prompt: the engine doesn't report it.
