# Found MCP Servers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bismuth reads other apps' MCP setups, lists the relevant servers (off) under "Found on this Mac", follows the
source app for connection and keys, and announces new ones with a macOS notification that can enable them.

**Architecture:** BismuthCore gains pure readers (lenient JSON, a TOML subset), per-app source adapters that turn files
into candidates, a merge step that gives candidates stable identities and names against stored entries, and a variable
expander. BismuthKit's `AppModel` runs discovery off the main thread, watches the files, keeps the last good reading per
file, and hands the manager an *effective* settings value (own servers plus found ones) that is never saved. A
notifier posts `UNUserNotificationCenter` notifications in a bundled app only. Settings › MCP shows the found servers.

**Tech Stack:** Swift 6, Swift Testing, MetalUI, Foundation, UserNotifications. No new packages.

**Spec:** `docs/superpowers/specs/2026-12-17-found-mcp-servers-design.md`; file formats in
`docs/superpowers/specs/2026-12-17-mcp-config-formats.md`.

## Global Constraints

- Other apps' files are only read: never written, locked, moved or created.
- No key or env/header value read from another app is written to `mcp.json`, the Keychain, a log line or a test fixture
  copied from a real file. Log file paths and counts only.
- A found server is off (`enabled == false`) until the user switches it on; no found server runs or offers tools before.
- Tests use temp home folders and `MemorySecretStore`; never the real home, Keychain, `~/.codex`, `~/.config/opencode`,
  `~/.claude`, `~/.claude.json`. No test links to `/` or `$HOME`.
- No new package dependencies.
- `ComposerKeystrokeCostTests` budget unchanged (47 element requests); `NoContentSteeringTests` unchanged (no prompt text).
- Labels show the server name only; "Set up in <App>" appears only in a found server's details.
- Copy, verbatim: section "Found on this Mac"; switch "Find servers in other apps"; details "Set up in <App>. Change its
  command or keys there."; button "Make a copy"; single notification title "Found an MCP server", body
  "<name> runs <program> on this Mac" or "<name> connects to <host>", actions "Enable" and "Not now"; batch title
  "Found <n> MCP servers", action "Review".
- Swift builds and tests run through the shared build lock with `-j 4` (the dispatch gives the lock path); check at least
  6 GB free before a build.
- Commits end with the session's attribution lines (given in each dispatch). Never commit `.superpowers/`.

## Review Focus

1. The user saves `~/.claude.json` while Bismuth is reading it (half-written JSON): nothing switches off or disappears;
   the last good reading stands (Task 3 test `unreadableFileKeepsLastGoodReading`, Task 5 test
   `halfWrittenSourceDoesNotStopAnEnabledServer`).
2. `~/.claude.json` is large (several MB, hundreds of projects): discovery stays off the main actor and quick (Task 3 test
   `largeClaudeFileReadsQuickly`, under 1 s for 5 MB / 500 projects in a debug build).
3. A shared server (`browse` in five apps) is removed from the app it follows but stays in another: it keeps its id,
   name and Bismuth settings and follows the next app (Task 2 test `sharedServerSurvivesRemovalFromFollowedApp`).
4. A found server's name never changes once assigned, even when an own server with that name is added later (Task 2 test
   `assignedNameIsStable`).
5. Turning the notification's Enable on with no window open enables the server and starts nothing until a model calls
   it (Task 6 test `enableFromNotificationWithNoWindow`).

---

## Parallel tracks

| Phase | Tasks (in parallel, each in its own worktree branched from the feature branch) |
|---|---|
| 1 | Task 1 (readers) ∥ Task 2 (model, merge, storage) |
| 2 | Task 3 (source adapters) ∥ Task 4 (variables) |
| 3 | Task 5 (AppModel discovery wiring) |
| 4 | Task 6 (notifications) ∥ Task 7 (Settings UI) |

Feature branch `feat/found-mcp`; one worktree per task. Each task is merged into
the feature branch after its review, before the next phase starts.

---

### Task 1: Lenient JSON and TOML subset readers

