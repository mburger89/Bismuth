# MCP client: follow-ups

Items the reviews ruled could wait past the merge. Source: the ledger in
`.superpowers/sdd/2026-12-10-mcp-client/progress.md` (each `minor (deferred` line and each `Ruling` line), plus what the
last task found. Items marked **fix soon** were flagged for the final review. Add what the hands-on pass finds
(`docs/mcp-hands-on.md`) at the end.

## Fix soon

Fixed in the final review's fix wave: the HTTP channel's tracking of response ids, empty event-stream data, one bad
server entry losing the file (it is now kept and written back), and tests reading or writing the real `mcp.json`.

- **Import before load can duplicate names.**
- **Sandbox blocks the Apple Python stub.** Cleanest fix: when building the launch plan, resolve Apple `/usr/bin` stubs such as `python3` with `xcrun --find` and run the real binary. No profile change is needed. Detail: `/usr/bin/python3` needs `/var/select` (or `/var/db/xcode_select_link`) and Xcode's own files, so the `kicad` server fails sandboxed with only "The server stopped (exit code 1)". A sandbox change is bigger than a few lines and must not loosen the deny-list. Options: let a launch of the stub add the few read-only paths, or tell the user to use a real Python. Also show the first stderr line in the row, or the user gets no reason.

## Global sandbox switch (Task 14)

- Ruling R14: one switch ("Use the sandbox", on by default) turns the sandbox off for both shell commands and local MCP servers. The user may have wanted MCP only. Narrowing it is easy: give MCP its own switch.
- The terminal's `· sandbox off` header part refreshes only when a new snapshot arrives.
- While the global sandbox is off, the MCP settings list still shows the badge per server (only servers set to unsandboxed), not a global one.
- No direct test that servers restart when the switch flips.
- The confirmation test is partial.
- The editor's disabled state (when the global sandbox is off) is not tested.
- The argv expression in the launch code is hard to read.
- `ToolTypesTests` has stray blank lines.

## Protocol and transports

- `started` is written but never read (client).
- Initialize timeout sends `notifications/cancelled` (the spec says not to).
- HTTP: the GET event stream is not reopened and has no `Last-Event-ID`. A 404 on GET does not set a failure.
- HTTP: JSON and SSE bodies are read one byte at a time. Slow on multi-MB results.
- Closing a client during an in-flight call waits up to 3 s. Bismuth maps a deliberate stop to "The <server> server was turned off." at once; check no path still waits.
- A bad base64 image becomes `.other(full JSON)`; the result mapper clips it.
- `LoginPath` waits for the shell without a limit after end of input.
- `ATS`: no exception was added (R12c). Plain `http://` to a non-local hostname fails. Add `NSAllowsLocalNetworking` later if users hit it.
- Plain `http://` warning in the editor has no UI test.

## Server manager

- A config change starts the replacement before the old server exits, so the shared state folder can be used by both for about 3 s.
- Restart waits on every server's shutdown, not just its own.
- The `list_changed` handler is registered after connect, so a change right after start can be missed.
- A refresh failure during a live run sets `.failed` while the server still serves.
- The tool cache is keyed by name: a rename loses the cache. Rename leaves the server "Not started" until its next use.
- A tiny window lets a cache write land after a removal. A stale preload entry can survive a removal (harmless).
- `crashCount` doc comment sits on the wrong member.
- A chat call can restart an old-name server during Save or Remove.
- A server's `<state>/tmp` is never cleared.

## Sandbox and launch

- `./server` and `~` in a command are not resolved against the working directory.
- `.zshrc` PATH is not read, only the login shell's. Say so in the error.
- No test covers the deny-list through the global scopes.
- A configured working directory is made readable only when it is not `/`, `/Users`, home or an ancestor of home (R7). A server whose working directory is home gets a denial; the user grants home in scopes.
- A server cannot write into a chat's Work folder (R7d). The data directory is on the deny-list. The spec now says so. Writing files needs another folder.

## Tool lists, names and the catalogue

- Rebuild time of the tool registry is only asserted under 50 ms in debug. Measure in release.
- The numbered-ending naming path (name cut to exactly 64) has no test.
- A schema with `type` other than `object` is accepted.
- `addAlwaysRule(for: String)` overload is still public. One test, `allowAlwaysWritesRuleKey`, is a tautology. There is no file round-trip taint test. `outsideContent` is read when the registry is built, which can race with an edit.
- History guard is duplicated. Some helpers sit in `PermissionPolicy` and belong elsewhere.
- Rulings that cost something if wrong:
  - Servers are listed on add, enable, import and restart, not at reply start (R10). A freshly added server's tools appear after its first listing.
  - The grammar lists tool names as a prefix trie (R10b). Measured: 500 names add nothing per token. But the grammar itself costs about 8 ms per token (23.1 to 31.3 ms on Nemotron 4B, forced on) for JSON-format models; Nemotron and Qwen use XML and get no grammar. See `.superpowers/sdd/2026-12-10-mcp-client/task-13-report.md`. Look at the JSON `string` rule cost.
  - The catalogue counts permission-filtered tools, and a never-listed server shows no count (R10c).
  - Images from servers are raster only (R9b). SVG is dropped.
  - HEIC orientation is lost on re-encode. Large WebP and HEIC images are decoded at full size (off the main thread).
