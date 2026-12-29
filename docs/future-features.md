# Future features

Ideas the user wants later. Not planned or designed yet, unless an entry says otherwise.

## Short list (2026-12-25)

*Idea*: not designed. *Designed*: design approved, not built. *Planned*: there is a build plan, not built.

- Idea: small cards for videos made by a command.
- Idea: show how long a step took.
- Idea: image generation in any chat (more below, under text to image).
- Designed: follow the user's `AGENTS.md` and `CLAUDE.md` (`docs/superpowers/specs/2026-12-25-instruction-files-design.md`).
- Planned: the model knows what is in its work folder (`docs/superpowers/plans/2026-12-18-work-folder-awareness.md`).
- Idea: arrow keys keep moving through the chat list.
- Idea: the text cursor in the accent colour.

## Read chats kept on disk: built (2026-12-24), what is left

What a GGUF model has read of each chat is kept on disk, in pieces that chats with the same beginning share, up to 5 GB. Design:
`docs/superpowers/specs/2026-12-24-saved-chats-design.md`. Seconds to the first word, Qwen3.8 27B (IQ4_XS) on an M6 with 32 GB:

| | off | MTP | DFlash 2 |
|---|---|---|---|
| back in a 4,000-token chat | 22 | 0.7 to 2.0 | 0.7 to 1.8 |
| back in an 8,000-token chat | 45 | 1.2 to 1.9 | 1.3 to 1.9 |
| the same after the engine started again | 22 / 44 | 1.1 / 0.8 | 1.1 / 0.8 |
| new chat with the same 2,000 tokens of instructions | 12.7 | 4.0 | 4.0 |

The "off" column was measured with MTP. A reply after a restore is written as fast as normal with DFlash 2 and 2.5 to 5 %
slower with MTP. A request that arrives during a save starts at most 25 ms later. A save takes about 0.6 GB of memory for a moment and
writes 200 to 260 MB a turn in an 8,000-token chat (about 700 MB the first time).

Left:

- The goal of 1.5 s at 4,000 tokens is missed on the first return to a chat (1.8 to 2.0 s): the save ends at a checkpoint, so up
  to a few hundred tokens are read again.
- After a turn with tools that was left before the reading ahead was done, only the part before the turn comes back (16.7 s for
  a prompt of 8,000 tokens with 4,600 restored).
- A new save can take the folder to about 7.5 GB for a moment, as older ones are removed after it is written.
- "Using … GB" in Settings isn't counted again while the page stays open; it is right after leaving the page and coming back.
- The MLX engine keeps nothing: it has no prompt cache at all. Design first.

## Chats with Claude and Codex: built (2026-12-25), what is left

"Agent command line tools, as in Alloy" (added 2026-12-24). Claude Code and Codex are run through their own command line
programs, on the user's own sign-in, with no Anthropic `/v1/messages` endpoint. Answers and web search only. Design:
`docs/superpowers/specs/2026-12-24-agent-chats-design.md`. Other agents are not offered.

**Habit:** after updating Claude Code or Codex, run `scripts/check-agent-limits.py`, then again with `--counter-check`.

**Before publishing:** look again at Anthropic's and OpenAI's rules for other apps that start these programs.

Left:

- Tried in the app with real accounts (2026-12-25): sign-in, search, pictures, Stop, steering, editing, quitting and carrying
  on, changing sides. Deleting a chat was not tried by hand, only in tests.
