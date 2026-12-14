# MCP Client Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bismuth's local model can use tools from any stdio or Streamable HTTP MCP server the user adds, found by
lookup, under the existing permissions, with local servers sandboxed.

**Architecture:**
- `BismuthCore/MCP/` holds the parts with no UI: config, secrets, import parsing, the client and both transports, the
  sandboxed launch plan, the tool index and the catalogue text.
- `BismuthKit/MCP/` holds `MCPServerManager`, which owns server processes and their lifecycle; `MCPTool`, the
  `BismuthTool` an MCP tool becomes; and `find_tools`, a chat tool.
- `AppModel.tools` stops being a fixed registry. It is rebuilt from the built-ins plus the manager's tools whenever
  either changes.
- A new `BismuthFakeMCP` executable is the test server, in stdio and HTTP modes.

**Tech Stack:**
- Swift 6 and SwiftPM, building on the existing `JSONRPCConnection`, `ServerProcess` and `SandboxProfile`.
- `URLSession` for HTTP, and the Security framework for the Keychain.
- Swift Testing.
- No new package dependencies. The official MCP Swift SDK is pre-1.0, and the surface needed is small.

**Spec:** `docs/superpowers/specs/2026-12-10-mcp-client-design.md` (approved 2026-12-10)

**Base:** master 4ac3ade. Branch `mcp/main` in `Developer/worktrees/bismuth/mcp-main`.

## Global Constraints

**Behaviour**
- Launching the app starts no MCP server. A server starts on a `find_tools` hit, on a call, when the shortcut needs its
  list, or when the user adds, enables or restarts it in Settings.
- Idle stop happens after 600 s without a call.
- Default call timeout is 120 s, set per server. Initialize timeout is 30 s.
- Protocol versions, most preferred first: `["2025-11-25", "2025-06-18", "2025-03-26"]`. Request the first. Accept any
  of the three in the reply. Anything else fails with `The server speaks MCP <v>, which Bismuth doesn't support.`
- Shortcut: when `alwaysLookUp` is false and `PromptEstimate.toolsTokens(specs:)` of every switched-on MCP tool is
  `≤ contextLength * 15 / 100`, those tools go in the tools block and there is no catalogue and no `find_tools`.
  - The mode is decided when a reply starts and held for the run.
- `find_tools` returns at most 5 tools and at most 1,200 tokens (4,800 characters). A catalogue line is at most 40
  tokens (160 characters).

**Security**
- An MCP tool runs without asking under Trusted only when the user marked it safe. `readOnlyHint` is displayed and
  never trusted.
- Outside content:
  - A result from a server with `outsideContent == true` (the default) taints the chat exactly as web content does
    (R19).
  - Every MCP result sets `readLocalData` (R20).
  - MCP specs never set `choosesTarget`.
  - R21 never applies to configured servers.
- Global network off:
  - HTTP servers disconnect (localhost too).
  - stdio servers restart without network.
  - Unsandboxed servers stop.
  - Global network off beats a server's own network allowance.
- Sandbox:
  - The deny-list wins over a server's extra folders unless the server is unsandboxed.
  - A server gets `<data>/MCP/<server>/` and its own temp folder, never a chat's Work folder.
- The master switch "Use MCP servers" off stops every server and removes every MCP tool. The global Shell switch
  doesn't touch MCP.
- Secrets live in the Keychain, service `Bismuth MCP`. `mcp.json` holds only `{"secret": "<account>"}` references.
- Import reads other apps' config files and never writes them. Tests never read the real files: they pass a temp
  home.

**Names and copy**
- A server name is lowercase `[a-z0-9-]`, at most 24 characters, unique. Duplicates get `-2`, `-3` and so on.
- A tool's exposed name:
  - its own name if that is unique among switched-on servers and not reserved;
  - otherwise `<server>_<tool>`;
  - then `[^A-Za-z0-9_-]` is replaced by `_`, and the name is cut to 64 characters while staying unique.
  - Reserved names are every built-in tool, `task_update`, `recall` and `find_tools`.