- `summaryInput` sizes the live card without "Tools in use". An oversized first `find_tools` result is cut in the middle of a JSON value. `startListings` runs before the argument checks. `modeHeldForRun` may not exercise a changed registry. A bare-JSON call to an unknown name becomes text (document it). `sentToolNames` is never cleared (harmless). No test for odd names in escaping.
- `MCPCatalogue.swift` holds three types. Split it.
- A manual `/compact` between runs counts neither the catalogue nor the tools in use (see M11 in `docs/compaction-followups.md`).

## Config and secrets

- Secrets inside arguments (`--token X`) and inside URL query strings are not detected on import.
- Import: the secret pattern fails open (`try?`). A non-object entry rejects the whole paste. An `sse` server with no url shows only the SSE problem. Test gaps: streamable-http, a projects-only fixture, each source left unchanged.
- A duplicate-name rename at decode is silent. A valid name over 24 characters is cut on load.
- A non-UTF-8 Keychain item reads as missing (undocumented).
- `MemorySecretStore` is public in the shipping target.
- No test for a blocked write or the set-aside failure path of the store.

## Settings screen

- Not tested: renaming or removing a secret row, the http warning, the Restart button.
- `MCPImport.available` parses other apps' files on the main thread each time the tab appears. `~/.claude.json` can be several MB. Do it off the main actor.
- The paste sheet hides problems. Rows are keyed by offset. The fixed 600x640 sheet overflows a small window. `AppFixture` is misaligned.
- Remove clears the server's permission rules and rename moves them (R12a). Check old chats that name the tool.

## Tests and tooling

- MetalUI #517 (the `nextDrawable` stall fix) is on MetalUI master (20268605). After the MCP merge, run the Bismuth frame check again in a quiet window. The trace now has `FrameTimingSample.drawableSkips` (`skips=`).
- Task 13's own minors: the live test passes on 1 of 5 and matches `17`/`25` loosely; the launch perf gate allows 10 ms; the `pgrep -f` tag matches machine-wide.

- The fake: rare flags are covered only by later tasks' tests. `setvbuf` does nothing. The net test's connect has no timeout; the write test truncates. HTTP fake uses `requiredInterfaceType = .loopback`, not an explicit 127.0.0.1 endpoint.
- Missing tests: ping and `-32601` replies, the bad-lines cap, the crash `stderrTail`, a 405 on GET, cancel during an event stream, DELETE on close, no crash-then-success manager test.
- Flakes seen once: `ImageIntakeTests.ingestRunsOffMainActor` (timing), `LauncherTests` in a combined run.
- A chat's unsandboxed chip test only checks the chip is present. It does not check a sandboxed step has none. The header zero-width joiner is not asserted.
- `mcp.launch` is a debug-build test, gated on `BISMUTH_PERF=1`; `bismuth-bench` cannot link `BismuthKit`. If a release measure is wanted, give the bench a Kit dependency.

## After the final review's fix wave

- **Orphans after an app crash.** A server's children are found only by the `BISMUTH_RUN` environment marker; there is no
  marker file (the shell tool has both). A platform binary hides its environment, so a crash can leave such a child
  running. Add a marker file, or sweep `<data>/MCP` servers' markers at launch.
- **The kicad server and the Apple stub.** See "Sandbox blocks the Apple Python stub" above: resolve `/usr/bin` stubs with
  `xcrun --find` in the launch plan. Not done.
- **A server named `web`.** Tools named `web_*` are now prefixed with the server name, but a server named `web` still
  produces `web_<tool>` when its tools are prefixed (a clash or a reserved name). Prefix such names further, or refuse
  the server name `web`.
- **The `find_tools` index is built at every reply start.** The shortcut check is cheap now (0.07 ms for 500 tools with
  about 2 MB of schemas), but a lookup offer still builds the index and catalogue: about 5 ms for those 500 tools in a
  debug build. Cache the index per registry build, as the spec sizes are.
- **No retry after a lost HTTP session (ruling RF3).** A 404 for an expired session ends the whole channel, so every
  pending call fails, including one the server had already accepted; retrying could run a non-idempotent tool twice.
  The call fails with the existing copy, the run is dropped as "The connection closed." (not a crash), and the next call
  starts a fresh session. A safe retry needs a per-request 404 signal from the channel (retry only the request whose
  own POST got the 404, and only before the server accepted it).
- **Quit has no hard cap.** Each server's stop is bounded (SIGKILL after 1 s, DELETE after 1 s; about 1.1 s measured with
  two servers that ignore SIGTERM), but `stopAll` waits for every stop rather than giving up at 1.5 s.
- **Settings hides a server's tool count while the network is off.** The row reads the same listings the catalogue
  does, which now leave out servers that need the network. The status already says "Network is off."
- **Trash folders after a crash.** A Remove renames the state folder to `MCP/.trash-<uuid>` and deletes it in the
  background; a crash in between leaves the trash folder. Sweep `.trash-*` at launch.
