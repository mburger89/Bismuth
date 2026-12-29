# Limits for Claude and Codex chats

Status: feature asked for by the user on 2026-12-25; drawn in Sketch ("9 Messages" row); built.

## Why

Chats with Claude and Codex run on the user's own subscription, which has limits per time window. Today Bismuth only
says that a limit was reached. The user wants to see how much is used before that happens.

## What it does

- **Ring in the message box.** In a Claude or Codex chat the ring shows the limit that is closest to full (in local chats
  it stays the context). Pointing at it lists every limit reported: name, percent used, when it starts again.
- **Settings, Claude and Codex.** Each program that is ready lists the same limits, when they were last checked, and
  "Check now".
- **Limit reached.** The chat says which limit it is and when it starts again, and the chat's row says so too.
- Colours follow the context figures: amber from 70 %, red from 85 %.
- Nothing is shown when the program reports no limits (for example with an API key or another service). A missing figure
  is never guessed or shown as 0 %.

## Where the figures come from

Only from the installed programs. Bismuth never reads a sign-in and never calls a provider itself.

- **Codex** (checked in the protocol types of codex-cli 0.180.0): `account/rateLimits/read`, and
  `account/rateLimits/updated` while a chat runs. Each window has `usedPercent`, `windowDurationMins` and `resetsAt`.
  Updates are partial and are merged into the last full answer.
- **Claude**:
  - `rate_limit_event`, while a chat runs: status, `resetsAt`, and sometimes `utilization`, one window at a time.
  - `/usage`, asked of a program started for this alone (tried once on 2026-12-25 with Claude Code 2.1.358 and the
    user's yes). The program answers it by itself: no model, no tokens, no cost, nothing in the prompt history. The
    assistant line has `local_command_run` and `usage_report.rate_limits.limits`, with `kind` (`session`, `weekly_all`,
    `weekly_scoped` with a model's name), `percent` and `resets_at`. The text of the answer holds details about the
    person's own use and is never shown, logged or saved.

Anthropic calls `usage_report` experimental, so its shape may change.

## How Claude is asked

- Only Claude Code 2.1.358 or later, by `claude --version`, asked right before every check (status refreshes keep a
  recent answer while the file is unchanged). An older version, or one that isn't three numbers, isn't asked, as `/usage`
  might reach a model there as text. Empty output or a crash is a failed check.
- The chat flags without `--disable-slash-commands`, with `--no-session-persistence`, no tools, no tool server, no web.
- Once "/usage" is sent, only the program's greeting, its notices (`system` lines about hooks, plugins, commands and
  the session, and a `status` with null) and its local answer are expected. Anything else (a result without
  that answer, a rate limit event, any model or stream event, a greeting whose commands lack "usage", a timeout or an
  early end without an answer) ends the program at once, and Claude isn't asked again until Bismuth is restarted. The
  settings page says so, and known figures stay. A local answer that is unreadable or an error is only a failed check.
- When: opening the settings page with the last full check over 5 minutes old, "Check now", and after a Claude reply
  with the same age. After a failed check the automatic ones wait 5 minutes. Never on a timer, never twice at once.

## What an answer changes

- `rate_limits` null or missing means Claude Code couldn't get them: a failed check, which keeps what is known.
- An answer without `usage_report` (an API key), or with `limits` null, reads "No limits reported" when nothing is known,
  and is a failed check when figures or a refusal are. An empty list clears the figures.
- A refusal ends at its reset time, on an "allowed" event, or when a figure below 100 % comes for a window that starts
  again more than a minute later. Claude's answer leaving a window out ends nothing. (Codex's full report does.)
- Model windows are matched by family (Opus, Sonnet, Haiku, Fable).

## Notes

- Window names come from the window's length or kind, since a plan can have other windows than 5 hours and a week.
- Not tried with the real program: `--no-session-persistence` with `/usage`, and what an API key answers.
