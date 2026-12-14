# MCP servers hands-on checklist

Bismuth can use tools from MCP servers. Each line says what to do and what "good" looks like. Settings has a tab called
"MCP servers".

Tools used here: the `add` tool and friends come from a fake server, `BismuthFakeMCP`. Build it once with
`swift build --product BismuthFakeMCP`. Its path is `.build/debug/BismuthFakeMCP`. The flag `--tools 100` gives it 100 tools.

## What the real-server check found (2026-12-10)

An automated check imported the six servers from your Claude Code config into a temporary folder and listed their tools.
It made no tool calls and wrote nothing to your real Bismuth settings. Your scopes were read from `permissions.json`:
your home folder is readable, nothing is writable, and the network is on. Every server was stopped afterwards, and no
child process was left.

| Server | How it runs | Result |
|---|---|---|
| browse | local program | Works sandboxed. 3 tools. |
| comfy-mcp | local program | Works sandboxed. 41 tools. (It lists tools without ComfyUI running. Calls need ComfyUI on `127.0.0.1:8188`.) |
| github | web address | Works. 46 tools. The token came from your Claude config and went to a temporary memory store. |
| kicad | `/usr/bin/python3` | Fails sandboxed with "The server stopped (exit code 1)". Works only unsandboxed: 8 tools. |
| kicad-buddy | local program | Works sandboxed. 62 tools. (Calls need KiCad running.) |
| memory | `node` | Works sandboxed. 6 tools. |

Why `kicad` fails sandboxed: `/usr/bin/python3` is Apple's stub. It looks up Xcode's tools in places the sandbox does not
open. Ways out: set the command to a real Python (for example the Homebrew one); switch on "Run without the sandbox" for
this server; or, for everything at once, switch off "Use the sandbox" in Settings, Permissions. Bismuth did not loosen
the sandbox for this. See `docs/mcp-followups.md`.

## Measured numbers

Taken on 2026-12-10 with Nemotron 4B (Q4_K_M, context 8,192), with the sandbox switch on.

