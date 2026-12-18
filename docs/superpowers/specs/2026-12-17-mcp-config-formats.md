# MCP client config formats (research as of 2026-12-17; docs/source only, no local files read)

Confidence tags: [V] verified from a fetched official doc/source this session; [M] from memory/secondary, verify before relying on it.

## Summary table

| App | Global file (macOS) | Format | Servers key | Stdio command | Remote | Disabled | Var expansion |
|---|---|---|---|---|---|---|---|
| Claude Code | `~/.claude.json` (+ `.mcp.json` project) | strict JSON | `mcpServers`, `projects[path].mcpServers` | string `command`, `args[]`, `env{}` (no `type` = stdio) | `type: "http"` (alias `streamable-http`) / `"sse"` / `"ws"`, `url`, `headers` | no per-entry flag; `projects[path].disabledMcpServers[]` | `${VAR}`, `${VAR:-default}` by the app |
| Claude Desktop | `~/Library/Application Support/Claude/claude_desktop_config.json` | JSON | `mcpServers` | string `command`, `args`, `env` | not documented in this file (remote = connectors in UI) | none | none |
| Cursor | `~/.cursor/mcp.json` (+ `.cursor/mcp.json`) | JSON | `mcpServers` | `command`, `args`, `env` | `url`, `headers` | UI toggle only (storage not documented) | `${env:NAME}`, `${userHome}`, `${workspaceFolder}`, ... by app |
| LM Studio | `~/.lmstudio/mcp.json` [M path] | JSON | `mcpServers` | Cursor notation | `url`, `headers` | not documented | none documented |
| VS Code | `~/Library/Application Support/Code/User/mcp.json` (Insiders: `Code - Insiders`) | JSONC | `servers` (+ `inputs`) | `type:"stdio"`, `command`, `args`, `env`, `envFile` | `type:"http"`/`"sse"`, `url`, `headers` | none in file | `${env:NAME}`, `${input:id}`, `${workspaceFolder}` |
| Codex CLI | `~/.codex/config.toml` (+ `.codex/config.toml`, trusted only) | TOML | `[mcp_servers.<name>]` | `command`, `args`, `env`, `env_vars`, `cwd` | `url`, `bearer_token_env_var`, `http_headers`, `env_http_headers` | `enabled = false` | by reference to env var names |
| OpenCode | `~/.config/opencode/opencode.json` or `.jsonc` | JSONC | `mcp.servers` (new) or `mcp.<name>` (deprecated) | `type:"local"`, `command` ARRAY, `environment`, `cwd` | `type:"remote"`, `url`, `headers`, `oauth` | `disabled: true` (new) / `enabled: false` (old) | `{env:NAME}`, `{file:path}` file-wide by app |
| Windsurf | `~/.codeium/windsurf/mcp_config.json` | JSON | `mcpServers` | `command`, `args`, `env` | `serverUrl` or `url`, `headers` | `disabled: true` | `${env:VAR}` [M] |
| Gemini CLI | `~/.gemini/settings.json` (+ `.gemini/settings.json`) | JSON (comments tolerated [M]) | `mcpServers` | `command`, `args`, `env`, `cwd` | `url` = SSE, `httpUrl` = streamable HTTP, `headers` | `mcp.excluded[]`, `~/.gemini/mcp-server-enablement.json` | `$VAR`, `${VAR}` in `env` by app |
| Zed | `~/.config/zed/settings.json` | JSONC | `context_servers` | `command` (string) + `args`, `env`; legacy `command:{path,args,env}` | `url`, `headers`, optional `oauth` | `enabled: false` | none documented |

## Per-app detail