**Files:**
- Create: `Sources/BismuthCore/MCP/Found/LenientJSON.swift`, `Sources/BismuthCore/MCP/Found/MiniTOML.swift`
- Test: `Tests/BismuthCoreTests/MCP/LenientJSONTests.swift`, `Tests/BismuthCoreTests/MCP/MiniTOMLTests.swift`

**Interfaces:**
- Produces: `public enum LenientJSON { public static func object(_ data: Data) throws -> [String: Any] }` — accepts
  `//` and `/* */` comments and trailing commas outside strings, then `JSONSerialization`; throws on anything else or
  a non-object root.
- Produces: `public enum MiniTOML { public static func parse(_ text: String) throws -> [String: Any] }` — tables
  `[a.b]`, dotted keys, basic and literal strings (with `\"`, `\\`, `\n`, `\t`, `\uXXXX` escapes), multi-line basic
  strings, integers, booleans, arrays (of strings, numbers, inline tables), inline tables. Values: `String`, `Int`,
  `Bool`, `[Any]`, `[String: Any]`. Unsupported syntax (dates, floats, array-of-tables `[[x]]`) throws
  `MiniTOML.Error.unsupported(line: Int)`; malformed throws `.malformed(line: Int)`. Never crashes.

- [ ] **Step 1: Write failing tests**: `commentsAndTrailingCommas` (`{"a": 1, // x\n /* y */ "b": [1,2,],}` → a=1,
  b=[1,2]); `slashesInsideStringsKept` (`{"u":"http://x//y"}`); `nonObjectRootThrows`; `codexMcpTables` (fixture:
  `[mcp_servers.docs]\ncommand = "npx"\nargs = ["-y", "docs-mcp"]\n[mcp_servers.docs.env]\nTOKEN_NAME = "x"\n[mcp_servers.web]\nurl = "https://e.example/mcp"\nbearer_token_env_var = "WEB_TOKEN"\nenabled = false`
  → `mcp_servers.docs.command == "npx"`, `args == ["-y","docs-mcp"]`, `env.TOKEN_NAME == "x"`, `web.enabled == false`);
  `inlineTablesAndEscapes` (`h = { "X-Key" = "a\"b" }`); `arrayOfTablesThrowsUnsupported`; `garbageThrowsNotCrashes`
  (100 random byte strings, none crash).
- [ ] **Step 2: Run** `swift test --filter "LenientJSONTests|MiniTOMLTests"` — FAIL (types missing).
- [ ] **Step 3: Implement** both readers. Hand-written scanner; no regex over the whole file.
- [ ] **Step 4: Run** the same filter — PASS.
- [ ] **Step 5: Commit** `Found MCP: lenient JSON and TOML subset readers`.

---

### Task 2: Found-server model, merge and storage

**Files:**
- Create: `Sources/BismuthCore/MCP/Found/MCPFoundTypes.swift`, `Sources/BismuthCore/MCP/Found/MCPFoundMerge.swift`
- Modify: `Sources/BismuthCore/MCP/MCPConfig.swift` (`MCPSettings`: new fields, coding keys)
- Test: `Tests/BismuthCoreTests/MCP/MCPFoundMergeTests.swift`, `Tests/BismuthCoreTests/MCP/MCPStoreTests.swift` (add)

