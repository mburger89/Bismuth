# Bismuth in the terminal: carrying on a chat from the phone

An addition to `2026-12-07-bismuth-design.md`. It builds on the compaction, task card and slash commands stage
(`2026-12-09-compaction-and-task-card-design.md`), which must be merged first.

## Intent

The user runs local models in Bismuth on their Mac and wants to keep using it when they're away from the computer. In
their words: "basically have the same features but headless and output to the terminal so that I can continue a chat
through Moshi app when on the go". Moshi is the terminal app on their phone that they use to reach the Mac over
SSH/mosh.

So the main case is: a run is going (or a chat is waiting) in Bismuth on the Mac, the user is out, they open Moshi, type
`bismuth`, see where the chat is (task card, last steps, a tool waiting for approval), and carry on: approve, answer,
send the next message, `/compact`, stop. Reaching the Mac (SSH, mosh, Tailscale or similar) is already solved and is not
part of this.

## Approaches

1. **Terminal client that connects to the running app (chosen by the user).** A `bismuth` command talks to the app
   over a private local socket. The app does all the work; the terminal is a second screen on the same chat. If the app
   isn't running, `bismuth` starts it without a window.
2. **Standalone terminal app with its own engine.** Works with the app closed, but loads a second copy of the model
   when the app is open (Qwen3.6 alone is 22 GB), races the app on the same chat files, and can't pick up a run the app
   already has going. Rejected.
3. **A web page the app serves to the phone's browser.** Not a terminal, and adds a network-facing server. Rejected.

## Goals

- **One `bismuth` command, installed from Settings**, that works in Moshi over SSH/mosh and in any Mac terminal.
- **The same chat in both places.** What the user types in the terminal lands in the chat the Mac window shows, and the
  other way round. A run already in progress carries on; an approval given from the phone unblocks it.
