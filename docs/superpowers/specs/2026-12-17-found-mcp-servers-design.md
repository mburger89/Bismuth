# Found MCP servers: design

Date: 2026-12-17. Status: draft for review.

## Intent

Bismuth should find the MCP servers the user has already set up in other apps (Claude Code, Codex, Cursor and so on),
the way it already finds their LM Studio and Ollama models, so they don't have to retype or import them. Servers that
only make sense inside their own app are left out. A found server is off until the user turns it on, and Bismuth tells
them with a macOS notification when it finds a new one.

Today Settings › MCP › Import… reads four apps once and copies the ticked servers in; the copies never change again and
only four apps are read. This replaces that.

## Goals

- Read the MCP setups of other apps on this Mac, keep the list current while Bismuth runs, and show the relevant servers
  in Settings › MCP under "Found on this Mac".
- Every found server starts **off**. A macOS notification announces new ones, with an **Enable** button.
- A found server **follows its source app**: when the user changes its command, address or key in that app, Bismuth uses
  the new one; when they remove it there, it goes away in Bismuth.
- Found servers are labelled by their **name only** (`sketch`, `github`), never "from Claude Code" in the list.

## Non-goals

- Writing any other app's files. Bismuth only reads them.
- Finding servers by scanning the network or running processes. Only setup files are read.
- Supporting transports Bismuth can't run (old SSE, WebSocket). Those are skipped.
- OAuth sign-in for remote servers. A remote server that needs it shows its connection error, as a hand-added one does.

## Anti-goals (failure even if it works)

- A server runs, or its tools reach a model, without the user having switched it on.
- A key read from another app is written anywhere: Bismuth's `mcp.json`, the Keychain, a log, a test fixture, a crash
  report.
- Notifications that nag: the same server announced twice, or one notification per server when six are found at once.
- A half-saved file in another app (the user mid-edit) switching servers off in Bismuth.

## Decisions made with the user

1. Scope: relevant servers only. App-specific ones are ignored (user, 2026-12-17).
2. Found servers are off by default; a notification offers to enable each new one (user).
3. The notification is a **macOS notification** (Notification Center banner), not an in-app banner (user: "macOS banner").
4. Approach 1, **follow the source app** (user picked 1 of 3, below).
5. Labels use the server's name only (user).
6. `sketch` must be found: it is set up per project in Claude Code but is universal (user). This produced the
   project-folder rule below.

## Approaches considered

1. **Follow the source app (chosen).** Bismuth stores only its own settings for a found server (on/off, sandbox, tools);
   the connection and keys are re-read from the source file. Current by construction; keys exist only where the user put
   them; the connection can't be edited in Bismuth ("Make a copy" turns it into an ordinary server).
2. **Copy on enable.** What Import… does today. Simplest, but later changes in the source never arrive, so a rotated key
   breaks quietly.
3. **Copy, then keep syncing.** Current, but keys exist twice and a Bismuth-side edit is silently overwritten by the next
   sync.

## Which servers are found

### Sources

Exact formats, with sources and confidence marks, are in `2026-12-17-mcp-config-formats.md` next to this file. Read
paths under the user's home (`toolHome` in the app, a temp folder in tests).

| App | File(s) | Servers under |
|---|---|---|
| Claude Code | `~/.claude.json`: top-level and `projects[<path>]`; each known project's `<path>/.mcp.json` | `mcpServers` |
| Claude Desktop | `~/Library/Application Support/Claude/claude_desktop_config.json` | `mcpServers` |
| Cursor | `~/.cursor/mcp.json` | `mcpServers` |
| LM Studio | `~/.lmstudio/mcp.json` | `mcpServers` |
| VS Code | `~/Library/Application Support/Code/User/mcp.json` (and `Code - Insiders`) | `servers` |
| Codex | `~/.codex/config.toml` (TOML) | `[mcp_servers.<name>]` |
| OpenCode | `~/.config/opencode/opencode.json` / `.jsonc` (JSONC) | `mcp.servers` or legacy `mcp.<name>` |
| Windsurf / Devin | `~/.codeium/windsurf/mcp_config.json`, `~/.config/devin/mcp_config.json` | `mcpServers` |
| Gemini CLI | `~/.gemini/settings.json` | `mcpServers` (`httpUrl` = HTTP, `url` = SSE) |
| Zed | `~/.config/zed/settings.json` (JSONC) | `context_servers` |

