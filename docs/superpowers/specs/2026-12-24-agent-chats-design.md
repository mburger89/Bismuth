# Chats with Claude and Codex: design

Status: approved 2026-12-24, and the change after the first real messages 2026-12-25. Where they differ, the change counts. Built 2026-12-25; what is left
is listed in `docs/future-features.md`.

## What and why

Chat with Claude or Codex in Bismuth, on the subscription the user already has. Bismuth starts the command line program the
user installed and signed in to, and shows its answers like any other chat. The purpose is chatting, not coding: Alloy is the
place for agents that work on files.

**Goals**

- Claude and Codex can be chosen where models are chosen, and a chat with them feels like a normal Bismuth chat.
- It is always clear that such a chat leaves the Mac. A local chat never goes online by accident.
- The agent can search the web. It can't change files or run commands.
- Local chats stay exactly as they are, and cost nothing extra in speed, memory or start time.

**Not in this version:** Gemini, OpenCode, Goose and other agents; work in a project folder; an Effort menu for agents;
Bismuth's own tools inside agent chats; an Anthropic `/v1/messages` endpoint.

**Would make it a failure:** a message sent online that the user thought was local; Bismuth reading, storing or passing on a
login; an agent that changes a file; the user's coding setup (hooks, MCP servers, project notes) running in a chat. One known exception:
Codex always reads its own global notes file, `~/.codex/AGENTS.md`, if there is one. Settings says so in the Codex row when the file exists
(Bismuth only checks that it is there).

## Approaches

1. **As Alloy does (chosen by the user).** Claude directly over its stream of JSON lines; Codex through `codex-acp`, the
   adapter for the shared agent protocol (ACP). Proven code exists in Alloy. Two connections to look after.
2. **Both directly.** Most control over Codex, but its side would be all new, on an interface marked experimental.
3. **Everything through adapters.** One connection, but Claude would need an extra program installed.

## What was checked (2026-12-24)

Measured by pointing the programs at a fake server on this Mac, with throwaway settings folders and no account.

| | Offered to the model without limits | With the limits below |
|---|---|---|
| Claude Code 2.1.358 | not measured | `WebSearch`, `WebFetch` only; the user's CLAUDE.md is not sent |
| codex-acp 2.8.0 (its own Codex 0.170.0) | 13 tools, among them `exec_command`, `apply_patch`, `view_image` | `web_search`, `apply_patch`, `request_user_input`; the user's Codex `AGENTS.md` **is still sent** |

- `apply_patch` can't be switched off through the adapter, so the read-only mode and Bismuth's own refusals (below) stop it.
- The adapter brings its own Codex. Bismuth uses that one and never sets `CODEX_PATH`.
- `claude --bare` can't be used, as it does not read the subscription login. `--safe-mode` keeps the normal login according to
  its help text; not yet tried with a real account.
- The adapter carries out messages that start with `/`, among them `/logout`.
- Not settled by either company's published rules: whether another app may start the installed program on a subscription. Anthropic
  forbids apps from offering a Claude.ai login or handling its credentials. Look at this again before a public release.

## Change after the first real messages (approved 2026-12-25)

One "hi" each was sent on the user's subscription, then Codex was measured again with a real setup against the fake server.

- **Claude: works as designed.** `--safe-mode` keeps the subscription login; `WebSearch` and `WebFetch` are the only tools; no commands, skills or
  servers; the answer was complete after 0.9 s.
- **Codex: answers (2.4 s), but the settings passed through `CODEX_CONFIG` reach only the chat itself.** The app-server around it still
  reads the user's own Codex folder. It started the user's MCP servers although they were switched off for the chat, and it sent a
  second request of its own, to a small model, that did offer commands (`exec_command`).
- The chat model (`gpt-5.6-sol`) is offered other tools than the older model measured first: `exec`, which runs small scripts, and tools for
  helper agents. With the limits, a script can only call `apply_patch` and the lookups for MCP servers, not `exec_command`.