- Permission rule keys: `mcp:<server>/<tool>` (the tool's own name) and `mcp:<server>` for the whole server. A tool rule
  beats the server rule.
- Tool step title: `<server> · <tool>`, then a space and the first string argument cut to 60 characters, if there is one.
- Unsandboxed chip and terminal tag: `Unsandboxed` (red).
- Catalogue header, verbatim: `Tools from these MCP servers are not listed here. Call find_tools with what you need to
  get their names and parameters, then call them.`
- A `find_tools` call with no match returns: `No tools matched "<query>". Servers: <comma-separated names>.`
- A call to an unknown tool, with suggestions, returns: `<ChatLog.noSuchToolPrefix><name>. Closest matches: a, b, c.`
- A server failure returned as a result: `The <server> server isn't working: <reason>`

**Process**
- Opus orchestrates and Sonnet implements.
- Kill only PIDs you started.
- Clean temp folders.
- Never use `xctrace --launch`.
- Lint stays at the baseline of 15.
- Live model runs (`BISMUTH_LIVE=1`) take the shared GPU lock (memory: coordinate-gpu-with-sessions) and tell the
  controller first.

## Review Focus

1. **A server prints non-JSON lines to stdout** (banners, logs). Each bad line is skipped and added to the stderr
   tail, and the connection stays up. The test is in Task 3.
2. **A server hangs on initialize or on a call.** Initialize fails after 30 s with status `failed`. A call fails at its
   timeout and the server is kept. Stop cancels within 1 s and sends `notifications/cancelled`. The test is in Task 3.
3. **A server crashes during a call.** That call fails with the stderr tail, and the next use restarts it. Three exits
   within 60 s give status `failed` and no restart loop. The test is in Task 8.
4. **Huge lists and results.** 500 tools with 2 MB of schemas, or a 10 MB text result: the main actor never blocks
   for more than 16 ms in the manager, and the result is clipped to the budget. The tests are in Task 8 and Task 9.
5. **A config change while a call runs** (server disabled, removed, or network turned off). The in-flight call ends
   as failed with a reason, and the tool is gone from the next step. The test is in Task 8.

---

### Task 1: Message framing for MCP

**Files:**
- Modify: `Sources/BismuthCore/RPC/JSONRPCConnection.swift`, `Sources/BismuthCore/RPC/RPCFraming.swift`
- Test: `Tests/BismuthCoreTests/RPC/NDJSONFramingTests.swift`

**Interfaces:**
- Produces:
  - `public enum RPCWireFraming: Sendable { case contentLength, newlineDelimited, wholeMessages }`
  - `JSONRPCConnection.init(..., framing: RPCWireFraming = .contentLength, onBadFrame: (@Sendable (Data) -> Void)? = nil)`
  - `JSONRPCConnection.request(...)` gains a way for a caller to learn the request id it sent, used by Task 3 for
    `notifications/cancelled`. Add `public func requestWithID(_ method: String, params: JSONValue?, timeout: Duration?) -> (id: Int, result: Task<JSONValue, Error>)` or an equivalent that matches the existing API.
- What each framing means:
  - `.newlineDelimited`: one JSON message per line. Blank lines are ignored. A line that isn't JSON goes to
    `onBadFrame` and is skipped, without closing the connection. A line has a limit of 64 MB.
  - `.wholeMessages`: each `incoming` chunk is exactly one message (the HTTP channel). Outgoing messages are sent
    without framing.

- [ ] **Step 1: Write the failing tests.**
  - `ndjsonRoundTrip`: a request and response over an in-memory channel with `.newlineDelimited` yields the result.
  - `ndjsonSplitAndJoinedChunks`: a message split across 3 chunks, and two messages in one chunk, both decode, in
    order.
  - `ndjsonGarbageLineSkipped`: `"npm WARN x\n"` before a response calls `onBadFrame` once and the response still
    arrives.
  - `wholeMessagesPassThrough`: each chunk is decoded as one message.
  - `contentLengthUnchanged`: the existing RPC tests stay green.
- [ ] **Step 2:** Run `swift test --filter NDJSONFramingTests`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test --filter "NDJSONFramingTests|RPC"`. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): newline and whole-message framing for JSON-RPC`.

### Task 2: The fake MCP server (stdio)

**Files:**
- Create: `Sources/BismuthFakeMCP/main.swift`, and add an `executableTarget` and a product in `Package.swift`
  (dependency `BismuthCore`).
- Test: `Tests/BismuthCoreTests/MCP/FakeMCPSmokeTests.swift`

**Interfaces:**
- Produces: the binary `.build/debug/BismuthFakeMCP`. Its flags:
  - `--tools N`: N tools, default 3. Tools 0–2 are always:
    - `echo(text)`, which returns text;
    - `add(a: number, b: number)`, which returns text;
    - `picture()`, which returns a 1×1 PNG image item plus a text item.
    - Tools 3 and up are generated `tool_<i>`, each with an issue- or file-themed description drawn from a fixed
      word list so search tests have realistic text. They include `create_issue`, `search_issues`, `list_pull_requests`
      and `get_file_contents`.
  - `--protocol V`: the version to answer with. The default is whatever the client asked for.
  - `--banner`: prints `fake-mcp starting…` to stdout before anything else.
  - `--hang initialize|<tool>`: never answers that request.
  - `--crash <tool>`: exits with code 3 when that tool is called.
  - `--big-result <tool>`: that tool returns 10 MB of text.
  - `--list-changed-after <tool>`: after that tool is called, it adds a tool and sends
    `notifications/tools/list_changed`.
  - `--error <tool>`: returns `isError: true` with the text `failed on purpose`.
  - `--structured <tool>`: returns only `structuredContent: {"ok": true}`.
  - `--page-size K`: pages `tools/list` K at a time with `nextCursor`.
  - `--record <file>`: appends every received method name, and `notifications/cancelled` params, as JSON lines.
  - `--write-test <path>`: the `echo` tool also tries to write `<path>` and reports `wrote` or `denied: <errno>`
    (Task 7's sandbox test).
  - `--net-test <host:port>`: the `echo` tool also tries a TCP connect and reports `connected` or `denied`.
  - `--http PORT`: Task 4 adds this.

- [ ] **Step 1: Write the failing test.** `fakeAnswersInitializeAndList`: spawn the fake with `--tools 5`, write an
  `initialize` line and a `tools/list` line by hand, and read back 2 JSON lines. Expect 5 tools, with
  `protocolVersion == "2025-11-25"`.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement the fake. It uses `JSONValue` and plain `FileHandle` stdio.
- [ ] **Step 4:** Run `swift build --product BismuthFakeMCP && swift test --filter FakeMCPSmokeTests`. Expect PASS.
- [ ] **Step 5:** Commit `test(mcp): fake MCP server`.

### Task 3: MCP client over stdio

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPClient.swift`, `Sources/BismuthCore/MCP/MCPTypes.swift`
- Test: `Tests/BismuthCoreTests/MCP/MCPClientTests.swift`

**Interfaces:**
- Consumes: Task 1's framing, Task 2's fake, and `ServerProcess`.
- Produces:
  - `public struct MCPServerInfo: Codable, Sendable, Equatable { name: String; version: String?; protocolVersion: String; instructions: String? }`
  - `public struct MCPToolDescriptor: Codable, Sendable, Equatable { name: String; title: String?; description: String; inputSchema: JSONValue; readOnlyHint: Bool? }`
  - `public enum MCPContent: Sendable, Equatable { case text(String), image(Data, mimeType: String), other(String) }`
  - `public struct MCPCallResult: Sendable, Equatable { content: [MCPContent]; structured: JSONValue?; isError: Bool }`
  - `public enum MCPError: Error, Equatable { case unsupportedVersion(String), initializeTimedOut, timedOut, serverExited(code: Int32, stderrTail: String), http(status: Int, body: String), protocolError(String) }`
  - `public actor MCPClient`:
    - `init(channel: any RPCByteChannel, framing: RPCWireFraming, initializeTimeout: Duration = .seconds(30))`
    - `static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]`
    - `func connect() async throws -> MCPServerInfo` sends `initialize` with `clientInfo {name: "Bismuth", version}`
      and `capabilities {}`, then `notifications/initialized`.
    - `func listTools() async throws -> [MCPToolDescriptor]` follows `nextCursor`.
    - `func callTool(_ name: String, arguments: [String: JSONValue], timeout: Duration) async throws -> MCPCallResult`.
      When its task is cancelled, it sends `notifications/cancelled {requestId, reason: "Stopped by the user"}` and
      throws `CancellationError`.
    - `func onToolsChanged(_ handler: @escaping @Sendable () -> Void)`
    - `var badLines: [String]`: the last 50 non-JSON lines, for the stderr tail.
    - `func close() async`
  - A server that answers a request (`ping`, `roots/list`, `sampling/createMessage` or `elicitation/create`) gets
    `ping → {}` and method-not-found for the rest.

- [ ] **Step 1: Write the failing tests.** All of them run against the fake:
  - `connectListsAndCalls`: `echo` returns `.text("hi")`.
  - `pagination`: with `--page-size 2 --tools 7`, the list has 7 tools.
  - `versionDowngrade`: with `--protocol 2025-03-26`, connect succeeds.
  - `unsupportedVersion`: with `--protocol 2024-11-05`, expect `.unsupportedVersion("2024-11-05")`.
  - `bannerIsSkipped`: with `--banner`, connect succeeds and `badLines` contains `fake-mcp starting…`.
  - `initializeHangTimesOut`: with `--hang initialize` and the timeout set to 1 s, expect `.initializeTimedOut`.
  - `callTimeout`: with `--hang echo` and a 1 s timeout, expect `.timedOut`, then `add` still works.
  - `cancelSendsNotification`: with `--hang echo --record f`, cancel the task after 200 ms. It throws within 1 s, and
    the record has `notifications/cancelled` with the right `requestId`.
  - `crashMidCall`: with `--crash echo`, expect `.serverExited(code: 3, …)`.
  - `isErrorAndStructured`: `--error` gives `isError == true`, and `--structured` gives `structured == {"ok": true}`
    with `content` empty.
  - `listChangedNotifies`: with `--list-changed-after echo`, the handler fires once, and the re-list has one more tool.
  - `imageContent`: `picture` gives `.image(png, mimeType: "image/png")`.
- [ ] **Step 2:** Run `swift test --filter MCPClientTests`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): MCP client over stdio`.

### Task 4: Streamable HTTP transport

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPHTTPChannel.swift`
- Modify: `Sources/BismuthFakeMCP/main.swift` (`--http PORT`, serving `POST /mcp`)
- Test: `Tests/BismuthCoreTests/MCP/MCPHTTPTests.swift`

**Interfaces:**
- Produces: `public final class MCPHTTPChannel: RPCByteChannel`, with
  `init(url: URL, headers: [String: String], session: URLSession = .shared)`. It is used with
  `framing: .wholeMessages`.
  - Each `send` is a `POST` with `Content-Type: application/json` and `Accept: application/json, text/event-stream`.
  - It keeps `Mcp-Session-Id` from the initialize response and sends it on every later request. After initialize it
    also sends `MCP-Protocol-Version: <negotiated>`.
  - A `202` yields nothing.
  - An `application/json` body is yielded as one message.
  - A `text/event-stream` body yields each event's `data:` as one message.
  - After `notifications/initialized` it opens `GET` for server messages. A `405` means skip it.
  - A `404` with a session id closes the channel with `MCPError.http(status: 404, …)`, so the manager reconnects on
    next use.
  - Any other non-2xx status gives `MCPError.http(status:body:)`, with the body cut to 500 characters.
  - `close()` sends `DELETE` with the session id and ignores errors.
- The fake's HTTP mode:
  - It binds `127.0.0.1` only and uses the same tools and flags.
  - It answers `tools/call` as SSE when `--sse-calls` is set, and as JSON otherwise.
  - It requires `Authorization: Bearer test-token` when `--require-token` is set, and returns 401 without it.

- [ ] **Step 1: Write the failing tests.**
  - `httpConnectListCall`: the JSON-response path.
  - `httpSSECall`: the same call works with `--sse-calls`.
  - `sessionIdEchoed`: the second request carries the session id. Read it from `--record`.
  - `missingTokenIs401`: `--require-token` without the header gives `.http(status: 401, …)`. With
    `headers: ["Authorization": "Bearer test-token"]` it connects.
  - `listChangedOverGetStream`.
- [ ] **Step 2:** Run `swift test --filter MCPHTTPTests`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): Streamable HTTP transport`.

### Task 5: Server settings, secrets and the store

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPConfig.swift`, `Sources/BismuthCore/MCP/SecretStore.swift`,
  `Sources/BismuthCore/MCP/MCPStore.swift`
- Modify: `Sources/BismuthCore/Support/BismuthPaths.swift` (adds `mcpFile`, `<data>/mcp.json`, and
  `mcpDirectory`, `<data>/MCP/`)
- Test: `Tests/BismuthCoreTests/MCP/MCPStoreTests.swift`

**Interfaces:**
- Produces:
  - `public enum MCPValue: Codable, Sendable, Equatable { case plain(String), secret(account: String) }`. A plain value
    encodes as a JSON string, a secret as `{"secret": "<account>"}`.
  - `public struct MCPStdio: Codable, Sendable, Equatable { command: String; arguments: [String]; environment: [String: MCPValue]; workingDirectory: String? }`
  - `public struct MCPHTTP: Codable, Sendable, Equatable { url: String; headers: [String: MCPValue] }`
  - `public enum MCPTransport: Codable, Sendable, Equatable { case stdio(MCPStdio), http(MCPHTTP) }`
  - `public struct MCPSandbox: Codable, Sendable, Equatable { network = true; readable: [String] = []; writable: [String] = []; unsandboxed = false }`
  - `public struct MCPServerConfig: Codable, Sendable, Equatable, Identifiable`, with:
    - `id: UUID` and `name: String`;
    - `transport: MCPTransport` and `enabled = true`;
    - `outsideContent = true` and `sandbox: MCPSandbox`;
    - `timeoutSeconds = 120` and `note: String?`;
    - `disabledTools: Set<String>` and `safeTools: Set<String>`.
  - `public struct MCPSettings: Codable, Sendable, Equatable { enabled = true; alwaysLookUp = false; servers: [MCPServerConfig] = [] }`
  - `public static func MCPServerConfig.normalizedName(_ raw: String, taken: Set<String>) -> String`, following the
    Global Constraints rule.
  - `public protocol SecretStore: Sendable { func value(for account: String) -> String?; func set(_ value: String, for account: String) throws; func remove(_ account: String) throws }`
  - `KeychainSecretStore` (service `Bismuth MCP`, generic password) and `MemorySecretStore`, which tests use.
  - `public static func MCPSecrets.account(server: UUID, kind: String, key: String) -> String` returns
    `"<uuid>/<env|header>/<key>"`.
  - `public func MCPServerConfig.resolvedEnvironment(_ secrets: SecretStore) -> [String: String]` and
    `resolvedHeaders(_:)`. A missing secret resolves to an empty string and is reported by
    `missingSecrets(_:) -> [String]`.
  - `public actor MCPStore` copies `PermissionsStore`'s behaviour: lenient decode, atomic sorted-keys write, and an
    unreadable file moved aside as `.bad-<ms>`. It has `load() -> MCPSettings`, `save(_:)` and `waitForInitialWrite()`.
- Removing a server removes its Keychain items and its `<data>/MCP/<name>/` folder.

- [ ] **Step 1: Write the failing tests.**
  - `roundTripWithSecretReference`: the written JSON contains `{"secret":` and never the secret text.
  - `lenientDecode`: unknown keys and a missing `sandbox` decode to the defaults.
  - `badFileSetAside`.
  - `normalizedNames`: `"GitHub MCP!" → "github-mcp"`. A taken name gives `"github-mcp-2"`. A 40-character name is
    cut to 24 characters.
  - `missingSecretReported`.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS.
- [ ] **Step 5:** Commit `feat(mcp): server settings, Keychain secrets and store`.

### Task 6: Import and paste

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPImport.swift`
- Test: `Tests/BismuthCoreTests/MCP/MCPImportTests.swift`, plus fixtures written inline into a temp home

**Interfaces:**
- Produces:
  - `public enum MCPImportSource: String, CaseIterable, Sendable { case claudeCode, claudeDesktop, cursor, lmStudio }`
  - `MCPImportSource.path(home:)`. The paths are, in order:
    - `.claude.json` (only its top-level `mcpServers`);
    - `Library/Application Support/Claude/claude_desktop_config.json`;
    - `.cursor/mcp.json`;
    - `.lmstudio/mcp.json`.
  - `public static func MCPImport.available(home: URL) -> [MCPImportSource]`: only sources whose file exists and has
    at least one server.
  - `public struct MCPImportedServer: Sendable, Equatable { config: MCPServerConfig; secrets: [String: String]; problem: String? }`.
    `secrets` maps account to value and is written to the `SecretStore` only when the user confirms.
  - `public static func MCPImport.parse(_ data: Data, taken: Set<String>) throws -> [MCPImportedServer]`. It accepts
    `{"mcpServers": {...}}` or a bare `{name: entry}` map. An entry is:
    - stdio: `command`, `args`, `env`, `cwd`;
    - http: `type` is `http` or `streamable-http`, or a `url` with no `type`, plus `headers`.
    - `type: "sse"` is imported disabled, with the problem `Uses the older SSE transport, which Bismuth doesn't support.`
    - An entry with neither `command` nor `url` gets the problem `Has no command or address.`
  - `public static func MCPImport.looksSecret(_ name: String) -> Bool` matches the case-insensitive regex
    `(key|token|secret|password|passwd|auth|credential|cookie|session)`. Matching env and header values become
    secrets. Every `Authorization` header is a secret.
  - The import never writes a source file. A test checks this by comparing each source file's modification date and
    bytes before and after.

- [ ] **Step 1: Write the failing tests.**
  - `parsesClaudeCodeShape`: a stdio entry, an http entry with a header, and an sse entry, with the expected problems.
  - `secretsExtracted`: `GITHUB_TOKEN` and `Authorization` go to secrets, and `DEBUG` stays plain.
  - `bareMapPaste`.
  - `availableOnlyExisting`: a temp home with two of the four files.
  - `importNeverWrites`.
  - `nameClashes`: a name already taken comes out with `-2`.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS.
- [ ] **Step 5:** Commit `feat(mcp): import from other apps and pasted JSON`.

### Task 7: Sandboxed launch

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPLaunch.swift`, `Sources/BismuthCore/MCP/LoginPath.swift`
- Modify: `Sources/BismuthCore/Tools/Builtin/SandboxProfile.swift`
- Test: `Tests/BismuthCoreTests/MCP/MCPLaunchTests.swift`

**Interfaces:**
- Produces:
  - `public static func SandboxProfile.makeForServer(scopes: Scopes, stateDirectory: URL, tempDirectory: URL, extraReadable: [String], extraWritable: [String], network: Bool, home: URL, dataDirectory: URL) -> String`
    - It uses the same base as `make`.
    - `stateDirectory` is carved out of the data-directory deny, as the Work folder is.
    - The executable's folder and its parent are readable (`extraReadable` already holds them, see `plan`).
    - The deny-list stays last.
  - `public enum LoginPath { public static func current() async -> String }` runs `/bin/zsh -l -c 'printf %s "$PATH"'`
    once and caches it, with a 5 s timeout. Its fallback is `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`.
  - `public struct MCPLaunchPlan: Sendable, Equatable { executable: String; arguments: [String]; environment: [String: String]; stateDirectory: URL; tempDirectory: URL; sandboxed: Bool }`
  - `public static func MCPLaunch.plan(_ server: MCPServerConfig, stdio: MCPStdio, environment: [String: String], scopes: Scopes, home: URL, dataDirectory: URL, loginPath: String) throws -> MCPLaunchPlan`
    - It resolves `command` with `ServerProcess.resolve(_, path: loginPath)`. If that fails it throws
      `MCPError.protocolError("Can't find <command> on your PATH.")`.
    - Sandboxed: the plan runs `/usr/bin/sandbox-exec -p <profile> <resolved> <args>`, with
      `network = scopes.network && server.sandbox.network`.
    - Unsandboxed: the plan runs `<resolved> <args>`. The plan doesn't check network. The manager stops the server
      while `scopes.network` is false.
    - The environment is:
      - `PATH=<loginPath>`, `HOME=<real home>`, `TMPDIR=<temp>` and `LANG=en_US.UTF-8`;
      - `XDG_CACHE_HOME=<state>/cache` and `npm_config_cache=<state>/npm`;
      - the `ProcessSweep` marker variable;
      - then the server's resolved environment, which wins.
    - The working directory is `workingDirectory`, or the state folder.

- [ ] **Step 1: Write the failing tests.** They run the fake through `ServerProcess` with the plan:
  - `sandboxedCannotWriteOutsideFolders`: `--write-test ~/bismuth-mcp-probe-<uuid>` is denied (and nothing is created),
    while `--write-test <state>/probe` succeeds.
  - `extraWritableAllows`: an extra writable temp folder succeeds.
  - `denyListWins`: an extra readable `~/.ssh` is still denied for reading. Use the profile text plus a read probe
    flag, or assert on the profile's order.
  - `networkOffDenies`: `--net-test 127.0.0.1:<port of a listener the test opened>` is denied when either switch is
    off, and connects when both are on.
  - `unsandboxedPlanHasNoSandboxExec`.
  - `missingCommandMessage`.
  - `secretsInEnvironment`: a resolved secret reaches the child. Have the fake echo an env var through `echo`'s
    `--env-echo NAME` flag, adding that flag to the fake.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS.
- [ ] **Step 5:** Commit `feat(mcp): sandboxed launch for stdio servers`.

### Task 8: Server manager

**Files:**
- Create: `Sources/BismuthKit/MCP/MCPServerManager.swift`
- Modify: `Sources/BismuthKit/App/AppModel.swift` (own the manager, load `MCPStore`, call `stopAll()` from
  `shutdown()`)
- Test: `Tests/BismuthKitTests/MCPServerManagerTests.swift`

**Interfaces:**
- Consumes: Tasks 3–7.
- Produces:
  - `public enum MCPServerStatus: Equatable, Sendable { case notStarted, starting, connected(tools: Int), failed(String), disconnected(String) }`
  - `public struct MCPToolHandle: Sendable, Equatable { serverID: UUID; server: String; descriptor: MCPToolDescriptor; outsideContent: Bool; unsandboxed: Bool; safe: Bool }`
  - `@MainActor @Observable public final class MCPServerManager`:
    - `init(settings: MCPSettings, secrets: any SecretStore, dataDirectory: URL, home: URL, idleTimeout: Duration = .seconds(600))`
    - `private(set) var status: [UUID: MCPServerStatus]` and `private(set) var revision: Int`. `revision` bumps
      whenever the set of tools changes.
    - `func stderrTail(_ id: UUID) -> String`: the process stderr plus the client's `badLines`, last 64 KB.
    - `func tools() -> [MCPToolHandle]`: enabled servers and enabled tools, from the cache
      (`<data>/MCP/<name>/tools.json`, holding descriptors and `instructions`). It starts nothing.
    - `func instructions(_ id: UUID) -> String?`
    - `func call(_ handle: MCPToolHandle, arguments: [String: JSONValue]) async throws -> MCPCallResult`. It starts the
      server if needed, refreshes the idle timer, and applies the server's `timeoutSeconds`.
    - `func refresh(_ id: UUID) async`: connect, list, write the cache, bump `revision`. Called on add, enable,
      restart and `list_changed`.
    - `func apply(_ settings: MCPSettings, scopes: Scopes)`:
      - It restarts a server whose config, or the scopes it depends on, changed.
      - It stops disabled or removed servers. Their in-flight calls fail with `The <server> server was turned off.`
      - Global network off disconnects HTTP servers, stops unsandboxed servers, and restarts sandboxed stdio servers
        without network.
      - `settings.enabled == false` stops all servers and makes `tools()` empty.
    - `func restart(_ id: UUID) async` and `func stopAll() async`.
  - Crashes:
    - An exit during a call fails that call with `MCPError.serverExited`. The next call restarts the server.
    - Three exits within 60 s set `.failed("Stopped after crashing 3 times in a minute.")`, and it doesn't restart
      until the user restarts it or edits it.
  - Listing and decoding run off the main actor. The manager only swaps in finished results.
  - Every stdio server has its own process group and the `ProcessSweep` marker, and all are stopped on quit.

- [ ] **Step 1: Write the failing tests.** They use the fake with a temp data dir and `MemorySecretStore`:
  - `launchStartsNothing`: after init with 3 servers, `status` is all `.notStarted` and there are no child processes.
    Check `pgrep -P <test pid>`.
  - `toolsFromCacheWithoutStarting`.
  - `callStartsLazilyAndIdleStops`: with `idleTimeout` 1 s, a call connects, and after 1.5 s the status is
    `.notStarted` with no child.
  - `crashRestartsThenGivesUp`.
  - `disableDuringCallFails`: with `--hang echo`, call, then `apply` with the server disabled. The call throws within
    1 s with the turned-off message, and `tools()` no longer lists it.
  - `networkOffRules`: an HTTP server goes to `.disconnected`, an unsandboxed one stops, and a sandboxed one restarts.
    Assert on its new launch plan's network flag.
  - `masterSwitchOff`: `tools()` is empty and all servers are stopped.
  - `listChangedBumpsRevision`.
  - `bigListStaysResponsive`: with `--tools 500`, `refresh` runs while a main-actor ticker every 5 ms never sees a gap
    over 16 ms.
  - `quitLeavesNoProcess`: after `stopAll()`, no child of the test remains.
- [ ] **Step 2:** Run `swift build --product BismuthFakeMCP && swift test --filter MCPServerManagerTests`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS.
- [ ] **Step 5:** Commit `feat(mcp): server manager with lazy start, idle stop and crash limits`.

### Task 9: MCP tools in chats, with permissions and taint

**Files:**
- Create: `Sources/BismuthKit/MCP/MCPTool.swift`, `Sources/BismuthCore/MCP/MCPToolNaming.swift`,
  `Sources/BismuthCore/MCP/MCPResultMapping.swift`
- Modify:
  - `Sources/BismuthCore/Tools/ToolTypes.swift`: `ToolGroup.mcp`, plus `ToolSpec.origin: MCPOrigin?` (not encoded)
    and `ToolSpec.ruleKey`.
  - `Sources/BismuthCore/Chat/ChatBlock.swift`: `ToolBlockRecord.origin: ToolOrigin?`, decoded if present.
  - `Sources/BismuthCore/Permissions/PermissionPolicy.swift`: rule lookup through `ruleKey`, falling back to the
    server rule.
  - `Sources/BismuthKit/Tools/ToolTurn.swift` and `ChatSession.swift`: taint and local-data seeding from
    `record.origin`.
  - `Sources/BismuthKit/App/AppModel.swift`:
    - `tools` becomes the rebuilt registry `ToolRegistry(tools: builtins + manager.tools().map(MCPTool.init))`. It is
      rebuilt when `manager.revision` or the MCP settings change.
    - `addAlwaysRule(for spec: ToolSpec)` writes `rules[spec.ruleKey]`.
- Test: `Tests/BismuthCoreTests/MCP/MCPNamingAndPolicyTests.swift`, `Tests/BismuthKitTests/MCPToolTurnTests.swift`

**Interfaces:**
- Produces:
  - `public struct MCPOrigin: Sendable, Equatable { serverID: UUID; server: String; tool: String; outsideContent: Bool; unsandboxed: Bool; readOnlyHint: Bool? }`
  - `public struct ToolOrigin: Codable, Sendable, Equatable { server: String; tool: String; outsideContent: Bool; unsandboxed: Bool }`.
    Stored on the record when the call is made.
  - `ToolSpec.ruleKey: String` is `"mcp:<server>/<tool>"` for MCP tools and `name` otherwise.
    `PermissionSettings.serverRuleKey(_ server: String) -> String` is `"mcp:<server>"`.
  - `public static func MCPToolNaming.exposedNames(_ tools: [(server: String, tool: String)], reserved: Set<String>) -> [String]`,
    in input order, following the Global Constraints rule.
  - An MCP `ToolSpec` has:
    - `name` set to the exposed name and `description` set to the descriptor's description;
    - `parameters` set to `inputSchema`. A schema that isn't an object becomes `{"type":"object","properties":{}}`.
    - `isReadOnly` set to `handle.safe`, `group: .mcp` and `choosesTarget: false`.
  - `MCPTool: BismuthTool` runs `manager.call`. Errors map to an `isError` output with the failure copy.
  - `public static func MCPResultMapping.output(_ r: MCPCallResult, budgetTokens: Int, saveImage: (Data, String) throws -> URL) -> ToolOutput`
    - Text items are joined with blank lines.
    - Use `structured`, pretty-printed, only when there is no text.
    - Use the first image as `imageForModel`, saved where `web_look` saves snapshots. Any other images are noted as
      `[N more images]`.
    - `other` items become `[<type> content omitted]`.
    - Cut the text to `budgetTokens * 4` characters, with the same cut note built-in tools use.
    - `isError` passes through.
    - An image reaches the model only when the loaded model can see. Otherwise the result keeps the text and adds
      `[image omitted: the model can't see images]`.
  - Taint:
    - In `ToolTurn.run`, after an MCP tool:
      - `turn.tainted = true` if `origin.outsideContent`;
      - `turn.readLocalData = true` always.
    - Seeding at turn start:
      - `tainted` is true when the history has a web result, or an MCP result whose `origin.outsideContent` is true;
      - `readLocalData` is true when the history has a files or shell result, or any MCP result.

- [ ] **Step 1: Write the failing tests.**
  - Naming:
    - `uniqueNamesKept`: `echo` stays `echo`.
    - `clashPrefixed`: `search` on two servers gives `a_search` and `b_search`.
    - `reservedPrefixed`: a server tool named `read_file` gives `srv_read_file`.
    - `sanitizedAndCut`: `weird.tool name!` gives `weird_tool_name_`, and a 100-character name is 64 characters and
      unique.
  - Policy:
    - `serverRuleApplies`: `mcp:srv` set to `never` denies; a tool rule `always` beats a server rule `ask`.
    - `safeOnlyWhenMarked`: under Trusted, an unmarked tool with `readOnlyHint: true` asks, and a marked one runs.
    - `taintedAsksEvenSafe`: a safe-marked tool asks once tainted.
    - `allowAlwaysWritesRuleKey`.
  - Turn tests use the fake engine and the fake MCP:
    - `outsideContentTaints`: after a call to a server with `outsideContent` on, the next non-safe tool asks.
    - `ownDataDoesNotTaint`: the same with it off, and the tool runs under Trusted.
    - `historySeedsTaint`: a reopened chat with an outside-content MCP result starts tainted.
    - `bigResultClipped`: with `--big-result echo`, the result is at most the budget plus the note.
    - `imageResultToVisionModel`.
    - `errorResult`: `--error` gives a failed block with `failed on purpose`.
- [ ] **Step 2:** Run `swift test --filter "MCPNamingAndPolicyTests|MCPToolTurnTests"`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it, and also `ToolTurnTests`, `StepLimitTests` and `WebLookTurnTests`. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): MCP tools in chats under permissions and taint`.

### Task 10: Finding tools

**Files:**
- Create: `Sources/BismuthCore/MCP/MCPToolIndex.swift`, `Sources/BismuthCore/MCP/MCPCatalogue.swift`,
  `Sources/BismuthKit/MCP/FindTools.swift`
- Modify:
  - `Sources/BismuthKit/Tools/ChatTools.swift`: `find_tools` is a chat tool, with no permission and no taint.
  - `Sources/BismuthKit/App/ChatSession.swift`: pick the mode at reply start, build the system prompt with the
    catalogue, and hand the parser every switched-on MCP spec.
  - `Sources/BismuthKit/Tools/ToolTurn.swift`: suggestions for unknown names.
  - `Sources/BismuthCore/Compaction/PromptEstimate.swift`: make `toolsTokens(specs:)` public.
  - `Sources/BismuthCore/TaskCard/TaskCardRenderer.swift`: `toolsInUse: [String] = []` on both renderers.
- Test: `Tests/BismuthCoreTests/MCP/MCPToolIndexTests.swift`, `Tests/BismuthKitTests/FindToolsTurnTests.swift`

**Interfaces:**
- Produces:
  - `public struct MCPToolIndex: Sendable`, with `init(_ specs: [ToolSpec])` and
    `func search(_ query: String, server: String? = nil, limit: Int = 5) -> [ToolSpec]`.
    - Tokens: split on non-alphanumerics, `_` and camelCase; lowercase; drop the 30 most common English stop words;
      strip a trailing `s`, `es` or `ing`.
    - Score: BM25 (k1 1.2, b 0.75), with field weights name 3, parameter names 2 and description 1. Ties break by name.
  - `public static func MCPToolIndex.render(_ specs: [ToolSpec], maxChars: Int = 4_800) -> String`
    - One block per tool: `name (server): description`, cut to 300 characters.
    - Then the line `  parameters: <compact JSON>`, where the JSON is the schema's `properties` with only `type`,
      `enum` and `description` (cut to 80 characters), plus `required`.
    - Whole tools are dropped from the end to fit `maxChars`.
  - `public static func MCPCatalogue.render(_ entries: [(server: String, line: String, toolCount: Int)]) -> String`
    - The header copy from Global Constraints.
    - Then one line per server: `- <server>: <line> (<n> tools)`, with the whole line cut to 160 characters.
    - `line` is the user's `note`, else the first sentence of `instructions`, else the server name.
  - `public enum MCPOfferMode: Sendable { case none, direct, lookup }` and
    `public static func MCPOfferMode.choose(mcpSpecs: [ToolSpec], contextLength: Int, alwaysLookUp: Bool) -> MCPOfferMode`
  - `FindTools.spec` is `find_tools(query: string (required), server: string)`, with the description
    `Search the tools of the MCP servers listed in the system prompt. Returns up to 5 tools with their parameters; call them by name afterwards.`
  - A `find_tools` result can start one server's `refresh` when that server has never been listed. Until then the
    tool searches the cache.
  - `public static func MCPToolsInUse.names(_ blocks: [ChatBlock]) -> [String]`. It takes the exposed names from
    MCP-origin tool calls and from `find_tools` results (the first token of each tool block). It keeps the newest 10,
    oldest first. Renderers print `Tools in use: a, b, c` when the list isn't empty.
  - Mode wiring at reply start:
    - `.direct`: the engine gets built-ins plus the MCP specs.
    - `.lookup`: the engine gets built-ins plus `find_tools`, and the system prompt is
      `settings.systemPrompt + "\n\n" + catalogue`.
    - `.none` (no MCP tools): no change from today.
    - In every mode, `ToolCallParser` and dispatch get every switched-on MCP spec.
  - Unknown name in `.lookup` mode: the result is `<noSuchToolPrefix><name>. Closest matches: …`, with the top 3 from
    `search(name)`.

- [ ] **Step 1: Write the failing tests.**
  - Index, over the fake's 100-tool set:
    - `findsCreateIssue`: `search("open a new issue")` has `create_issue` in first place.
    - `serverFilter`.
    - `renderFitsBudget`: 5 big tools render at 4,800 characters or fewer, as whole tools.
    - `fiveHundredToolsUnder20ms`: building the index plus one search over 500 specs takes 20 ms or less in release.
      In debug, skip it unless `BISMUTH_PERF=1`.
  - Mode:
    - `smallSetIsDirect`: 3 fake tools at 8K context give `.direct`.
    - `largeSetIsLookup`: 100 tools give `.lookup`.
    - `alwaysLookUpForces`.
    - `noToolsIsNone`.
  - Turn tests, scripting the fake engine:
    - `lookupThenCall`: the model calls `find_tools("add two numbers")`, then `add`. Both blocks finish, and the
      engine's recorded tools are built-ins plus `find_tools` only.
    - `unfoundButRealNameRuns`: the model calls `tool_42` without looking it up, and it runs after permission.
    - `unknownNameSuggests`.
    - `modeHeldForRun`: switching a server on mid-run doesn't change the recorded tools until the next reply.
    - `toolsInUseOnCard`: after compaction, the pinned card text contains `Tools in use: add`.
    - `catalogueInSystemPrompt`: the recorded system prompt has the header and `- fake: … (100 tools)`.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it, plus `CompactionTurnTests` and `TaskCardTurnTests`. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): find_tools, catalogue and the direct shortcut`.

### Task 11: MCP steps in the chat and the terminal

**Files:**
- Modify: `Sources/BismuthKit/Chat/ToolBlockView.swift` (`summary`, chip, approval reason),
  `Sources/BismuthTerminal/BlockRenderer.swift` (`toolHeader` and `approvalLine`)
- Test: `Tests/BismuthKitTests/ToolBlockViewTests.swift` and `Tests/BismuthTerminalTests/BlockRendererTests.swift`
  (add cases to both)

**Interfaces:**
- Consumes: `ToolBlockRecord.origin`.
- The title follows the Global Constraints rule, for example `github · search_issues  repo:foo is:open`.
- An unsandboxed origin shows a red `Unsandboxed` chip next to the status chip. The terminal adds `[Unsandboxed]` in
  red.
- The approval row's reason line starts `From the <server> MCP server.`, then the existing ask reason if there is one.
- `find_tools` blocks get the title `Looked up tools: <query>`.

- [ ] **Step 1: Write the failing tests.**
  - `mcpTitle`.
  - `mcpTitleNoStringArgument` (title only).
  - `unsandboxedChip`.
  - `approvalNamesServer`.
  - `findToolsTitle`.
  - In the terminal, the same four.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it. PASS.
- [ ] **Step 5:** Commit `feat(mcp): server names and sandbox state on tool steps`.

### Task 12: MCP settings

**Files:**
- Modify: `Sources/BismuthKit/Settings/SettingsWindow.swift`. Add a `TabStrip` with `Permissions` and `MCP servers`,
  and widen the window if needed.
- Create:
  - `Sources/BismuthKit/Settings/MCPSettingsView.swift`;
  - `Sources/BismuthKit/Settings/MCPServerEditor.swift`, a sheet;
  - `Sources/BismuthKit/Settings/MCPImportSheet.swift`.
- Modify: `Sources/BismuthKit/App/AppModel.swift`. Add `updateMCP(_ change: (inout MCPSettings) -> Void)`, debounced
  like `updatePermissions`, which calls `manager.apply`.
- Test: `Tests/BismuthKitTests/MCPSettingsViewTests.swift`

**Interfaces:**
- `MCPSettingsView` has, top to bottom:
  - the toggle `Use MCP servers` (`mcp.enabled`) and the toggle `Always look tools up` (`mcp.alwaysLookUp`);
  - the buttons `Add server…`, `Paste JSON…` and `Import…`. Import is shown only when `MCPImport.available` isn't
    empty.
  - one row per server: an enable toggle, the name, a status text, the tool count, a red `Unsandboxed` badge, and the
    buttons `Edit…`, `Restart` and `Remove`;
  - an empty state: `No MCP servers yet.`
- `MCPServerEditor` has:
  - `Local program` or `Web address`;
  - the fields name, command, arguments, environment (key, value and a `Secret` checkbox per row), working folder,
    URL and headers (same row shape);
  - the toggle `Brings in other people's text`;
  - the sandbox block (Network, readable and writable folder lists reusing `folderList`'s pattern, and
    `Run without the sandbox`, which asks for confirmation with `This server will run with your full access. Run it without the sandbox?`);
  - `Timeout (seconds)` and `Description`;
  - the server rule picker (`Ask`/`Always`/`Never`/`Default`);
  - the tools list: per tool, an on/off switch, `Mark as safe`, a dimmed `says read-only` when `readOnlyHint` is true,
    and a rule picker;
  - `Server output`: a selectable monospace stderr tail;
  - `Save` and `Cancel`.
  - Missing secrets show `Needs a value` on the row.
- `MCPImportSheet` lists each available source and its servers, each with a checkbox (checked unless it has a
  problem). Problems show in red. `Import` writes the configs and the secrets, then refreshes each one.
- `Paste JSON…` is a text field plus `Add`, and uses `MCPImport.parse`.
- Accessibility IDs use the prefix `settings.mcp.*`, for example:
  - `settings.mcp.enabled` and `settings.mcp.alwaysLookUp`;
  - `settings.mcp.add`, `settings.mcp.import` and `settings.mcp.paste`;
  - `settings.mcp.row.<name>`, `settings.mcp.editor.save`, `settings.mcp.editor.unsandboxed` and
    `settings.mcp.tool.<name>.safe`.
- Any MetalUI control that's missing goes to the MetalUI session. Use a plain fallback meanwhile and record the gap in
  `docs/metalui-gaps.md`.

- [ ] **Step 1: Write the failing tests.** They use the same headless view test style as `SettingsWindowTests`:
  - `tabsSwitch`.
  - `emptyState`.
  - `addLocalServerSaves`: fill the form, Save, and `mcp.json` has the server.
  - `secretGoesToKeychain`: a `MemorySecretStore` holds it and the file has a reference.
  - `unsandboxedNeedsConfirmation`.
  - `importSheetListsSources`: a temp home with a fixture.
  - `markSafeWritesConfig`.
  - `masterSwitchStopsServers`.
- [ ] **Step 2:** Run it. FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run it, plus `SettingsWindowTests`. Expect PASS.
- [ ] **Step 5:** Commit `feat(mcp): MCP servers in Settings`.

### Task 13: Measurements, live run, real servers and docs

**Files:**
- Modify: `Sources/bismuth-bench/` (an `mcp` group)
- Create: `Tests/BismuthKitTests/LiveMCPTests.swift`, `docs/mcp-hands-on.md`, `docs/mcp-followups.md`

**Steps:**
- [ ] **Step 1: Bench.** Add these to `bismuth-bench`, and append each result to `Bench/results/perf-history.jsonl`:
  - `mcp.launch`: app model start with 6 configured servers versus 0. Gate: within noise, and no child process.
  - `mcp.findTools500`: index plus search, median of 50. Gate: 20 ms or less.
  - `mcp.catalogueTokens`: prompt tokens with 6 servers' catalogue.
- [ ] **Step 2: TTFT.** Compare a lookup-mode chat against a no-MCP chat on Nemotron 4B, interleaved A/B, 5 pairs,
  reporting the per-step difference.
  - This needs the GPU. Ask the controller for a go and take the GPU lock.
- [ ] **Step 3: Live run.** `LiveMCPTests.findsAndUsesATool` (`BISMUTH_LIVE=1`) uses Nemotron 4B and the fake with
  `--tools 100`.
  - The request is `Use the fake server to add 17 and 25, then tell me the sum.`
  - Run it 5 times and report the number of successes. A success means `find_tools` or `add` was called, `add` ran with
    17 and 25, and the reply contains 42.
  - Same GPU rules as Step 2.
- [ ] **Step 4: Real-server check.**
  - Import from the user's Claude Code config into a temp data dir.
  - Connect and list tools for each of the six. Make no tool calls.
  - Record each outcome in `docs/mcp-hands-on.md`:
    - works sandboxed;
    - works with allowances (name them);
    - works only unsandboxed;
    - fails, and why.
  - GitHub needs a token. If the import found none, record `needs a token` and move on.
  - Fix small sandbox gaps that block common servers, with a test for each. Everything else goes in the follow-ups.
- [ ] **Step 5: Docs.**
  - `docs/mcp-hands-on.md` is the user's checklist:
    - import your servers;
    - switch one off;
    - mark a tool safe;
    - a lookup chat with GitHub (token);
    - approve an outside-content step;
    - network off;
    - `Unsandboxed` badge;
    - the terminal shows `server · tool`.
  - `docs/mcp-followups.md` holds the parked items.
- [ ] **Step 6:** Commit `bench+docs(mcp): measurements, live run and hands-on checklist`.