JSONC files (comments, trailing commas) get a lenient reader. Codex needs a small TOML reader covering what its MCP
tables use (tables, dotted sub-tables, strings, string arrays, inline tables, booleans, integers); no new package.

### Skipped

- **Disabled in the source app** (`disabled: true`, `enabled: false`, OpenCode's flags, Gemini's exclusions). Claude
  Code's per-project `disabledMcpServers` lists don't hide a user-wide server.
- **Project servers that run something from inside that project's folder**: their command, or a path argument, lies
  inside the project folder, or is relative (so it runs from there). Other per-project servers (for example `sketch`,
  an address on this Mac) are found.
- **Project `.mcp.json` servers the user hasn't approved in their own files**: a cloned repository can carry both a
  `.mcp.json` and a committed `.claude/settings.json` that approves it, so committed approvals don't count. A server in
  `.mcp.json` is found only when approved (`enabledMcpjsonServers` or `enableAllProjectMcpServers`, and not in
  `disabledMcpjsonServers`) in `~/.claude/settings.json`, the project's `.claude/settings.local.json`, or the older
  `projects[<path>]` keys in `~/.claude.json`. *(Builder-check call: safer than following Claude Code's trust record,
  which is undocumented.)*
- **Project folders in protected or absent places**: Bismuth reads a project's own files (`.mcp.json`,
  `.claude/settings.local.json`) only when the folder is not under `~/Desktop`, `~/Documents`, `~/Downloads`, iCloud
  Drive (`~/Library/Mobile Documents`) or a removable or network volume, and exists. Reading those would raise macOS
  privacy prompts with no window open. Servers recorded for a project inside `~/.claude.json` itself (like `sketch`)
  need no folder access and are always considered; the inside-the-project test is a path comparison, not a file read.
  *(Builder-check call.)*
- **Servers that come with a Claude Code plugin** (under `~/.claude/plugins`): not read.
- **Programs inside an app bundle** (the command path contains `.app/Contents/`), for example Codex's `node_repl` in
  ChatGPT.app. These are an app's own helpers.
- **A short built-in list of known app-bound servers**, matched on the program, not the name: Claude Code's project
  memory, which runs `node` with a script path containing `node_modules/claude-db/` (on the user's Mac,
  `/opt/homebrew/lib/node_modules/claude-db/dist/mcp/server.js`, user-wide in `~/.claude.json` as `memory`). Match any
  argument path containing `/node_modules/claude-db/` or a command named `claude-db`. New members are added with a
  test.
- **Transports Bismuth can't run** (SSE, WebSocket, Claude Code `sdk`), and entries with no command or address.
- **App-only entries**: Zed extension servers (`"source": "extension"`), Claude Desktop extensions and connectors (not
  in the file).

### Variables in the source

