# Bismuth stage 3: MCP client

An addition to `2026-12-07-bismuth-design.md` (stage 3, "MCP client"). It builds on stage 2's tools and permissions,
the compaction and task card stage, and the terminal client, all on master (4ac3ade).

## Intent

Bismuth's local model should be able to use tools from MCP servers, the way Claude Desktop, Claude Code or LM Studio
can. The user's words: "Bismuth will utilize mcps". This is general MCP support, not support for particular servers.
Any stdio or HTTP server the user adds should work, under the same permission system as the built-in tools.

The user already has six servers set up in Claude Code: github (HTTP), kicad-buddy, comfy-mcp, browse, kicad and
memory (stdio). Together they offer about 230 tools. GitHub alone has about 100 and kicad-buddy about 70. A tool's
description costs 100–300 tokens, and a 4B model at 8K–32K context cannot hold all of them, so how tools reach a small
model is the core problem of this stage.

## Approaches

- **A. The user picks the tools.** Switches per server and per tool, and every switched-on tool is sent every turn.
  Simple, but the user would trim GitHub to ten tools by hand for each task.
- **B. The model looks tools up (chosen by the user).** The model sees one line per server plus a `find_tools` tool.
  Found tools come back as that call's result and can be called from then on. It scales to any number of servers and
  costs one extra step.
- **C. Bismuth guesses tools per message.** No extra step, but the model loses tools that the message never
  mentioned halfway through a task. Good matching needs the memory stage's embedding model. Rejected.

**Claude's call, shown to the user:** B keeps a shortcut. When all switched-on MCP tools fit in 15% of the context,
they are sent directly as in A, with no catalogue and no lookup. The user can ask for lookup always.

## Goals

- **Add servers in Settings**, in a new MCP section:
  - a local program: command, arguments, environment, working folder;
  - a server at a web address (Streamable HTTP), with optional headers, for example `Authorization: Bearer …`;
  - paste the standard `mcpServers` JSON that Claude Desktop, Claude Code, Cursor and LM Studio use;
  - one-click import from those apps' config files. It reads them and never writes them. It copies the server
    entries into Bismuth's own settings.
- **Per server:** an on/off switch, a status (not started, starting, connected with N tools, failed with the reason,
  disconnected), restart, remove, and the server's own stderr tail for debugging. Per tool: on/off and "mark as safe".
- **Secrets stay out of plain files.** Environment values and header values marked secret, and on import any value
  whose name looks like a key, token or secret, are stored in the macOS Keychain. Bismuth's own MCP config file holds
  only references to them.
- **Tools reach the model by lookup** (approach B, details below), with the 15% shortcut.
- **Permissions as for built-in tools:**
  - the levels (Chat only, Ask first, Trusted, Full access) and the per-chat override;
  - always / ask / never rules per tool, and new: a rule for a whole server, which a tool rule overrides;
  - "Allow always" on an approval writes the tool's rule, as today.
  - **Safe only when the user says so.** An MCP tool counts as read-only (runs without asking under Trusted) only
    when the user marks it safe. A server's `readOnlyHint` is shown next to the switch but never trusted. This is the
    design spec's existing rule.