**Interfaces (Produces):**
```swift
public enum MCPFoundApp: String, Codable, CaseIterable, Sendable {
    case claudeCode, claudeDesktop, cursor, lmStudio, vsCode, vsCodeInsiders, codex, openCode, windsurf, devin, gemini, zed
    public var displayName: String   // "Claude Code", "Claude Desktop", "Cursor", "LM Studio", "VS Code",
                                     // "VS Code Insiders", "Codex", "OpenCode", "Windsurf", "Devin", "Gemini CLI", "Zed"
}
public enum MCPFoundScope: Codable, Hashable, Sendable { case user, project(String) }   // project = absolute path
public struct MCPFoundKey: Codable, Hashable, Sendable { public var app: MCPFoundApp; public var scope: MCPFoundScope; public var sourceName: String }
/// As read. Values are `.plain`, holding canonical references (`${NAME}`, `${NAME:-default}`, see Task 4) unexpanded.
public struct MCPFoundCandidate: Sendable, Equatable { public var key: MCPFoundKey; public var transport: MCPTransport
    public var file: String; public var problem: String? }
/// Bismuth's own record of a found server; never holds a command, URL, argument or value.
public struct MCPFoundEntry: Codable, Sendable, Equatable, Identifiable { public var id: UUID; public var key: MCPFoundKey
    public var name: String; public var enabled = false; public var announced = false; public var outsideContent = true
    public var sandbox = MCPSandbox(); public var timeoutSeconds = 120; public var disabledTools: Set<String> = []
    public var safeTools: Set<String> = [] }
public struct MCPFoundServer: Sendable, Equatable, Identifiable { public var id: UUID; public var name: String
    public var key: MCPFoundKey            // the one it follows
    public var sources: [MCPFoundKey]      // every app it is set up in, followed first
    public var transport: MCPTransport; public var problem: String? }
public enum MCPFoundMerge {
    /// Groups candidates (same normalized name + same connection fingerprint = one server; followed = first in
    /// `MCPFoundApp.allCases` order, user scope before project scope), hides any whose name + fingerprint equal an own
    /// server, matches each to an entry by any of its keys (keeping that entry's id and name), and creates entries
    /// (fresh UUID, `normalizedName` unique against own names and every entry name, enabled false, announced false)
    /// for new ones. Entries never matched are kept unchanged.
    public static func merge(_ candidates: [MCPFoundCandidate], own: [MCPServerConfig], entries: [MCPFoundEntry])
        -> (servers: [MCPFoundServer], entries: [MCPFoundEntry])
}
extension MCPSettings {
    public var found: [MCPFoundEntry]            // coding key "found", default []
    public var findInOtherApps: Bool             // coding key "findInOtherApps", default true
    /// Own servers plus one `MCPServerConfig` per found server (id/name/settings from its entry, transport from
    /// `resolved[id]`), enabled only when the entry is enabled, `findInOtherApps` is on, there is no problem and a
    /// resolved transport exists. Never saved.
    public func effective(found: [MCPFoundServer], resolved: [UUID: MCPTransport]) -> MCPSettings
}
```
Connection fingerprint: transport kind + command + arguments + sorted env keys, or URL + sorted header names.

- [ ] **Step 1: Write failing tests** in `MCPFoundMergeTests`: `sameServerInFiveAppsIsOne` (browse in claudeCode,
  claudeDesktop, cursor, vsCode, openCode → one server, key.app == .claudeCode, sources.count == 5);
  `sameNameDifferentConnectionGetsSuffix` (github http in claudeCode, github stdio in codex → names "github",
  "github-2"); `matchingOwnServerIsHidden`; `ownNameDifferentConnectionGetsSuffix`; `newEntriesAreOffAndUnannounced`;
  `sharedServerSurvivesRemovalFromFollowedApp` (merge twice, second time without the claudeCode candidate → same id,
  same name, key.app == .claudeDesktop); `assignedNameIsStable` (entry "sketch" exists; merge again with an own server
  named "sketch-2" and with the candidate's connection changed → found still "sketch", same id; and
  `MCPSettings.takenNames` contains "sketch", so a new own server picks "sketch-2" or later); `unmatchedEntriesKept`;
  `effectiveEnablesOnlyResolvedEnabledEntries`; `effectiveOffWhenFindInOtherAppsOff`.
  In `MCPStoreTests`: `oldFileWithoutFoundDecodes`; `foundEntriesRoundTrip`; `foundEntryEncodesNoConnection` (encode
  settings whose found entry's server had env value "s3cr3t" → encoded JSON contains no "s3cr3t", no "command", no
  "url").
- [ ] **Step 2: Run** `swift test --filter "MCPFoundMergeTests|MCPStoreTests"` — FAIL.
- [ ] **Step 3: Implement** types, merge and `effective`. The own-server editor must also treat found entry names as
  taken (add `MCPSettings.takenNames: Set<String>` = own names ∪ found entry names; use it where the editor and Paste
  JSON pick names today).
- [ ] **Step 4: Run** the filter, then `swift test --filter MCP` — PASS.
- [ ] **Step 5: Commit** `Found MCP: model, merge and storage`.