Apps expand references such as `${VAR}`, `${VAR:-default}`, `${env:VAR}`, `{env:VAR}`, `$VAR` (Gemini), `${userHome}`,
and Codex names variables (`env_vars`, `bearer_token_env_var`, `env_http_headers`). Bismuth expands the ones that mean
an environment variable from the user's shell, and `${userHome}`. *(Builder-check calls:)* the shell is read as
`zsh -l -i -c` so `.zshrc` exports are seen, with the `LoginPath` timeout and fallback (unset on timeout), once per
run, only for the variable names found servers reference, and only when an enabled server needs one; values are never
logged. A found server gets only what a hand-added server gets (`MCPLaunch.plan`'s base environment) plus its own
`env` entries with references filled in, never the whole shell environment, so keys don't spread to servers that
didn't ask for them. A server that silently relied on an inherited variable fails to start with its error shown, and
"Make a copy" lets the user add it. A
reference it can't fill (VS Code `${input:…}`, Cursor `${workspaceFolder}`, an unset variable without default) leaves
the server listed but unable to start, with the reason shown ("Needs a value VS Code asks for when it starts"); "Make
a copy" lets the user fill it in.

## Identity, duplicates and names

- A found server's identity is `(source app, scope, name in the source)`, where scope is user-wide or a project path.
  Bismuth's own settings for it are keyed by that identity, so they survive edits to its command or key.
- **Same server in several apps**: entries with the same name and the same connection (command, arguments and env keys,
  or URL) are one found server (`browse` is in five apps). Its sources are listed in its details; the first in table
  order is the one it follows.
- **Same name, different connection**: both are found; the second gets the usual `-2` suffix
  (`MCPServerConfig.normalizedName`). Details say where each is set up.
- **Already one of the user's own servers** (for example imported before): a found server with the same name and
  connection is not shown. Same name with a different connection gets the `-2` suffix.

## Storage

- `mcp.json` gains a `found` list. Each entry holds the identity plus Bismuth-only settings: `enabled` (default false),
  `outsideContent`, `sandbox`, `timeoutSeconds`, `disabledTools`, `safeTools`. It never holds a command, URL, argument,
  env value or header.
- `mcp.json` also keeps the identities already announced, so a server is announced once. An entry for a server that has
  disappeared is kept, so it comes back the same if it reappears.
- The connection, with keys, lives only in memory. The manager receives the effective list (own servers plus enabled
  found ones); the store never saves found connections. Older Bismuth builds reading the new file must not lose own
  servers (existing unknown-key handling).

## Keeping it current

- Read all sources at launch, off the main thread, and again when a source file or its folder changes (file-system
  events; the builder picks the mechanism). Changes reach the manager within a few seconds.
- A changed connection restarts the server if it is running (the manager already restarts on config change).
- Removed from the source: it leaves the list; if it was running it stops, and a call in progress ends with the usual
  "server was stopped" error.
- A source file that fails to parse keeps its **last good reading** for this run, so a save mid-edit doesn't switch
  anything off. Nothing about the file's contents is logged.

## Notifications

- Use `UNUserNotificationCenter` only in a bundled `.app` and never under XCTest (same rule as the updater's start
  policy). Ask permission the first time there is something to announce, not at launch.
- **One new server**: title "Found an MCP server", body "`<name>` runs `<program>` on this Mac" or "`<name>` connects to
  `<host>`", actions **Enable** and **Not now**. Enable switches it on without opening a window. Clicking the body opens
  Settings › MCP.
- **Several at once** (discovered in the same reading): one notification, "Found <n> MCP servers", action **Review**,
  which opens Settings › MCP.
- Not now, dismissing, or permission denied: the server stays listed and off, and is not announced again.
- No notifications while "Use MCP servers" is off, or while "Find servers in other apps" is off.
- The first reading after this ships announces what is already there (on the user's Mac: about seven servers, one
  notification).

## Settings › MCP

- New switch **Find servers in other apps** (default on). Off: no reading, found servers disappear and stop.
- New section **Found on this Mac**: each row has the on/off switch, the name and the status line own servers have.
  Its details show where it is set up ("Set up in Claude Code. Change its command or keys there.") with the list of
  apps for a shared one, and the Bismuth-only settings (sandbox, tools, timeout) work as for own servers. **Make a copy**
  creates an own server through the existing import path (keys go to the Keychain then, at the user's request).
- **Import…** and its sheet are removed. Add server… and Paste JSON… stay.

## Constraints

- Reading other apps' files only; never write, lock or move them.
- Tests use temp home folders and `MemorySecretStore`; never the real home, Keychain, `~/.codex` or
  `~/.config/opencode`. No fixture contains a real key.
- No new package dependencies.
- Typing cost in the composer stays at its current budget (`ComposerKeystrokeCostTests`).
- No change to prompt text (`NoContentSteeringTests`).

## Left to the builder

- File watching mechanism, debounce, and how readings are moved off the main thread.
- Exact layout of the Found section and the details view, following the existing MCP settings.
- The TOML and JSONC readers' internals.
- Notification category identifiers and how the action reaches `AppModel`.