- **Outside content: a per-server switch (the user's choice, B).** Each server has "Brings in other people's text",
  on by default.
  - **On** (GitHub, browse, anything that returns pages, issues or messages): after one of its tools runs, the chat
    counts as tainted, exactly as after web content (R19). From then on, every tool that isn't read-only asks, below
    Full access. That includes MCP tools marked safe, as the web-browse design already says.
  - **Off** (KiCad, ComfyUI, servers that only return the user's own data): its results don't taint.
  - An MCP tool also counts as reading local data for R20. MCP tools don't set `choosesTarget`, so R20's
    choose-a-target ask applies only to the built-in web tools. Once a chat is tainted, R19 already makes every MCP tool
    that isn't marked safe ask.
  - R21 ("a local address asks first") is for addresses the model picks. An HTTP server the user configured at
    `localhost` or a LAN address doesn't trigger it.
- **Local servers run in the sandbox.** A stdio server starts under `sandbox-exec` with the profile built from the
  global scopes (readable and writable folders, network). Each server can add its own allowances:
  - network on or off for this server;
  - extra readable folders and extra writable folders;
  - "Run without the sandbox". Off by default. It needs a confirmation, and the server shows a red "Unsandboxed"
    badge in Settings and on every tool step it runs. This exists because some servers drive other apps (KiCad over
    its IPC socket, Chrome through an extension relay) in ways a generated profile may not allow. The user decides
    per server, and nothing is unsandboxed silently.
  - With global network off, HTTP servers disconnect (localhost ones too) and stdio servers start without network, as
    the design spec says. Global network off wins over a server's own network allowance. An unsandboxed server is
    stopped while global network is off, because nothing can enforce the setting on it.
- **Processes and folders (Claude's call, after the builder check):**
  - One process per server for the whole app, not one per chat, so stateful servers such as browse or memory keep
    their state.
  - Each server's sandbox profile is the global scopes plus:
    - its own state folder, `<data dir>/MCP/<server>/`, writable, and its HOME-like cache place;
    - its own temp folder as `TMPDIR`;
    - its extra folders.
  - It gets no chat's Work folder, and cannot be given one: the data directory is on the deny-list, so a server can't
    write into a chat's Work folder. A server that needs to write files uses another folder, added as an extra writable
    folder.
  - Extra folders can go beyond the global scopes, but the deny-list (browser data, app containers, keychains, the
    others in `ToolTypes` and `SandboxProfile`) still wins unless the server runs unsandboxed.
  - A server's profile is rebuilt, and the server restarted, when the scopes or its allowances change.
  - The global Shell switch does not cover MCP servers. They have their own global switch, "MCP servers", in the MCP
    section, which stops every server and removes their tools when off.
- **In the chat:** a tool step's title reads `<server> · <tool>` with a short summary of the arguments. The
  approval row names the server. A result's images reach a vision model the way `web_look` images do. Text over the
  tool result budget is cut, the same as built-in tools.
- **In the terminal:** MCP steps print and are approved the same way, with the server name in the line.
- **Fast and light:**
  - Launching the app starts no servers and blocks on none. A server starts the first time a chat needs it: a
    `find_tools` hit, a call, or the shortcut's tool list.
  - The catalogue and `find_tools` work from each server's tool list cached on disk from its last connection, so
    looking tools up doesn't start every server.
  - Servers stop when the app quits, and after 10 minutes unused. Stop cancels an in-flight call.

## How lookup works

- **The catalogue.** When the switched-on MCP tools don't fit the shortcut, every turn the model is offered:
  - one line per switched-on server, in the system prompt: the server's name, a one-line description, and its tool
    count. The description is the server's own `instructions` or `serverInfo` cut to one line, or the user's text from
    Settings;
  - the tool `find_tools(query, server?)`. It returns up to 5 matches, each with its name, description and parameters
    in compact form. Ranking is keyword-based over tool names, descriptions and parameter names, and the memory stage
    may replace it with embeddings.
- **The prompt start doesn't change when tools are found.** Descriptions arrive as a tool result near the end of the
  prompt, so finding a tool never forces a re-read of the whole chat. Turning a server on or off does change the
  catalogue, and the chat recounts as it does today when the tool set changes.
- **Every switched-on tool can be called, found or not.** The parser and dispatcher know them all. A 4B model that
  guesses a real tool name without looking it up still gets the call run (after permission), so a skipped lookup costs
  nothing. A call to a name that doesn't exist returns an error listing the closest `find_tools` matches.
- **Found tools survive compaction.** The task card keeps a "Tools in use" line: names only, added by the app when a
  tool is found or called. After compaction the model sees the names and can call them, or look them up again for the
  parameters.
- **The shortcut:**
  - The count is the existing tool-schema estimate (`PromptEstimate.toolsTokens`) over all switched-on MCP tools.
    When that is 15% of the context or less, they go into the normal tools block with the built-ins, and there is no
    catalogue and no `find_tools`.
  - The decision is made when a reply starts and holds for the run, so the prompt start stays stable within a run.
  - A Settings toggle "Always look tools up" turns the shortcut off.

## Non-goals (this stage)

- OAuth sign-in for HTTP servers. Headers (a token) cover GitHub's server and most others, and OAuth can follow.
- MCP resources, prompts, sampling, elicitation and roots. Only tools.
- The legacy HTTP+SSE transport. Only stdio and Streamable HTTP.
- Bismuth acting as an MCP server.
- Reusing results of repeated read-only calls ("reused from <date>"). That is in the memory stage.
- Embedding-based tool search. That is in the memory stage.

## Anti-goals (a failure even if it works)

- An MCP server does something the user's settings forbid: writes outside its folders, uses the network when it's
  off, or runs a tool marked "never".
- Adding servers slows app launch or makes a chat without MCP tools slower or larger.
- Tool descriptions silently fill the context.
- Bismuth writes to Claude Code's, Claude Desktop's, Cursor's or LM Studio's config, or puts secrets in a plain file.
- A misbehaving server (hangs, floods output, crashes, prints garbage) freezes the UI or a chat. It fails that call
  and nothing else.

## Constraints

- **The MCP client lives in the UI process** (design spec). Stdio servers are child processes of the app, in their own
  process group, cleaned up by the existing `ProcessSweep` marker pattern.
- **Existing code to reuse:**
  - the `BismuthTool` protocol: an MCP tool is a `BismuthTool` whose spec comes from the server;
  - `ToolRegistry`: it is built once today, and must now change at runtime as servers connect or change their lists;
  - `PermissionPolicy`;
  - `SandboxProfile.make`;
  - `JSONRPCConnection` and `ServerProcess`. MCP stdio framing is newline-delimited JSON, not `Content-Length`, so it
    needs a new framing alongside `RPCFraming`.
- **Protocol:**
  - Support the current MCP protocol version and negotiate down at `initialize` to the oldest version still common
    (2025-03-26). Ruling (final review): stdio servers may also answer 2024-11-05, which older SDKs still speak; for a
    tools-only client over stdio the differences don't matter. HTTP keeps the three versions.
  - Handle `notifications/tools/list_changed`, pagination of `tools/list`, `isError` results, text, image and
    `structuredContent` (as JSON text) content, and `notifications/cancelled` on Stop.
  - Default call timeout is 120 s, settable per server.
- **The official Swift MCP SDK is pre-1.0.** Use it or write a client (the design spec leaves this to the builder).
  The surface needed is small (initialize, tools/list, tools/call, cancel, two transports), and Bismuth already has
  JSON-RPC.
- **Settings:** the window is one scrolling permissions view today. This stage splits it into sections (Permissions,
  MCP servers) with MetalUI's `TabStrip` or a sidebar. `TextField`, `SecureField` and `Picker` exist in MetalUI. Any
  missing control goes to the MetalUI session (forward-gaps rule), with a plain fallback meanwhile.
- **Names the model sees:**
  - Tool names must be unique across servers. Prefix them with the server's short name (`github_search_issues`)
    only when two servers clash, or always if that reads better to the model; the builder decides.
  - Names must stay within `[A-Za-z0-9_-]` and 64 characters for the chat templates and the grammar.
- **Hard-coded name checks:** `read_file`, `web_open` and `web_*` are checked in `ToolTurn` and `ToolBlockView`, and
  MCP names must not collide with them. Built-in names win, and a clashing MCP tool is renamed.
- **Measure, as every stage does:**
  - app launch with six servers configured (target: no change);
  - per-step time to first token with the catalogue versus without;
  - `find_tools` over 500 tools (target: under 20 ms);
  - one live run with Nemotron 4B that has to find and use a tool from a large server, reported as a success count
    over several tries. The large server is a fake one with about 100 tools, so the run needs no token and no network.
- **The bar is general support (Claude's call).**
  - Tests run against the built-in fake servers.
  - As a hands-on check, the user's six servers (github, kicad-buddy, comfy-mcp, browse, kicad, memory) are each tried
    once through import, with the result noted in the hands-on doc:
    - works sandboxed;
    - works with these allowances;
    - works only unsandboxed;
    - fails, and why.
  - Small fixes that make a common server work sandboxed are in scope. Per-server investigations past that go to the
    follow-ups.
- **GPU coordination:** live model runs follow the shared GPU lock and tell the other sessions first.

## Left to the builder

- SDK versus a hand-written client.
- The file format and location of Bismuth's MCP config (inside the data directory; JSON; Keychain references for
  secrets).
- Keyword ranking details for `find_tools`.
- Exact catalogue and `find_tools` result wording, within a budget: catalogue at most 40 tokens per server, a
  `find_tools` result at most 1,200 tokens.
- How Settings is split into sections.
- The test MCP server. A small fake stdio server and HTTP server built in the package, like `BismuthFakeEngine`, so
  tests never depend on npm or the network.
- Which known config files the import reads, and their paths.