---

### Task 3: Source adapters (what is found)

**Files:**
- Create: `Sources/BismuthCore/MCP/Found/MCPDiscovery.swift` (entry point, files list, last-good),
  `Sources/BismuthCore/MCP/Found/MCPFoundSources.swift` (per-app adapters; split per app if past ~400 lines),
  `Sources/BismuthCore/MCP/Found/MCPFoundRules.swift` (skip rules)
- Test: `Tests/BismuthCoreTests/MCP/MCPDiscoveryTests.swift`, `Tests/BismuthCoreTests/MCP/MCPFoundRulesTests.swift`

**Interfaces:**
- Consumes: `LenientJSON.object`, `MiniTOML.parse` (Task 1); `MCPFoundCandidate`, `MCPFoundKey`, `MCPFoundApp`,
  `MCPFoundScope` (Task 2); `MCPVariables.canonicalize(_:app:home:)` (Task 4 — until merged, adapters call a local
  stub with the same signature that returns its input; the merge of Task 4 replaces it).
- Produces:
```swift
public struct MCPDiscoveryReading: Sendable, Equatable {
    public var candidates: [MCPFoundCandidate]
    public var unreadable: Set<String>   // files that exist but failed to parse
    public var watched: [URL]            // every file read or looked for, plus their folders
}
public enum MCPDiscovery {
    /// Reads every source under `home`. For a file in `unreadable`, carries `previous`'s candidates from that file.
    public static func read(home: URL, previous: MCPDiscoveryReading?) -> MCPDiscoveryReading
}
```
Paths, keys and shapes: the spec's Sources table and the formats doc. Claude Code project files are read only for
projects listed in `~/.claude.json`.

- [ ] **Step 1: Write failing tests** (each builds a temp home with fixture files):
  `claudeUserAndProjectServers` (top-level + `projects["<tmp>/p"].mcpServers.sketch` http localhost → both found,
  sketch scope `.project`); `projectServerRunningFromProjectIsSkipped` (command `<tmp>/p/bin/tool`, and command
  `node` with arg `./server.js` → skipped); `unapprovedProjectMcpJsonSkipped`; `approvedInLocalSettingsFound`
  (`<p>/.claude/settings.local.json` `enabledMcpjsonServers: ["x"]`); `committedApprovalIgnored`
  (`<p>/.claude/settings.json` with `enableAllProjectMcpServers: true` only → skipped); `protectedProjectFolderNotRead`
  (project under `<home>/Documents/p` with `.mcp.json` → not read; assert its path not in `watched`);
  `disabledEntriesSkipped` (Zed `enabled:false`, OpenCode `disabled:true`, legacy OpenCode `enabled:false`, Gemini
  `mcp.excluded`); `zedExtensionSkipped`; `appBundleProgramSkipped` (`/Applications/X.app/Contents/Resources/bin/t`);
  `claudeDbMemorySkipped` (`node` + `/opt/homebrew/lib/node_modules/claude-db/dist/mcp/server.js`);
  `sseAndWsSkipped`; `openCodeArrayCommand` (`command: ["npx","-y","pkg"]` → command "npx", args ["-y","pkg"]);
  `zedBothCommandShapes`; `geminiHttpUrlVsUrl` (`httpUrl` found as http, `url` skipped as SSE);
  `vsCodeServersKey`; `codexToml`; `unreadableFileKeepsLastGoodReading` (read, corrupt file, read with previous →
  same candidates, file in `unreadable`); `missingFilesAreFine`; `largeClaudeFileReadsQuickly` (5 MB, 500 projects,
  < 1 s).
  `MCPFoundRulesTests`: unit tests for `isInsideProject(command:arguments:workingDirectory:project:)`,
  `isAppBundleProgram(_:)`, `isKnownAppBound(command:arguments:)`, `isProtectedLocation(_:home:)` (Desktop, Documents,
  Downloads, `Library/Mobile Documents`, `/Volumes/…`).
