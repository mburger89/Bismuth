# Preferences from AGENTS.md and CLAUDE.md

Short design, approved 2026-12-25. The user chose personal and project files. Built after the Messages look.

## Why

People already keep their preferences for coding agents in `AGENTS.md` or `CLAUDE.md`. Bismuth should follow them too, without
writing them down again. The user's rule: the files only add to Bismuth unless the user says otherwise.

## Today

A chat with a local model starts with the model's own system prompt from its settings, and nothing else of the user's. A chat has no
project; it has its own work folder and the folders allowed in Settings.

## What changes

1. **Personal file.** `~/.codex/AGENTS.md` or `~/.claude/CLAUDE.md`, or another file the user picks. One is used: the picked one, else
   `AGENTS.md`, else `CLAUDE.md`. Its text follows the model's system prompt in every chat with a local model.
2. **Project file.** When a chat first opens, lists or runs something in a folder the user allowed, Bismuth looks for `AGENTS.md`, else
   `CLAUDE.md`, in that folder and upwards, no higher than the allowed folder. The nearest one is added once, with that step's result,
   and the step names it. It is kept when the chat is shortened.
3. **Only adding.** The files never change permissions, tools, model settings or the app's other settings. Where a file and the
   model's system prompt differ, the system prompt applies. What the user writes in the chat applies over both. A choice at the
   personal file, off at first, lets that file win over the system prompt instead.
4. **Settings.** A card "Your preferences" in Settings, Models: a switch each for the personal file and project files (both on), the
   file in use with its size, an icon that shows the text exactly as it is sent, and one to pick another file.

## Limits

- At most 16 KB of a file, and never more than a tenth of the chat's context. A longer file is cut at a line end, and a note says so
  and names the file, so the model can read the rest.
- The personal file is read when a chat gets its first message and stays the same for that chat. An edited file counts from the next
  chat, because changing the start of a chat makes the model read all of it again.
- Bismuth only reads these files. Nothing in them leaves the Mac by itself.
- A file in the chat's own work folder is never used: it may have been downloaded.
- Links out of the allowed folder are not followed, and the protected places stay protected. `@file` lines are left as they are.
- Chats with Claude and Codex are unchanged; those programs decide themselves what they read.

## Safety

A project from someone else can carry an `AGENTS.md` written to mislead. It can't raise any permission: a command still asks as
the chat's level says. The step shows which file was added. At Full access nothing asks, as with any other file the model reads there.

## No steering

The files are the user's own words. Bismuth adds only a line saying which file the text is from and how it ranks, and the note about a
cut. Both go on the allowlist of `NoContentSteeringTests` on purpose.

## Approaches

- **Personal and project files** (chosen): covers what the user already wrote for both.
- Personal file only: simpler, but a project's rules would be missed.
- A project folder for each chat, with its file read at the start: the clearest for coding, but a larger change to how chats work.

## Shared with the agent for coding apps

`bismuth-cli acp` (built from the Alloy side) reads the same files for its work folder. Finding, cutting and framing them is one piece
of code in BismuthCore, used by both.

## Tests

Which file wins; nearest folder and the upper bound; links out; the work folder left out; the cut and its note; the same text for the
whole chat, also after a restart; kept after shortening; both switches; a chat without files sends exactly what it sends today.

## Left to the builder

The words of the two added lines, the look of the note on a step, and how the text is stored with a chat.