- Codex can be set up to use another service (Ollama's app does this). Its own model list then shows those models too, and
  "Couldn't reach OpenAI" can name the wrong service.
- Local chats, measured before and after: unchanged within noise. The executable grew by 2.7 %.
- Claude Code keeps copies of sent pictures in the system's temporary folder, also after the chat is deleted.
- Bismuth switches off Claude Code's reading of files named with `@`. Only `scripts/check-agent-limits.py` notices if a
  Claude Code update drops that switch, so run it after every update.
- Claude's WebFetch runs on this Mac and could perhaps reach private addresses. Anthropic's own check runs first; whether it
  refuses them isn't known. A possible gate: leave WebFetch out of `--allowedTools` and answer its permission request by
  the address.
- A Codex skill added in the moment between Bismuth asking for the list of skills and the turn can still be named.
- A folder named `claude` or `codex` on the `PATH` counts as the program being installed.
- Two messages steered in one after the other are both placed at the first new turn, so words of the first new answer can
  join the second's.
- Two searches at once show the second as "Waiting…".
- A check of the programs that is already running is not started again, so a fresh `codex login` can show late.
- After a crash of Bismuth, a Claude or Codex helper that hangs isn't ended at the next start.
- No test of their own: closing or dropping a chat while Claude restarts after a late turn; a chat with a partly moved
  video; quitting through the app's shutdown during a sign-in check; a crash or a steer between the two events that start a
  Codex search.
- `ChatQueueTests.overlappingSwitchesDrainOnceAfterTheLast` (older than this work) would not catch a queue that drains too
  early; its last pick should be a third, unloaded model.
- iPhone app: the model name can be out of date while offline, the status line can cut off "Leaves this Mac", and typed
  commands such as `/task` get no answer in these chats.

## Text to image as a tool, in any chat (added 2026-12-24)

Any chat can make a simple picture from a description: a tool the model calls, which loads a light image model, makes the
picture and shows it in the answer. "Any chat" includes chats with Claude and Codex, so the tool must also be reachable from
there (an MCP server given to the agent at start). To settle in its design: which model (Plexus already runs some in Swift), and how it
shares memory with the chat model that is loaded.

## Subagents (added 2026-12-18)

Let the model start helper agents that work on part of a task and report back. When it exists, the status line under
the prompt gets a count at its end (for example "2 agents"), shown only while some are running.

## Island content redesign (added 2026-12-18): built as the Messages look

The islands stay, and chats inside them look like Messages. Design:
`docs/superpowers/specs/2026-12-25-messages-look-design.md`.

## MLX Qwen4 (added 2026-12-18)

Wait for an mlx-swift-lm release that includes PR #871, then add `qwen4_moe` and `qwen4_exp` to
`MLXFolder.supportedModelTypes` and the VLM factory.

## Checked in the real app (2026-12-24)

Queue Edit button, working row, MTP and DFlash 2 in the model's settings (get, cancel, get again, chat with tools, delete), and
closing the task card and the picker all work. So do two later fixes: pressing the model name through accessibility closes the open
picker, and Escape closes an open task card first and stops the reply only when pressed again. Left over:

- "Delete file" is grey while the loaded model uses the file, and nothing says why.
- Not measured: time to first token with and without the working row.
- By mouse, not yet tried: clicking the model name under the message box while the picker is open.

Seen once under a full parallel test run, passes alone: `PhoneControlTests.forgetThisPhoneRemovesTheDeviceAndClosesItsConnections`.
One more, seen once on 2026-12-24 and explained: `SocketTests.peerCheckRejects` (a server that hangs up before the client has set up
its socket gives error 22 from `connect`; refused either way).
The answer to "forget this phone" may race the closing of that phone's own connection; check whether the phone could see an error.

## Bismuth against oMLX 0.8.9 (2026-12-24)

Qwen3.8 27B on an M6 with 32 GB, 300 tokens a reply, mean of two (one for the 4,200-token prompt). Rough: Bismuth ran a GGUF
at IQ4_XS and oMLX its own 4-bit files, and replies differ from run to run (oMLX's two code runs with DFlash 2: 19.9 and 31.7).

| tokens/s | Bismuth MTP | oMLX MTP | Bismuth DFlash 2 | oMLX DFlash 2 |
|---|---|---|---|---|
| structured data | 24.5 | 27.5 | 36.4 | 38.9 |
| code | 22.8 | 26.1 | 32.4 | 25.8 |
| with thinking | 18.7 | 21.8 | 29.1 | 29.5 |
| after a long prompt | 16.3 | 20.2 | 24.0 | 23.5 |
| prose | 13.6 | 17.0 | 15.4 | 20.2 |
| reading the long prompt | 216 | 267 | 227 | 251 |

oMLX keeps read chats on disk. The 4,200-token chat's first word took 23.2 s when new and 8.1 s after a restart of oMLX, both
with the model still to load, and 0.4 s when going back to it from another chat.
