# Found MCP servers: follow-ups

What the first version of found servers left open (2026-12-18).

- **The first switch-on in the hands-on pass didn't save.** The row's switch showed on but `mcp.json` was not written and
  nothing started; on a second try six servers switched on, saved and connected. Not reproduced since. If it comes back,
  check whether the Settings window's toggle reaches `setFoundEnabled` (the binding reads the in-memory settings, so a
  switch that shows on means memory changed).
- **Same name, different connection shows twice.** A second `github` with another connection is listed as `github-2`,
  and OpenCode's `browse` as `browse-2`. That follows the spec's `-2` rule; if it reads as clutter, consider grouping
  them under one row with a choice of source.
- **A renamed found server leaves its rules behind.** When a visible found server is renamed `-2` because an own server
  took its name (possible only by editing `mcp.json` by hand), its `mcp:<name>` permission rules and tool cache stay
  under the old name, and the own server inherits them. Move them with the rename.
- **Renaming an own copy carries the shared rules away.** A copy and the found server it came from share name-keyed
  rules; renaming the copy moves them, and deleting the renamed copy then removes them, so the found server comes back
  with none.
- **The kept-references note can be slightly wrong.** After Make a copy it says the kept values "come from your shell"
  even when a key-looking reference was not set there at all.
- **A switched-off found server shows less than an own one.** It leaves the manager, so Details has no tool list or
  server output and its tools can't be turned off one by one before it is switched on.
- **Downgrading loses found-server state.** An older build saves `mcp.json` without `found` and `findInOtherApps`; after
  upgrading again, found servers come back off and are announced once more. Own servers are not affected. Worth a line
  in the release notes.
- **Watching.** The home folder is a recursive FSEvents root (for `~/.claude.json`); idle cost measured at 0.01 s CPU in
  60 s. A folder that doesn't exist yet (say `~/.cursor`) is picked up only when its parent is watched; the stream
  starts after the first reading, so an edit during that reading waits for the next event.
- **Test detection.** The `XCTestConfigurationFilePath` / `XCTestBundlePath` check never fires under Swift Testing;
  `AppModel.runningUnderTests` also checks the process name. `UpdateStartPolicy` and `FoundNotifyPolicy` still use the
  environment only, which is safe because both also require a bundled `.app`.
- **Leftover import code.** `MCPImport.load` and `MCPImportSource` are now used only by tests (`LiveMCPTests`,
  `MCPImportTests`); remove them with those tests when convenient.
- **Formats not checked against each app's own source.** The readers follow `2026-12-17-mcp-config-formats.md`; Gemini's
  enablement file shape and exact-name matching, Windsurf `serverUrl` as streamable HTTP, and VS Code built-in variables
  beyond `${workspaceFolder}` are the least certain.