- **Parity with the chat screen**, in terminal form:
  - list chats (with what each is doing), open one, start a new one, delete one;
  - read the transcript: user messages, replies as rendered text, thinking (collapsed to one line unless asked for),
    notices, tool steps with their status and a short result, compaction dividers;
  - stream a reply as it's written;
  - send a message, Stop, Rerun, edit and resend the last user message;
  - approve once, approve always, deny a tool that asks first;
  - the task card: show it, edit goal/plan/now-next (as the user, like the panel), clear and undo clear;
  - every slash command (`/compact [hint]`, `/new`, `/model [name]`, `/task`, `/clear-task`, and any added later) with
    the same parsing rules as the composer;
  - the Thinking toggle; switching model (list with fit badges, then pick);
  - attach an image by path on the Mac (the phone can't paste one into a terminal);
  - see load state and errors the top bar shows (loading, failed to load, engine stopped).
- **Starts the app if needed.** With no app running, `bismuth` launches it with no window and no Dock icon, then
  connects. The model and chat reload as on a normal launch.
- **The Mac stays awake for a run.** While a reply is generating or a run is between tool steps, the app holds a
  "prevent idle sleep" power assertion and releases it when the run ends. (Without this a Mac left alone sleeps mid-run
  and the phone finds it frozen.)
- **Survives a dropped connection.** Closing Moshi or losing signal never affects the run. Reconnecting shows what
  happened since, then continues live.

## Non-goals (for now)

- Reaching the Mac from outside (SSH setup, port forwarding, relays). The user already has that.
- A full-screen terminal UI (curses-style panes). Line output that scrolls is more robust on a phone, over mosh, and in
  any terminal size.
- Changing Settings from the terminal (permission level, scopes, the tool step limit, model settings, system prompt).
  Those stay in the Settings window. The terminal can show the current permission level.
- Managing the model library (image support download, LM Studio/Ollama roots).
- More than one person or account. The socket serves only the Mac user who runs the app.

## Anti-goals (would make it a failure even if it works)

- **Any network listener.** No TCP port, no HTTP, no Bonjour. The only way in is a Unix socket that only the user's
  account can open; remote access goes through the user's own SSH.
- **The terminal and the window disagreeing** about a chat (two copies of the session, two writers to a chat file).
- **A slower app.** With no terminal connected the app must do no extra work at all; with one connected, streaming
  frames in the window stay within budget and the per-token cost stays small (see Performance).
- **A tool running without the user's say.** Approvals from the terminal are the user's decision, exactly like the
  buttons; nothing about the terminal bypasses or loosens "Ask first", taint, or the step limit.

## Constraints (from the codebase)

- One app process, one engine helper, one loaded model, one generation at a time. `AppModel` owns the chat list, the
  current `ChatSession` and the sessions still running after the user switched away (`departing`).
- `ChatHost` (`Sources/BismuthKit/Chat/ChatUI.swift`) already lists every action the chat screen has: `send`,
  `send(_:images:)`, `stop`, `rerunLast`, `edit`, `approve`, `deny`, `updateCard`, `clearTask`, `undoClearTask`,
  `compact(hint:)`, `thinking`. Slash commands go through `SlashCommandRegistry.standard` and `SlashParse.parse`. The
  terminal drives these same entry points; it does not get a second implementation of any of them.
- All of this is `@MainActor`. Streaming a reply mutates `ChatLog.blocks` on the main actor.
- The app quits when its window closes (`window.onCloseRequest` stops the engine first). `main.swift` opens the window
  before `app.run()`.
- Chats are saved by `AppModel.persist` to `ChatStore` in the data directory (`BismuthPaths`, overridable with
  `BISMUTH_DATA_DIR`).
- MetalUI owns the app lifecycle (`App`, `openWindow`). A windowless start, a window opened later, and a reopen (Dock
  click, `open -a Bismuth`) may need MetalUI support. Per the standing rule, anything MetalUI lacks is forwarded to the
  MetalUI session, not worked around.

## Design

### Pieces

- **`bismuth`**: a new small executable target (`bismuth-cli` in the package, installed as `bismuth`). It depends on
  `BismuthCore` only (for the wire types and slash parsing), never on MetalUI or the engine.
- **Control server**: new in `BismuthKit` (`Remote/`), owned by `AppModel`, started in `start()`. It listens on the
  socket, authenticates the peer, decodes requests, calls `AppModel`/`ChatHost`, and pushes events to connected clients.
- **Wire types**: shared `Codable` request/event types in `BismuthCore` (`Remote/`), with a protocol version. Blocks
  and the card travel as the existing `ChatBlock` and `TaskCard` types, which already live in `BismuthCore` (their
  `Codable` form is the one `ChatRecord` saves). Block ids are the saved ids, so they are stable across clients and
  reloads.

**Where `/` is handled (Claude's call).** The CLI checks the terminal-only commands first (fixed list below). Any
other line goes to the server as text, and the server runs `SlashParse` with `SlashCommandRegistry.standard`,
exactly as the composer does. The CLI never needs the registry, so it stays Core-only. `/help` asks the server for
the registry's list and adds the terminal-only commands.

**Slash commands from the terminal (Claude's call).** The server runs the standard commands against a small
terminal-side `SlashCommandHost` adapter. That adapter shares every action with the window and differs only where
the window would open something:
- `/compact`, `/clear-task`: same as the window.
- `/new`: makes a new chat current. The window follows (see "One open chat").
- `/task`: returns the card for the terminal to print, instead of opening the panel.
- `/model name`: the same switch as the window. The model is app-wide, and during a run it behaves as the window's
  `/model` does today.
- `/model` with no name: returns the model list (with fit badges) for the terminal to print as a numbered list. The
  user then picks a number.

### The socket

- Path: `<data directory>/control.sock` (so `BISMUTH_DATA_DIR` gives tests and benches their own). The data directory is
  mode 0700; the socket is created 0600.
- If that path is longer than `sun_path` allows (103 bytes; long temp dirs in tests), the socket goes to
  `$TMPDIR/bismuth-<first 12 hex of SHA-256 of the data directory path>.sock`. `$TMPDIR` is already private to the user
  on macOS. The CLI computes the same path.
- On accept, the server checks the peer's uid (`getpeereid`) equals its own and closes the connection otherwise.
- A stale socket file from a crashed app is removed at start when no one answers on it. If another live app answers,
  the second app does not start a server (there is one Bismuth per data directory).
- Messages are newline-delimited JSON. The client's first message is `hello` with its protocol version; the server
  answers with its own version and app version. A major mismatch ends with a clear line ("This bismuth command is from
  a different Bismuth version; reinstall it from Settings.").

### Requests and events (the shape; field names are the builder's)

- Requests, each with an id and a reply (ok, or an error line to print):
  - `chats` → the list: id, title, last change, model, and state (running step N, waiting for approval, generating,
    compacting, idle, failed to save).
  - `models` → the list with fit badges and the disabled reason, plus the current model and load state.
  - `open(chat)` / `new` / `delete(chat)`.
  - `attach(chat, lastBlocks: N)` → a snapshot: the card, the last N blocks, the flags (generating, stopping,
    compacting, thinking), and the permission level. Then live events for that chat until `detach` or disconnect.
  - `send(text, imagePaths)`. The server runs `SlashParse` with the standard registry exactly as the composer does, so
    `/compact` and the rest behave the same; a refused send returns its line.
  - `stop`, `rerun`, `edit(lastUser, text)`, `approve(block, always)`, `deny(block)`, `card(edit)`, `clearTask`,
    `undoClearTask`, `thinking(on)`, `model(id or name)`, `blocks(before: id, count)` (paging back), `quit`.
- Events, pushed only to clients attached to that chat:
  - block appended (the whole block);
  - block changed. For streaming text this is an **append of the new characters**, not the whole block, so a long reply
    costs the same per token as a short one. A tool block's change carries its new status and, once settled, a short
    result (the first ~20 lines; the full result is fetched with `blocks`).
  - blocks removed (an edit or rerun cut the log back);
  - card changed; flags changed; load state changed; approval needed (block id, tool, one-line arguments).
- App-wide events (any client): chat list changed, model load state changed.

### One open chat, shared (Claude's call)

The app has one open chat at a time (`AppModel.current`), and the terminal works on that same chat. The window and the
terminal are two screens on one session, so they cannot disagree.
- `bismuth` with no argument attaches to the current chat.
- `open`, `new` and `/new` from the terminal make that chat current, so the window follows. This is the same as picking
  it in the sidebar.
- Switching away from a chat that is generating stops its reply, exactly as the sidebar does today (`retire` stops it
  and keeps it until it has saved). The terminal asks first: "Chat 2 is still running; switching stops it. Switch?
  [y/N]".
- No background sessions. Today a chat you leave stops, and there is one engine and one generation at a time.
  Background runs would mean reworking session lifetime and engine claiming for a case the user didn't ask for (two
  runs at once).
- Every attached terminal gets a "chat switched" event when current changes (from the window or from another
  terminal). It prints the line and re-attaches to the new current chat.
- A terminal can't send into a chat while the window's chat is mid-reply, because it is the same chat: the composer's
  rule applies (Stop first). `send` while generating is refused with the line the composer would show.

### Starting without a window

- `bismuth` connects to the socket. If nothing answers, it starts the app and waits up to 15 s for the socket,
  printing "Starting Bismuth…".
- **How the app is started (Claude's call, revised after the final review):** the CLI resolves its own path through
  the symlink and finds the `Bismuth` executable beside it, then:
  - In the bundle (the CLI is `Contents/Helpers/bismuth`, the app `Contents/MacOS/Bismuth`) it starts the app through
    LaunchServices: `/usr/bin/open -g -a <Bismuth.app> --env NAME=VALUE ...`, with only the `BISMUTH_*` variables
    from its environment (`BISMUTH_DATA_DIR`, `BISMUTH_APP`), and `--args --headless` once that flag exists. The
    reason: the phone starts the app from an ssh or mosh session, and a process spawned straight from there lives
    in sshd's session and may not reach the window server, while `open` starts it in the console user's GUI
    session. An earlier version of this note rejected `open` because it "drops the environment"; `--env` carries it.
    `open` returns at once, and the CLI still waits up to 15 s for the socket.
  - In a `swift build` directory, both sit in the same folder, and there is no bundle: the CLI runs the executable as
    a detached child (`posix_spawn` with `setsid`, stdio to /dev/null) with the environment passed through. The
    tests' fake app takes this path too.
  - `BISMUTH_APP` overrides the path.
  - Not verified over a real ssh login (key-based `ssh localhost` is refused on the development Mac); the argument
    building is unit-tested, and the hands-on checklist has the ssh check.
- `--headless` is parsed in `main.swift`: no window, no Dock icon (accessory activation), and the usual `start()`
  (chat list, last model reload). Window creation and `onCloseRequest` move into a function that runs at launch
  without the flag, or on reopen.
- Quitting a headless app: `bismuth quit`, or it stays until the user quits it.
- When the user opens Bismuth normally while a headless one runs (Dock, Finder, `open -a`), the running app shows its
  window and becomes a regular app. Closing that window quits as today.
- **MetalUI and the build order (Claude's call):** the socket server, protocol and CLI come first and are built and
  tested against the normal windowed app. Headless launch is the last task.
  - MetalUI may lack a windowless run loop, a later `openWindow`, reopen events, or activation policy changes. Each
    gap is forwarded to the MetalUI session when this stage starts, so it has time.
  - If a gap is still open at that last task, the stage merges with `bismuth` starting the app with its window (same
    spawn, no `--headless`). Headless follows when MetalUI lands. The feature works either way from the phone; only
    a window appears on the Mac.

### Staying awake

`AppModel` holds an `IOPMAssertion` (prevent idle system sleep, reason "Bismuth is running a model") from the start of
a reply or tool run until the run ends, stops, fails or is cancelled. One assertion app-wide.
- **Approval waits count as running (Claude's call).** A run waiting for approval is exactly when the user reaches
  for the phone, and a sleeping Mac can't be reached over SSH.
- The wait is capped at 2 hours. After that the assertion is released (the run keeps waiting) and comes back when
  the run moves again.
- It does not prevent sleep on lid close or low battery. That is macOS's rule and is stated in the hands-on doc.

### Approvals

- `approve` and `deny` are first-wins and idempotent. Answering a block that is no longer waiting (the window or
  another terminal got there first) returns "Already answered." and does nothing.
- The attach snapshot includes any tool block already waiting, and the terminal prints its approval prompt straight
  away.
- With no terminal attached and no window (headless), a waiting run simply waits, as it does today with the window
  unattended. `bismuth chats` lists the chat as "waiting for approval".

### The terminal side

```
$ bismuth                      # the chat the window shows, or the most recent one
$ bismuth chats                # list
$ bismuth open 3               # by number in the list, or by title prefix
$ bismuth new ["first message"]
$ bismuth models               # list with fit
$ bismuth quit
```

Inside an open chat, a prompt reads lines:

- A plain line is sent. Slash commands work as in the composer. `//` sends a literal `/`.
- A few terminal-only commands, which share the `/` space but never reach the model: `/approve` (`/a`), `/always`,
  `/deny` (`/d`) for the waiting tool; `/stop`; `/rerun`; `/edit` (opens the last user message in `$EDITOR`, or takes
  the new text inline); `/thinking on|off`; `/show N` (full result of tool step N); `/more` (older blocks);
  `/attach <path>`; `/chats`; `/exit` (detach). An unknown `/word` is sent as a message, as in the composer.
- Ctrl-C while generating sends Stop. Ctrl-C at an idle prompt, or Ctrl-D, detaches. Detaching never stops a run.
- While a tool waits for approval, the prompt shows it in full:
  `▸ run_shell  swift test --filter Tokenizer   needs approval  [a]pprove once  [A]lways  [d]eny`
  A single `a`, `A` or `d` line answers it.
- Output is plain lines with ANSI styling (bold, dim, colour for status), wrapped to the terminal width, and no colour
  when `NO_COLOR` is set or output isn't a TTY. Markdown is rendered lightly: headings and emphasis styled, code
  blocks indented and dimmed, links as `text (url)`. Thinking shows as one dim line ("Thinking… 412 words") unless
  `/thinking show` is on. Tool steps show as one line each with status and duration, and their short result
  beneath. Compaction shows as `── Compacted N steps ──`.
- On attach the terminal prints the card (goal, plan with ticks, now/next) and the last 20 blocks, then streams.
- `bismuth chats` and `bismuth models` also take `--json` for scripts.
- If the connection to the app drops (the app quit or crashed), the terminal says so and exits non-zero; the user runs
  `bismuth` again.

### Install

Settings gets a row: **Command-line tool: Install `bismuth`**. It symlinks `~/.local/bin/bismuth` to the CLI inside
the app bundle (`Contents/Helpers/bismuth`). If `~/.local/bin` is not on the login shell's PATH, the row shows the
line to add to `~/.zprofile`. Nothing is written outside the user's home, and no admin prompt is needed. Uninstall
removes the symlink. The bundle script builds and signs the CLI with the helper.

### Performance

- No client connected: no observers, no encoding, no extra work per token (measured: per-token main-actor cost
  unchanged vs master).
- One client attached and streaming: per-token main-actor cost under 0.05 ms (event building only; encoding and socket
  writes off the main actor), and window frames within budget while streaming with the client attached.
- Attach snapshot of the last 20 blocks of a 1,000-block chat: under 20 ms main-actor time.
- A slow or stalled client (phone on bad signal) never blocks the app. Its outgoing buffer is bounded. When the buffer
  is full, the server drops that client's stream and sends "fell behind, reattaching", then a fresh snapshot.
- CLI start to first output with the app running: under 150 ms.

### Testing

- Wire types round-trip; a version mismatch is refused with the line above.
- Server tests on `BismuthFakeEngine`:
  - send, stream, stop;
  - approve and deny, with a terminal approval unblocking a run the window started;
  - slash commands through the server match the composer;
  - an edit cuts the log for both;
  - a second client sees the same events;
  - a client from another uid is refused (simulated);
  - a stalled client is dropped without blocking.
- CLI tests: rendering of each block kind at 40 and 100 columns, `NO_COLOR`, approval prompt, Ctrl-C behaviour (Stop
  vs detach).
- Headless launch test with a temp `BISMUTH_DATA_DIR`: `bismuth chats` starts the app windowless, lists, and
  `bismuth quit` ends it with no `bismuth-engine` left.
- Live: Nemotron 4B, start a multi-step run in the window, attach from a second terminal over `ssh localhost`, approve
  a step, send a message, `/compact`, detach, and confirm the window shows the same chat.
- Hands-on doc `docs/terminal-hands-on.md` for the user to try from Moshi.

## What's left to the builder

- Field names and exact JSON of the wire types; how events are derived from `ChatLog` changes (a change feed on the
  session is preferred over diffing).
- The terminal's line editor: plain `readLine` or a small line-editing layer. No third-party dependency.
- Exact wording of terminal lines, within the app's existing copy style.
- The order of tasks within the build order above.