| What | Result |
|---|---|
| Finding a tool among 500 (index, search, render) | 8.21 ms (limit 20 ms) |
| Starting the app with 6 servers set up, against 0 | +0.18 ms (debug build). No server starts. |
| The 6-server catalogue plus `find_tools` | 272 prompt tokens |
| First message in a lookup chat, against a chat without MCP | +292 ms (cold), +12 ms (warm) |
| Live run: "add 17 and 25" with the fake server, 5 tries | 5 of 5 right |
| The lookup grammar on Nemotron | +0 ms per token (this model's tool format uses no grammar) |

## Import your servers

- [ ] **Open the tab.** Settings, "MCP servers". Good: the master switch "Use MCP servers" is on and the list says "No MCP servers yet." if you have none.
- [ ] **Import.** Click "Import…". Good: the sheet lists your Claude Code servers (and Claude Desktop, Cursor and LM Studio servers if they exist). It says Bismuth reads these files and never changes them. Secrets go to your Keychain.
- [ ] **Pick and import.** Tick `browse`, `memory` and `github`, click "Import". Good: three rows appear with status "Not started". Nothing runs yet. Check Activity Monitor: no `node` or `browse` child of Bismuth.
- [ ] **Your files are untouched.** Good: `~/.claude.json` has the same modification time as before.
- [ ] **A server with a secret.** Open `github` with "Edit…". Good: the token shows as a "Secret" row, and the value is not shown in clear text.

## Switch one off

- [ ] **Off.** Switch off the toggle next to `memory`'s name in its row. Good: its status goes to off, and its tools disappear from the tool list of a new chat.
- [ ] **On again.** Switch it on. Good: its tools come back after it lists them.
- [ ] **Master switch.** Switch "Use MCP servers" off. Good: every server stops (no child processes) and no MCP tool is offered. Switch it on again.

## Mark a tool safe

- [ ] **Open a server.** "Edit…" on `memory`, then the "Tools" list. Good: each tool has a "Mark as safe" switch. A "says read-only" label is only what the server claims. Bismuth does not trust it.
- [ ] **Ask first.** In a new chat with the permission level Trusted, ask for something that uses an unmarked tool. Good: Bismuth asks before it runs. Allow once.
- [ ] **Mark it safe.** Switch "Mark as safe" on for that tool and ask again. Good: it runs without asking.

## A lookup chat with GitHub (needs a token)

- [ ] **Token.** `github` is imported with its token. If the import found none, edit the server, open its "Secret" row and paste a token with the scopes you want. Without one the row says "Needs a value".
- [ ] **Always look tools up.** Switch "Always look tools up" on. Good: the explanation says the model asks for tools by name first.
- [ ] **Ask.** In a new chat: "Use GitHub to list the open issues of one of my repositories." Good: the model first calls `find_tools`, then a GitHub tool. The steps read `find_tools` and then `github · <tool> <first argument>`.
- [ ] **The system prompt stays small.** Good: the chat does not slow down at the first message compared with a chat without MCP. (Measured: "First message in a lookup chat" in the table under [Measured numbers](#measured-numbers).)

## Approve an outside-content step

- [ ] **Default.** A server's "Brings in other people's text" switch is on by default. Good: its explanation says results are treated like web pages.
- [ ] **Taint.** Run a GitHub tool that returns text from issues. Then ask for a step that writes or runs a command. Good: Bismuth asks for approval, and the reason says "this reply read outside content."
- [ ] **Allow once.** Good: the step runs once and asks again next time.

## Network off

- [ ] **Turn the network off.** In Settings, Permissions, switch off "Let the model search and read web pages". Good: `github` (a web address) disconnects at once, even if it is local. A local program restarts without network access. A server running unsandboxed stops.
- [ ] **A server with its own network switch on.** Good: the global switch still wins. Its status says "Network is off."
- [ ] **Back on.** Turn the network on again and click "Restart" on `github`. Good: it connects and lists its tools.

## The Unsandboxed badge

- [ ] **Run without the sandbox.** "Edit…" on `kicad` (or any local server), switch "Run without the sandbox" on. Good: Bismuth asks you to confirm, and the row shows a red "Unsandboxed" chip.
- [ ] **In a chat.** Use one of its tools. Good: its step shows the red `Unsandboxed` chip.
- [ ] **Sandboxed servers show no chip.** Good: `browse` and `memory` steps carry none.
- [ ] **The global sandbox switch.** In Settings, Permissions, switch off "Use the sandbox". Good: Bismuth asks "Turn off the sandbox?" and says shell commands and local MCP servers will run with your full access. Press "Cancel": the switch stays on. Try again and press "Turn off". Good: a red "Sandbox off" badge shows in a chat (next to the permission level), a note under the switch says folder limits and the network switch no longer apply, and local servers restart without the sandbox.
- [ ] **Terminal header.** Run `bismuth` while the sandbox is off. Good: the header ends with `· sandbox off`. Switch it back on in Settings. Good: the badge goes, and the header drops the words once the terminal gets its next update.
- [ ] **Network while the sandbox is off.** Good: the network switch still stops web tools and web-address servers, but not local programs.
- [ ] **kicad.** With the sandbox on, `kicad` fails. Switch on "Run without the sandbox" for it alone (or switch off the global one). Good: it connects with 8 tools.
- [ ] **Allowances.** On a sandboxed server open "Sandbox". Good: you can add readable and writable folders and switch "Network" off. A server cannot write into a chat's Work folder. Use another folder for that.

## The terminal shows `server · tool`

- [ ] **Attach.** Run `bismuth` while a chat that used an MCP tool is open. Good: the step line reads `<server> · <tool>` and, if one is given, the first string argument cut to 60 characters.
- [ ] **The tag.** For an unsandboxed server the line carries a red `[Unsandboxed]` tag.
- [ ] **Approval.** When an MCP tool waits for approval in the terminal, the line names it as `<server> · <tool>`. Good: `a`, `A` and `d` work as for any other tool.

## Things to try that can go wrong

- [ ] **A server that is missing.** Add a server whose command does not exist. Good: the row says `Can't find <command> on your PATH.` and nothing else breaks.
- [ ] **A crashing server.** Good: after three crashes in a minute it stays off and says so. "Restart" brings it back.
- [ ] **A very large result.** Good: the reply keeps streaming, the window does not freeze, and the result is cut.
- [ ] **Quit.** Quit Bismuth with a server running. Good: no `node` or Python child is left behind.