### Claude Code
Sources: https://code.claude.com/docs/en/mcp , https://code.claude.com/docs/en/settings , https://code.claude.com/docs/en/claude-directory [V]
- Files: `~/.claude.json` (user scope = top-level `mcpServers`; local scope = `projects["/abs/path"].mcpServers`), project `.mcp.json` at repo root. Honors `CLAUDE_CONFIG_DIR` (then `.claude.json` lives there). Strict JSON (no comments).
- Stdio: no `type` (or `"stdio"`) + `command` string, `args[]`, `env{}`. An entry with `url` but no `type` is a config error (do not guess http). No `cwd` documented.
- Remote: `"type":"http"` (also accepts `"streamable-http"` alias), `"sse"` (deprecated), `"ws"`; fields `url`, `headers`, `headersHelper` (runs a script - skip/flag), `timeout`, `alwaysLoad`. `"type":"sdk"` entries are skipped by Claude Code itself; skip them.
- Variables: Claude Code expands `${VAR}` and `${VAR:-default}` in command, args, env, url, headers. Unset with no default stays literal `${VAR}`. `${CLAUDE_PROJECT_DIR}`, `${CLAUDE_PLUGIN_ROOT}` exist (plugin only). Note: in remote url/headers, credential vars like ANTHROPIC_API_KEY, NPM_TOKEN read as empty.
- Disabled / approval state:
  - `/mcp` toggles are stored per project in `~/.claude.json` as `projects[path].disabledMcpServers[]` (opt-out list for user/plugin/managed/claude.ai servers) and `projects[path].enabledMcpServers[]` (opt-in for default-off builtins like computer-use). [V]
  - Project `.mcp.json` approval is NOT in `~/.claude.json` per current docs: keys `enabledMcpjsonServers`, `disabledMcpjsonServers`, `enableAllProjectMcpServers` live in settings files (`~/.claude/settings.json`, `.claude/settings.json`, `.claude/settings.local.json`, managed). Approvals in committed `.claude/settings.json` are ignored in an untrusted folder; any `disabledMcpjsonServers` entry rejects. [V] (Older Claude Code versions stored these in `projects[path]` inside `~/.claude.json`; [M] - check both places.)
  - Also: `allowedMcpServers` / `deniedMcpServers` (managed allow/deny lists), `managed-mcp.json`.
- Skip: `type:"sdk"`; claude.ai connector servers and plugin servers are not in these files anyway.
- Example:
```json
{ "mcpServers": {
  "db": { "command": "npx", "args": ["-y","some-mcp"], "env": {"DB_URL":"${DB_URL}"} },
  "api": { "type":"http", "url":"${API_BASE_URL:-https://api.example.com}/mcp",
           "headers": {"Authorization":"Bearer ${API_KEY}"} } } }
```

### Claude Desktop
Source: https://modelcontextprotocol.io/docs/develop/connect-local-servers [V]; support.claude.com article gave no path.
- Path: `~/Library/Application Support/Claude/claude_desktop_config.json`. JSON. Key `mcpServers`: `command`, `args`, `env` (stdio only documented). Absolute paths advised; GUI apps have minimal PATH so `npx` may not resolve.
- Remote servers are added as Connectors in the UI (stored server-side), not in this file; a `url` entry is not a documented shape here [M: some versions accept via `mcp-remote` stdio wrapper, i.e. `command:"npx", args:["mcp-remote", url]`].
- No variable expansion, no disabled flag documented (remove entry to disable).
- Desktop Extensions (.mcpb, formerly DXT) install via Settings > Extensions, NOT in this file; their config values are stored encrypted in OS secure storage. Skip/ignore. Extension bundle location on disk (`~/Library/Application Support/Claude/Claude Extensions/`) is [M].