- [ ] **Step 2: Run** `swift test --filter "MCPDiscoveryTests|MCPFoundRulesTests"` — FAIL.
- [ ] **Step 3: Implement.** Removable/network volume check: path under `/Volumes/` or `URLResourceValues`
  `volumeIsRemovable`/`volumeIsLocal == false` — but never call resource values on a protected path (a path check
  first). Read each file once per pass; never follow into plugin folders.
- [ ] **Step 4: Run** the filter, then `swift test --filter MCP` — PASS.
- [ ] **Step 5: Commit** `Found MCP: read other apps' setups`.

---

### Task 4: Variables and the shell environment

**Files:**
- Create: `Sources/BismuthCore/MCP/Found/MCPVariables.swift`, `Sources/BismuthCore/MCP/Found/ShellEnvironment.swift`
- Test: `Tests/BismuthCoreTests/MCP/MCPVariablesTests.swift`, `Tests/BismuthCoreTests/MCP/ShellEnvironmentTests.swift`

**Interfaces (Produces):**
```swift
public enum MCPVariables {
    /// App syntax → canonical. Env references become `${NAME}` / `${NAME:-default}`; `${userHome}` becomes `home.path`;
    /// a reference that can't be filled (VS Code `${input:…}`, Cursor `${workspaceFolder…}`) sets the problem
    /// "Needs a value <App> asks for when it starts" (input) or "Needs a value only <App> knows" (workspace).
    /// Codex: `env_vars` names → env `NAME: "${NAME}"`; `bearer_token_env_var` → header
    /// `Authorization: "Bearer ${NAME}"`; `env_http_headers` → header `H: "${NAME}"`. Gemini `$NAME` → `${NAME}`.
    /// OpenCode `{env:NAME}` → `${NAME}`; `{file:…}` → problem "Needs a value only OpenCode knows".
    public static func canonicalize(_ candidate: MCPFoundCandidate, app: MCPFoundApp, home: URL) -> MCPFoundCandidate
    public static func names(in transport: MCPTransport) -> Set<String>
    /// Fills canonical references. An unset name without default → `.failure("Needs \(name) set in your shell")`.
    public static func expand(_ transport: MCPTransport, environment: [String: String]) -> Result<MCPTransport, MCPFoundProblem>
}
public struct MCPFoundProblem: Error, Equatable, Sendable { public var message: String }
public actor ShellEnvironment {
    public init(shell: String = "/bin/zsh", timeout: Duration = .seconds(5))
    /// Values of `names` from `zsh -l -i -c`, read once per name per run; unset or timed out → absent. Never logged.
    public func values(_ names: Set<String>) async -> [String: String]
}
```
Task 4 also replaces Task 3's local `canonicalize` stub when both are merged (the merging controller does it).