**Bismuth gives Codex a folder of its own** (`CODEX_HOME`, in Bismuth's data folder) with a settings file Bismuth writes: the same
features off, web search as chosen, no servers. Measured this way, only the chat's own request was sent, without commands. The user's
`AGENTS.md`, servers, hooks and history stay out entirely, so the exception under "What and why", the notice about that file and the
`CODEX_CONFIG` line under "Starting them" no longer apply.

**The price:** the user signs in to Codex once more, for this folder. Settings shows the command to run in Terminal
(`CODEX_HOME="…" codex-acp login`). Codex then keeps that login in the folder itself; Bismuth never reads or copies it, there or in the
user's own Codex folder.

**Still to prove, first thing in the build, before any Codex screen is made:** that web search is offered to this model with a real login (against the
fake server it was not listed), that no server or helper program is started, and that helper agents get no commands either. The second safeguard also stops
a reply that starts a helper agent. If this can't be shown, Codex waits and Claude goes first.

## Codex on the sign-in that is already there (2026-12-25, wins over everything above and below about Codex)

The user asked to just use the Codex that is already signed in. Measured with three real messages and the fake server: this works, and more simply.

- **Bismuth starts the user's own `codex` as `codex app-server`** and speaks its JSON protocol. No `codex-acp`, no folder of its own, no second sign-in. Settings
  shows `brew install --cask codex` and `codex login`. Status: `codex login status` (exit code).
- **Limits are given on the command line, for this run only,** and reach the whole program: the features listed in the plan off, `notify=[]` (the user's setup
  started a program after every answer), `skills.include_instructions=false`, `web_search` as chosen, and `mcp_servers.<name>.enabled=false` for each server the
  user has. Their names come from `codex mcp list --json`; nothing else of that output is kept or logged. If the list can't be read, nothing is started.
- **The user's skills are switched off for the thread** (`skills.config`, by the names `skills/list` gives): "$name" in a message otherwise sends that
  skill's file. If the list can't be read, no thread is started. A skill added while the program runs restarts it before the next message.
- `code_mode_host` stays on: newer models search through a script tool. With the limits such a script reaches only the web, `apply_patch` (refused, read-only) and
  reading from MCP servers (none are on). No command tool exists, in the chat or in a helper agent. A counter-check with commands switched on was noticed.
- **Proof with the real sign-in:** three web searches, right answer after 11 s; `ls`, `ls` through a helper and creating a file all failed; only `codex` and its
  `codex-code-mode-host` were started; the user's servers stayed off.
- Codex offers `turn/steer` and `turn/interrupt`, so Steer is offered for Codex too if the tests show it reliable.
- The user's `~/.codex/AGENTS.md`, if there is one, is still sent. Settings says so, as under "What and why".
- Seen on one Mac: `codex` started, but its script helper hung because macOS held it back. Then an answer that needs a search doesn't come; the lines for a program
  that isn't starting or is silent cover it.

## What the user sees

**Settings, "Claude and Codex":** a switch, off at first, with the text "Chats with Claude and Codex are sent to Anthropic or
OpenAI, or to another service if you set one up in Claude Code or Codex. They go through the program you installed, on your
own account. Your other chats stay on this Mac." Below it, one row per agent: "Ready",
"Not installed" with the install command to copy, or "Not signed in" with the command to run in Terminal. Bismuth installs
nothing and never shows a sign-in of its own. A second switch, "Let them search the web", is on at first.

**Model picker:** with the switch on, a heading "Online, on your account" under the local models:

```
Models                                    x
  ✓ Qwen3.6 35B                    Fits
    Qwen3.5 4B                     Fits
Online, on your account
    Claude Opus                    Leaves this Mac
    Claude Sonnet                  Leaves this Mac
    Codex                          Leaves this Mac
Add model…
```

Claude's rows are the short names the program accepts (`opus`, `sonnet`, `haiku`, `fable`), so they follow new releases. Codex has
one row (its default model) until it has been started once; then one row per model it reported, without the effort variants.

**A chat belongs to one side from its first message.**

- In an empty chat, choosing a row sets what the chat uses.
- In a chat with messages, crossing between local and online, or between Claude and Codex, starts a new empty chat and takes the
  unsent text and pictures along. Nothing already said is carried over.
- Between two models of the same agent, the chat goes on with the new model.
- New chats start with the local model that was last chosen, never with an agent.

**In the chat:** the status line shows the agent and model, then "Leaves this Mac", for as long as the chat is open. In the sidebar the
chat has a small cloud mark. Text, thinking, web searches (as tool rows), the working row, Stop, queued messages, editing, retry,
pictures, search and the chat's name work as usual. "Steer" is offered for Claude; for Codex only if the adapter's
steering extension proves reliable, otherwise the button is not shown and messages queue.

**Not shown in these chats:** the task card, `/compact` and its summaries, the context fill, tokens per second, the thinking
switch and model settings. The agent looks after its own context.

**iPhone and terminal client:** existing agent chats can be read and continued there, since the Mac does the work. Starting one,
or choosing an agent, is only possible on the Mac. Both show the name the Mac sends, which for these chats is for example "Claude Opus · Leaves this Mac" instead of the local model's
name. The cloud mark on the phone is a later change to that app. Choosing a local model from the phone or terminal while in an agent chat
is refused with "This chat belongs to Claude. Start a new chat to use a local model." If an agent was already chosen in the window's
empty chat, the terminal may send its first message.

**The local model server never offers Claude or Codex.** That would pass a personal subscription on to other programs.

## How it works

**Where it connects.** `ChatSession` keeps the log, queue, saving and Stop. Its reply loop gets a second path: a chat with an agent
hands the message to an `AgentConversation` and applies the events that come back; it never takes the engine's turn, loads a model,
reads ahead or saves pieces of a read chat. A local reply and an agent reply can run at the same time. Switching the local
model must not stop agent replies or count them among those it would stop, as it does with every running reply today.

**New module `BismuthAgents`** (no interface code), with one type of event for both agents: text, thinking, tool started, tool finished,
permission asked, models known, finished, failed. Behind it, `ClaudeConversation` and `CodexConversation`. Bismuth's own process
and JSON-RPC code (made for MCP servers) carries both, so only the knowledge of the formats comes from Alloy.

**Finding the programs.** The login shell's `PATH` is looked up only when the switch is on, on opening the picker, Settings or an agent
chat, and off the main thread. Only `PATH` is taken from the shell, so an API key set there is not used by accident.

**Signed in or not.** Settings asks Claude with `claude auth status`, and Codex through the adapter's own `codex-acp cli login status`, on
opening the page and never at launch. An agent that says in a chat that it needs a login gets the same "Not signed in" line.

**Starting them.** Each runs in its own empty private folder in Bismuth's data folder.

- Claude: `-p`, JSON lines in and out, partial messages, `--safe-mode --strict-mcp-config --disable-slash-commands`,
  `--tools` and `--allowedTools` with `WebSearch,WebFetch` (or `--tools ""` with web search off), `--permission-prompt-tool stdio`,
  `--model`, `--session-id` or `--resume`, and a short neutral `--system-prompt` in place of the coding one. Its environment has
  `CLAUDE_CODE_DISABLE_ATTACHMENTS=1`: without it a file named with "@" in a message is read and sent, with no tool call to refuse.
- Codex: `codex-acp` with `INITIAL_AGENT_MODE=read-only`, `NO_BROWSER=1` and `CODEX_CONFIG`: command, app, browser, computer, picture, plugin,
  hook, goal, skill and helper-agent features off, `project_doc_max_bytes` 0, `web_search` `live` or `disabled`, and every MCP server
  the session reports switched off.
- The new prompt text goes through the allowlist of `NoContentSteeringTests`. It only says that this is a chat in a Mac app and that
  answers are shown as Markdown.

**Second safeguard, for both.** Bismuth refuses every permission request. If an agent starts any tool other than web search or
reading a web page, Bismuth stops the reply and says so: "Codex tried to use a tool that isn't allowed in chats, so the reply was stopped."
A renamed setting in a later Codex therefore ends a reply instead of opening the Mac. A refused `apply_patch` is only refused, not stopped.
In safe mode, Claude's built-in fetches still run on this Mac.

**Messages starting with `/`** that Bismuth doesn't know are sent as plain text and never carried out by the agent. A test proves this
for `/logout` with both.

**Remembering the conversation.** The agent keeps its own session; the chat file stores the agent, the model and the session's id. The
program stays running for 5 minutes after the last reply, then ends, and the next message resumes the session.
If the session is gone, or the chat was cut back by an edit or retry, Bismuth starts a new session and puts the chat so far in front of the
message as text, once. Earlier pictures go with it, newest first, as far as one message allows; the rest are named in the text. This is
one path for both agents.

**Videos** can't be sent to an agent: attaching one shows "Claude can't watch videos." and leaves the message as it is.

**Older versions of Bismuth** would continue an agent chat with the local model and not say so, because they ignore fields they don't know.
Agent chats are therefore saved in a form an older version can't read: it skips such a file, counts it as unreadable and leaves it as it
is. Local chats keep today's format, so they still open everywhere.

**Deleting a chat** deletes Bismuth's file. The agent's own copy stays in that program's history, which Bismuth doesn't touch.
The text in Settings says so. (The Mac's sidebar deletes without asking today, and that stays.)

**When something goes wrong**, the chat gets one plain line, and the message stays so it can be sent again:

| What happened | Line |
|---|---|
| Not installed | "Claude Code isn't installed. See Settings." |
| Not signed in | "Claude Code isn't signed in. Run `claude auth login` in Terminal." For Codex: `codex-acp login`. |
| Usage limit | the agent's own text, with the time it resets when given |
| No network | "Couldn't reach Anthropic. Check your connection." |
| The program stopped | "Codex stopped unexpectedly. Send again to restart it." |
| Nothing for 10 minutes | the reply is stopped, with a line that says so |
| macOS holds the program back | after 20 seconds without a first answer: "Codex isn't starting. macOS may be waiting for you to allow it." |

**Privacy.** Bismuth never reads, stores or logs a login, and never logs messages. Programs it started end with the chat, on quit and
when the switch is turned off. Chats already there stay readable with the switch off; sending says that it is off.

## Room for picture making

Text to image as a tool in any chat comes next, with its own design. Agent chats will need a way to call a Bismuth tool: both agents
accept an MCP server at start, so `AgentConversation` takes a list of them, empty in this version. The second safeguard's list of
allowed tools is one value, so that tool can be added there. Nothing more is built for it now.

## How it is tested

- Fake Claude and fake `codex-acp` programs play recorded, cleaned conversations. Tests never start the real programs, use the
  network, the real home folder or the login shell.
- Tests for: arguments and settings, exactly; each kind of event; a cut-off line; Stop at each stage; a forbidden tool; every line in the
  table above; `/logout`; edit, retry and resume; crossing between local and online; nothing started with the switch off.
- A check script repeats the fake-server measurement above against the installed programs, to be run when they are updated.
- Before anything is built: one short message each to Claude and Codex with exactly the limits above, on the user's subscription and only
  after the user says yes. It shows whether `--safe-mode` keeps the login. If not, `--restricted` with `--setting-sources ""` is tried the
  same way; if neither works, the design comes back to the user.
- At the end, a check in a test copy of the app with the real programs, again a few short messages and again only after a yes.
- Local chats are measured before and after: start time, memory and writing speed must not get worse.

## Before publishing

The README says "no account and no cloud service". That stays true with the switch off; the README and website need a sentence about this
feature, and the open question on the rules needs an answer. Publishing is a separate decision.

## Calls made without asking

Older versions skip agent chats; no videos; clients can't move an agent chat to a local model; no new question before deleting. Off at first in Settings; the chat stays on one side; web search on; refusing instead of asking; 5 minutes; no Effort menu; the phone can continue
but not start these chats; the server never offers them; the agent's own history is left alone.