### Cursor
Source: Cursor docs (cursor.com/docs/context/mcp now redirects to docs.grok.com/build/agents-window/mcp, which says it is Cursor's docs rebranded) [V]
- Global `~/.cursor/mcp.json`; project `.cursor/mcp.json` (Cloud Agents don't read global). JSON.
- Shape: `{"mcpServers":{name:{command,args,env}|{url,headers}}}`. Command is a string. No `type` required (older docs mention `type:"stdio"|"sse"|"streamable-http"` [M]).
- Variables expanded by Cursor in command, args, env, url, headers: `${env:NAME}`, `${userHome}`, `${workspaceFolder}`, `${workspaceFolderBasename}`, `${pathSeparator}`, `${/}`.
- Disabled: toggle in UI (Customize); on-disk storage of the toggle not documented (not in mcp.json). Treat as unknown.

### LM Studio
Source: https://lmstudio.ai/docs/app/mcp [V partly]
- "currently follows Cursor's mcp.json notation"; opened via Program tab > Install > Edit mcp.json. Path `~/.lmstudio/mcp.json` [M, not stated in doc; also seen in a tracker issue search hit]. Top-level `mcpServers`; docs show only remote (`url`, `headers`); stdio `command/args/env` per Cursor notation. No env expansion documented (token pasted literally). Disabled: not documented.

### VS Code (and Insiders)
Sources: https://code.visualstudio.com/docs/agents/reference/mcp-configuration , https://code.visualstudio.com/docs/copilot/customization/mcp-servers [V]; path from third-party sources [M].
- User file: `~/Library/Application Support/Code/User/mcp.json` (command "MCP: Open User Configuration"); profiles use `.../User/profiles/<id>/mcp.json` [M]. Insiders: `~/Library/Application Support/Code - Insiders/User/mcp.json`. Workspace: `.vscode/mcp.json`. Newer docs also describe a portable workspace-root `.mcp.json` (Claude-style `mcpServers`, `${NAME}`/`${NAME:-default}` expansion, no `envFile`) and mark the user-profile mcp.json as "deprecated/compat" in the guided flow. JSONC (comments allowed).
- Key is `servers` (NOT mcpServers) plus optional `inputs`; top-level `sandbox` object for stdio sandboxing (macOS/Linux).
- Stdio: `{"type":"stdio","command":"npx","args":[...],"env":{},"envFile":"${workspaceFolder}/.env","sandboxEnabled":..., "dev":{"watch":..,"debug":..}}`.
- Remote: `{"type":"http"|"sse","url":"...","headers":{}}` (http tried first, falls back to SSE).
- Variables: `${env:NAME}`, `${input:id}` (prompts user at first start; `inputs:[{id,type:"promptString"|"pickString"|"command",description,password}]`), `${workspaceFolder}`. Expanded by VS Code. A discovery tool cannot resolve `${input:*}`: mark as "needs prompt".
- settings.json: legacy `"mcp": {"servers": {...}, "inputs": [...]}` in User settings.json (`~/Library/Application Support/Code/User/settings.json`) [M, older versions; deprecated in favor of mcp.json]. Also `chat.mcp.*` settings (not server definitions).
- Disabled: not a field in the file (docs say none). Extension/dev-container/ gallery-installed servers appear in mcp.json too; nothing app-specific marker documented.

### Codex CLI
Source: https://learn.chatgpt.com/docs/extend/mcp?surface=cli (redirect from developers.openai.com/codex/mcp) [V]
- `~/.codex/config.toml` (honors `CODEX_HOME`); project `.codex/config.toml` for trusted projects only. TOML.
- Stdio: `[mcp_servers.name]` `command` (string), `args`, `env` (inline table / sub-table `[mcp_servers.name.env]`), `env_vars` (list of var NAMES to forward from environment), `cwd`.
- Remote (streamable HTTP only): `url`, `bearer_token_env_var` (env var NAME holding token), `http_headers = {Name="value"}`, `env_http_headers = {Header="ENV_NAME"}`. No SSE.
- Others: `enabled = false` disables; `startup_timeout_sec` (default 10), `tool_timeout_sec`, `enabled_tools`, `disabled_tools` [M for last two].
- Variables: no `${}` syntax; secrets by env-var-name reference (the app reads env itself).
```toml
[mcp_servers.context7]
command = "npx"
args = ["-y","@upstash/context7-mcp"]
env_vars = ["LOCAL_TOKEN"]
[mcp_servers.figma]
url = "https://mcp.figma.com/mcp"
bearer_token_env_var = "FIGMA_OAUTH_TOKEN"
http_headers = { "X-Figma-Region" = "us-east-1" }
```

### OpenCode  (SURPRISING: shape changed)
Sources: https://opencode.ai/docs/mcp-servers/ , https://opencode.ai/docs/config/ , schema https://opencode.ai/config.json [V]
- Global `~/.config/opencode/opencode.json` or `opencode.jsonc`; project `opencode.json(c)` in project dir or `.opencode/`, searched upward; managed `/Library/Application Support/opencode`. JSONC (comments + trailing commas).
- Current form: `"mcp": { "timeout": {...}, "servers": { name: {...} } }`. Deprecated-but-still-accepted legacy form: server entries directly under `mcp` (`"mcp": {"name": {...}}`), where an entry may also be just `{"enabled": false}` (override-only). A reader must handle both: iterate `mcp.servers` if present, plus any `mcp.*` key that is an object with `type` (excluding `timeout`, `servers`).
- Local: `{"type":"local","command":["bunx","@playwright/mcp"],"environment":{...},"cwd":"..."}`. `command` is an ARRAY (executable first). New form `timeout` is object `{startup,catalog,execution}`; legacy form `timeout` integer.
- Remote: `{"type":"remote","url":"...","headers":{},"oauth":{...}|false}`; new form adds `identity`, `protocol` (`legacy|auto|2026-07-28`), `pool`, `codemode`. Remote defaults to OAuth (so `oauth:false` + headers for static tokens).
- Disabled: new form `disabled: true`; legacy form `enabled: false`.
- Variables: `{env:NAME}` and `{file:path}` text substitution done by OpenCode over the whole config (unset => empty string). `$NAME` is NOT expanded.

### Windsurf  [partly M]
Windsurf docs now redirect (docs.windsurf.com -> docs.devin.ai/desktop/cascade/mcp, which only lists Devin paths: `.devin/mcp_config.json`, `.devin/mcp_config.local.json`, `~/.config/devin/mcp_config.json`). Devin CLI config page https://docs.devin.ai/cli/extensibility/mcp/configuration.md [V for Devin shape]:
- Devin shape: `mcpServers`; stdio `command`,`args`,`env`,`disabled`,`disabledTools`; remote `url`, `transport:"http"|"sse"`, `headers`, `oauthClientId/Secret/Resource/Scopes`, `disabled`. Env: `${env:VAR}` and `${file:/path}` documented for OAuth fields.
- Windsurf (Cascade) classic: `~/.codeium/windsurf/mcp_config.json` [M], `mcpServers`, stdio `command/args/env`, remote `serverUrl` (SSE/streamable) or `url`, `headers`; `${env:VAR}` interpolation in command/args/env/serverUrl/url/headers [M]; `disabled: true` [M]. Could not confirm Windsurf-specific doc this session.

### Gemini CLI
Source: https://raw.githubusercontent.com/google-gemini/gemini-cli/main/docs/tools/mcp-server.md [V]
- `~/.gemini/settings.json` (user), `.gemini/settings.json` (project). Key `mcpServers`.
- Transport inferred from which of `command` / `url` / `httpUrl` is set: `url` = SSE endpoint, `httpUrl` = streamable HTTP. Fields: `args`, `cwd`, `env`, `headers`, `timeout` (ms), `trust`, `includeTools`, `excludeTools`. No `type`/`disabled` key defined in doc [newer versions may accept `type`: M].
- Variables: `$VAR`, `${VAR}` (and `%VAR%` Windows) expanded in `env` block; undefined => empty string.
- Disabled: `mcp.excluded: [names]`, `mcp.allowed: [names]` (allowlist) in settings.json; `gemini mcp disable <name>` state in `~/.gemini/mcp-server-enablement.json`. Extension-provided servers (from `~/.gemini/extensions/*/gemini-extension.json`) are separate [M].

### Zed
Sources: https://zed.dev/docs/ai/mcp ; source crates/settings_content/src/project.rs and crates/project/src/project_settings.rs [V]
- `~/.config/zed/settings.json` (JSONC; also project `.zed/settings.json`). Key `context_servers`.
- Stdio (current): flat `{"command":"cmd","args":[],"env":{}}` — `command` is a STRING at top level via `#[serde(rename="command")] path`; optional `enabled` (default true), `remote` (bool), `timeout` (seconds). Older shape: `"command": {"path":"cmd","args":[],"env":{}}` plus `"source":"custom"` — [M]; parser now untagged, so a reader should accept `command` as string OR object with `path`.
- Remote: `{"url":"https://...","headers":{...},"timeout":ms,"oauth":{...}}`; no headers => OAuth flow.
- Extension-provided: `{"source":"extension","enabled":true,"settings":{...}}` (no command) — SKIP. Custom ones may carry `"source":"custom"`.
- Disabled: `"enabled": false`. Variables: none documented; no expansion.

## Other clients (one line each)
- Cline: `~/.cline/data/settings/cline_mcp_settings.json` (CLI; IDE extension stores in VS Code globalStorage `.../globalStorage/saoudrizwan.claude-dev/settings/cline_mcp_settings.json` [M]); JSON `mcpServers`; `disabled`, `autoApprove`; remote `type:"streamableHttp"|"sse"` (omitted => sse), `url`, `headers`. https://docs.cline.bot/mcp/configuring-mcp-servers [V]
- Roo Code: `.roo/mcp.json` project, global `.../globalStorage/rooveterinaryinc.roo-cline/settings/mcp_settings.json` [M]; `mcpServers`, `disabled`, `type:"streamable-http"|"sse"`. [M]
- Continue: `.continue/mcpServers/*.yaml|json` (workspace; JSON from Claude Desktop/Cursor/Cline accepted as-is); YAML list `mcpServers:[{name,type:stdio|sse|streamable-http,command,args,env,url}]`; secrets `${{ secrets.X }}`; no global dir confirmed. https://docs.continue.dev/customize/deep-dives/mcp [V]
- Warp: `~/.warp/.mcp.json`, project `.warp/.mcp.json`; JSON `mcpServers`; command servers `command,args,env,working_directory`; URL servers `url,headers`. Warp itself ingests `~/.claude.json`, `.mcp.json`, `~/.codex/config.toml`, `~/.agents/.mcp.json` (+ project equivalents), with a toggle "Auto-spawn servers from third-party agents" and per-server approval for project scope: precedent for exactly this feature. https://docs.warp.dev/agent-platform/capabilities/mcp [V]
- Amazon Q Developer CLI: `~/.aws/amazonq/mcp.json` global, `.amazonq/mcp.json` workspace; `mcpServers`, `disabled`; agent files under `~/.aws/amazonq/cli-agents/` [M; doc fetch returned nothing].
- Goose: `~/.config/goose/config.yaml`, key `extensions` (YAML, `cmd`,`args`,`envs`,`enabled`, `type: stdio|streamable_http|sse|builtin`) [M; doc fetch 404].
- Devin CLI: `~/.config/devin/mcp_config.json` (see Windsurf section) [V].
- Antigravity / Copilot CLI / others: not researched.

## Cross-cutting notes for the discovery implementation
1. Not all use `mcpServers`: VS Code `servers`, Codex `[mcp_servers.*]` TOML, OpenCode `mcp.servers` (or legacy `mcp.*`), Zed `context_servers`, Goose `extensions`.
2. `command` shape varies: string everywhere except OpenCode (array incl. args) and legacy Zed (object {path,args,env}).
3. Remote transport spellings: `http`, `streamable-http`, `streamableHttp`, `sse`, `remote` (OpenCode), `ws`; Gemini encodes by field (`httpUrl` vs `url`); Windsurf `serverUrl`; Codex implicit streamable HTTP; Zed/Cursor/LM Studio implicit.
4. Variable syntaxes to either resolve or flag as unresolved: `${VAR}`, `${VAR:-d}` (Claude Code), `${env:VAR}` (Cursor, VS Code, Windsurf, Devin), `${input:id}` (VS Code, needs user prompt), `{env:VAR}`/`{file:p}` (OpenCode), `$VAR` (Gemini), env-var-NAME fields (Codex `env_vars`, `bearer_token_env_var`, `env_http_headers`), `${{ secrets.X }}` (Continue).
5. Disabled markers differ: `disabled:true` (OpenCode new, Windsurf, Cline, Q, Devin), `enabled:false` (Codex, Zed, OpenCode legacy), external lists (Claude Code `disabledMcpServers`, Gemini `mcp.excluded`).
6. JSONC needed for VS Code, OpenCode, Zed (strip comments/trailing commas); Claude Code files are strict JSON.
7. Never import secrets: store only references; skip entries whose headers/env contain literal tokens or warn the user.