- [ ] **Step 1: Write failing tests**: `claudeStyleUnchanged`, `codexBearerBecomesHeader`, `geminiDollarName`,
  `openCodeEnvBrace`, `vsCodeInputIsProblem`, `cursorWorkspaceIsProblem`, `userHomeFilled`, `expandFillsAndDefaults`
  (`${A}`, `${B:-x}` with env A=1 → "1", "x"), `unsetWithoutDefaultFails`, `literalDollarTextKept` ("$5 off" stays);
  `ShellEnvironmentTests`: with a fake shell script in a temp dir (prints `NAME=value` lines for the asked names):
  `readsOnlyAskedNames`, `timeoutGivesEmpty` (fake shell sleeps 10 s, timeout 0.5 s), `cachesPerName` (second call
  doesn't spawn: the script appends to a counter file).
- [ ] **Step 2: Run** `swift test --filter "MCPVariablesTests|ShellEnvironmentTests"` — FAIL.
- [ ] **Step 3: Implement.** The shell prints only the asked names, each as `printf '%s\0%s\0' NAME "${NAME-}"`
  with names validated as `[A-Za-z_][A-Za-z0-9_]*` before use; kill the process on timeout; stdin from /dev/null.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `Found MCP: fill variables from the shell`.

---

### Task 5: Discovery in AppModel

**Files:**
- Create: `Sources/BismuthKit/MCP/FoundServers.swift` (`@Observable` model: reading, watching, last good, resolve)
- Modify: `Sources/BismuthKit/App/AppModel.swift` (own it, feed the manager the effective settings)
- Test: `Tests/BismuthKitTests/FoundServersTests.swift`

**Interfaces:**
- Consumes: Tasks 2–4.
- Produces (on `AppModel`):
```swift
public private(set) var foundServers: [MCPFoundServer]     // shown in Settings; empty when findInOtherApps is off
public func setFoundEnabled(_ id: UUID, _ on: Bool)         // via updateMCP on the entry
public func updateFoundEntry(_ id: UUID, _ change: @escaping (inout MCPFoundEntry) -> Void)
public func makeOwnCopy(ofFound id: UUID) throws -> UUID    // own server via MCPImport-style secret split; keys → secretStore
public func refreshFoundServers() async                     // one reading now (tests, Settings onAppear)
/// Called with entries not yet announced after each reading while MCP and findInOtherApps are on; marks them announced.
@ObservationIgnored public var announceFound: (([MCPFoundServer]) -> Void)?
```
- The manager always gets `mcpSettings.effective(found:resolved:)`; `mcpStore` only ever saves `mcpSettings`. Replace
  every `mcp.apply`/`mcp.load` call site accordingly (grep `mcp.apply`, `mcp.load`, `currentSettings`).
- Readings run with `Task.detached`; file watching with one `DispatchSource` per watched folder (debounce 500 ms) —
  builder may choose FSEvents instead; test hook `foundReadDelay`.
- Resolve: for enabled found servers only, `ShellEnvironment.values(MCPVariables.names(...))` then `expand`; a failure
  becomes the server's `problem`.

- [ ] **Step 1: Write failing tests** (AppModel with temp data dir and temp `toolHome`, `MemorySecretStore`):
  `foundServersListedOff`; `enablingHandsManagerTheServer` (`mcp.currentSettings.servers` contains it, enabled);
  `editInSourceRestartsWithNewConnection` (change fixture args → manager config args updated);
  `removedFromSourceLeavesManager`; `halfWrittenSourceDoesNotStopAnEnabledServer`;
  `findInOtherAppsOffClearsList`; `savedFileHasNoFoundConnection` (after enabling, `mcp.json` on disk has no command
  or value text); `announceCalledOnceForNewServers` (two readings → one call); `noAnnounceWhileMCPOff`;
  `makeOwnCopyCreatesOwnServerWithSecretsInStore`.
- [ ] **Step 2: Run** `swift test --filter FoundServersTests` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter, then `swift test --filter "MCP|AppModel|ComposerKeystrokeCost"` — PASS.
- [ ] **Step 5: Commit** `Found MCP: discovery in the app`.

---

### Task 6: Notifications

**Files:**
- Create: `Sources/BismuthKit/MCP/FoundServerNotifier.swift`
- Modify: `Sources/Bismuth/main.swift` (create the notifier when allowed, set `model.announceFound`, open Settings › MCP),
  `Sources/BismuthKit/Settings/SettingsWindow.swift` and `AppModel` (`public var requestedSettingsTab: SettingsTab?`,
  read and cleared by the window when it opens or is fronted; `SettingsTab` becomes public)
- Test: `Tests/BismuthKitTests/FoundServerNotifierTests.swift`

**Interfaces (Produces):**
```swift
public enum FoundNotifyPolicy { public static func canNotify(bundleURL: URL, environment: [String: String]) -> Bool } // .app, not XCTest
public struct FoundAnnouncement: Equatable, Sendable { public var title: String; public var body: String
    public var actions: [String]; public var serverID: UUID? }   // serverID nil for a batch
public enum FoundAnnouncementText { public static func make(_ servers: [MCPFoundServer]) -> FoundAnnouncement }
public protocol NotificationPosting: AnyObject { func requestAuthorization() async -> Bool; func post(_ a: FoundAnnouncement) }
public final class FoundServerNotifier { public init(poster: NotificationPosting, onEnable: @escaping (UUID) -> Void,
    onOpenSettings: @escaping () -> Void); public func announce(_ servers: [MCPFoundServer]) async
    public func handle(actionIdentifier: String, userInfo: [AnyHashable: Any]) }
```
Program in the body is the command's last path component; host is the URL's host. Category ids
`bismuth.found.single` (actions `bismuth.found.enable`, `bismuth.found.later`) and `bismuth.found.batch`
(`bismuth.found.review`); the default action (clicking the body) opens Settings › MCP. Authorization is requested on
the first `announce`, never at launch. The real poster wraps `UNUserNotificationCenter` and is its delegate (show
while frontmost too).

- [ ] **Step 1: Write failing tests** with a fake poster: `singleTextLocal` ("comfy-mcp runs comfy-mcp on this Mac"),
  `singleTextRemote` ("github connects to api.githubcopilot.com"), `batchText` ("Found 6 MCP servers", ["Review"]),
  `authorizationAskedOnFirstAnnounceOnly`, `deniedPostsNothing`, `enableActionCallsOnEnable`,
  `laterActionDoesNothing`, `bodyClickOpensSettings`, `policyRefusesXCTestAndNonApp`,
  `enableFromNotificationWithNoWindow` (AppModel with no window: `onEnable` → entry enabled, manager has it enabled,
  `mcp.isRunning(id) == false`).
- [ ] **Step 2: Run** `swift test --filter FoundServerNotifierTests` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — PASS; then `swift build` of the app target.
- [ ] **Step 5: Commit** `Found MCP: macOS notifications`.

---

### Task 7: Settings › MCP

**Files:**
- Modify: `Sources/BismuthKit/Settings/MCPSettingsView.swift`, `Sources/BismuthKit/Settings/MCPServerEditor.swift`
- Delete: `Sources/BismuthKit/Settings/MCPImportSheet.swift` (and the `.importer` sheet case, `settings.mcp.import`)
- Keep: `MCPImport.parse` (Paste JSON) and its use by `makeOwnCopy`; remove `MCPImportSource`/`available`/`load` only
  if nothing else uses them, with their tests.
- Test: `Tests/BismuthKitTests/MCPSettingsViewTests.swift` (add)

**Interfaces:**
- Consumes: `AppModel.foundServers`, `setFoundEnabled`, `updateFoundEntry`, `makeOwnCopy(ofFound:)`,
  `refreshFoundServers()`, `mcpSettings.findInOtherApps` (via `updateMCP`).
- Accessibility ids: `settings.mcp.findInOtherApps`, `settings.mcp.found` (section), `settings.mcp.found.<name>`
  (row switch), `settings.mcp.found.<name>.details`, `settings.mcp.found.copy`.
- The editor opens a found server in a found mode: connection fields shown read-only with the "Set up in <App>…" line
  (and "Also set up in …" listing the other sources' display names when there are several), the Bismuth-only fields
  (outside content, sandbox, timeout, tools, rules) editable and saved through `updateFoundEntry`, and "Make a copy".

- [ ] **Step 1: Write failing tests**: `foundSectionListsByNameOnly` (row text "sketch", no "Claude Code" in the row);
  `toggleEnablesFound`; `detailsShowSourceLine` ("Set up in Claude Code. Change its command or keys there.");
  `connectionReadOnlyInFoundMode`; `sandboxEditSavedToEntry`; `makeCopyAddsOwnServer`; `importButtonGone`;
  `findSwitchOffHidesSection`.
- [ ] **Step 2: Run** `swift test --filter MCPSettingsViewTests` — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter and `swift test --filter "MCP|Settings|ComposerKeystrokeCost"` — PASS.
- [ ] **Step 5: Commit** `Found MCP: Settings › MCP shows found servers`.

---

### Finish

- [ ] Full `swift test -j 4` on `feat/found-mcp` (known environment failures listed in the dispatch don't block).
- [ ] Whole-branch review on the most capable model.
- [ ] Hands-on check on the real Mac (bundled app, real home, read-only): the found list matches the spec's
  expectation (comfy-mcp, github, kicad, kicad-buddy, browse, sketch found; memory, node_repl, metalcreator, plugin
  servers absent), one batch notification, Enable works, `mcp.json` holds no connection text.
- [ ] Merge to master, then follow-ups in `docs/found-mcp-followups.md`.
