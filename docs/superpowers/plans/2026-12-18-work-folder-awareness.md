# Work Folder Awareness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The live task card lists the files in the chat's work folder, and a `run_shell` result says when the command
made a file identical to one already there, so the model stops fetching and writing the same file twice.

**Architecture:** A pure scanner in BismuthCore walks `Work/<chatID>` (at most 5,000 entries, hidden ones left out) and
returns entries with size and modification time. The session keeps the newest listing (at most 40 entries, newest first).
It scans again, in a detached task, only when the listing is stale: at the start of each run, and after a step that ran
`run_shell` or an MCP tool. `TaskCardRenderer.renderLive` draws the listing as one line after "Tools in use", inside the
card's budget. That puts it in `params.taskCard`, so the prompt estimate and the compaction planner count it the way
they already count the card. Around each `run_shell` call, the tool's own detached task takes a before-scan and an
after-scan. Files that are new or changed (by size and modification time) and share a size with another file are
compared by SHA-256 (only files up to 256 MB), and a fact note is put in front of the result, the way `RepeatRead` does.

**Tech Stack:** Swift 6, Swift Testing, Foundation (`FileManager` enumerator), CryptoKit (`SHA256`).

**Spec:** `docs/superpowers/specs/2026-12-18-work-folder-awareness-design.md` (approved 2026-12-18).

## Global Constraints

- No-steering rule (`CLAUDE.md`): both texts are facts about files. Add exactly two kinds of frame to
  `Tests/BismuthKitTests/NoContentSteeringTests.swift`, with a source and a reason each, and nothing else:
  - card (whole line): `Files in your work folder: {text}`
  - tool result: `[Bismuth: {text} is identical to {text}.]\n` and `(+{N} more identical files)\n`
  Never add an instruction ("don't download again", "use the existing file").
- Copy, verbatim: `Files in your work folder:`, entries `name (size)`, folders end with `/`, `(+N more)`,
  `[Bismuth: logo-2.png is identical to logo.png.]`, `(+N more identical files)`.
- Limits: listing at most `40` entries; walk at most `5_000` entries, then stop; hash only files of at most
  `256 * 1024 * 1024` bytes; at most `5` duplicate lines.
- No file-system work on the main actor: every scan and hash runs in a detached task. The card render reads only the
  cached listing.
- Nothing leaves the Mac; the scanner never follows a symlink and never writes or creates anything.
- Tests never touch the real engine, the home folder, the Keychain or zsh. Use the fake engine (`AppFixture`), temp dirs,
  `MemorySecretStore` and `ScriptedPtySpawner` as existing tests do. A test-only tool *named* `run_shell` writes files
  into `context.workDirectory`, and no real shell runs.
- Builds and tests go through the lock, with at least 6 GB free: `lockf -k <shared build lock> swift test -j 4 --filter <X>`.
- Worktrees: `~/Developer/worktrees/bismuth/workfolder-<n>`. Feature branch `feat/workfolder` from master at the commit
  that adds this plan.
- No bare `git stash`. Never commit `.superpowers/`. This feature has no UI, but any MetalUI gap goes to the MetalUI
  session and is not worked around.
- Commit trailers: the session's standard co-author trailers.
- `ToolTurn.swift` and `ChatSession.swift` were just reshaped for queued messages and steering. Keep that shape: add
  to `run(_:_:_:settings:turn:app:)` and `runStep`, and restructure neither.

## Rulings made while planning

- **R1 Size format.** The app has no general byte formatter (only `ModelSettingsView.gigabytes`, which is GB-only and in
  BismuthKit). Add `ByteSize.text(_:)` to BismuthCore. It counts in 1024s and needs no locale: `512 B`, `1.5 KB`,
  `3.3 MB`, `5.0 GB`. `gigabytes` stays as it is.
- **R2 Line shape.** One line: `Files in your work folder: ` + entries joined with `, ` + ` (+N more)` when some are not
  shown. A file is `path (size)`. A folder is `path/` with no size. A symlink is its path with no size, and it is never
  followed or hashed. Control characters in names (newline included) become `?`, so the line stays one line.
- **R3 Budget.** The line is part of the live card's budget (`TaskCard.budgetTokens`). Over budget, the existing stages
  run first (done items collapse, decisions go, facts go). After that, the shown entries go 40 → 20 → 10 → 5 → 0, and
  `(+N more)` counts the rest. The goal, open plan items, now and next are still never cut.
- **R4 When the list is sent.** Only on steps that offer tools. A chat with tools switched off gets no line. The
  compaction summary request's card (`summaryInput`) leaves the line out: the line rides on the live card after the
  compaction anyway.
- **R5 Folder over the limit.** The walk stops at 5,000 visited entries. The listing is the newest of what was walked,
  and `(+N more)` counts the walked entries that are not shown (it can undercount). No new wording is added for this.
- **R6 Note placement and scope.** The note goes in front of the result, one line per duplicate, each ending `\n`, as
  the repeat-read note does. Only `run_shell` gets a note. MCP tools only mark the listing stale. Empty files and
  hidden files are never compared.
- **R7 Which file is the original.** Within a set of identical files, the original is an unchanged file (first by path).
  When every file in the set is new or changed, it is the one with the oldest modification time, then first by path.
  Every other new or changed file in the set gets a line, in path order.
- **R8 The card panel is unchanged.** The list is sent to the model only. The window's card panel, the phone and the
  terminal show nothing new.

## Review Focus

1. A file name with a newline, a tab or other control characters, or text that reads like an instruction. Expected: the
   name is shown with `?` for each control character, the card line stays one line, and `NoContentSteeringTests` stays
   clean. *Test in Task 1 and Task 5.*
2. A work folder with tens of thousands of entries (a cloned repo, `node_modules`). Expected: the walk stops at 5,000,
   the step is not held up noticeably, and the listing still shows. *Test in Task 1.*
3. Stop pressed during a long `run_shell`, or while a large same-size file is being hashed. Expected: the reply stops
   at once, no note, no crash. *Test in Task 3 (a cancelled compare gives no note) and Task 5.*
4. One command makes two identical new files (`curl -o a.png …; cp a.png b.png`). Expected: exactly one line, naming
   the older file as the original, the same on every run. *Test in Task 3.*
5. The work folder was never created (no shell yet), or was deleted between steps. Expected: no line, no folder made,
   no error. *Test in Task 1 and Task 4.*

---

### Task 1: Folder scan, listing and byte size

**Files:**
- Create: `Sources/BismuthCore/Tools/WorkFolderScan.swift`, `Sources/BismuthCore/Support/ByteSize.swift`
- Test: `Tests/BismuthCoreTests/Tools/WorkFolderScanTests.swift`

**Interfaces — Produces:**
```swift
public enum ByteSize { public static func text(_ bytes: Int) -> String }   // R1

public struct FolderEntry: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case file, folder, link }
    public var path: String          // relative to the work folder, "/"-separated; a folder's ends with "/"
    public var kind: Kind
    public var size: Int             // bytes; 0 for folders and links
    public var modified: Date
    public var displayPath: String   // path with each control character as "?"
}
public struct FolderScan: Sendable, Equatable {
    public static let walkLimit = 5_000
    public var entries: [FolderEntry]   // walk order; hidden entries and everything under them left out
    public var walked: Int              // entries visited, hidden ones included
    public var complete: Bool           // false when the walk stopped at the limit
    public static func scan(_ folder: URL, limit: Int = walkLimit) -> FolderScan   // synchronous; callers detach
    public func listing(limit: Int = FolderListing.entryLimit) -> FolderListing?   // nil when entries is empty
}
public struct FolderListing: Sendable, Equatable {
    public static let entryLimit = 40
    public var entries: [FolderEntry]   // newest first (ties by path), at most entryLimit
    public var total: Int               // entries the scan found (FolderScan.entries.count)
}
```
Walk with `FileManager.enumerator(at:includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
.contentModificationDateKey], options: [])`. Do not follow links, and filter on the name's leading `.` yourself,
calling `skipDescendants()` on hidden folders. Do not use `.skipsHiddenFiles`: it also hides files flagged hidden, and
the spec says names starting with `.`. A missing folder gives an empty, complete scan.

- [ ] **Step 1: Write failing tests:**
  - `byteSizeText`: `0→"0 B"`, `1023→"1023 B"`, `1536→"1.5 KB"`, `3_500_000→"3.3 MB"`, `5 << 30→"5.0 GB"`.
  - `scanListsFilesAndFoldersRelative`: paths include `"a.txt"`, `"data/"`, `"data/input.csv"`; `a.txt` size 12.
  - `hiddenEntriesAndTheirContentsAreLeftOut`: `.env` and `.git/config` absent; `walked` counts `.git` itself.
  - **Review Focus 5:** `missingFolderGivesEmptyScanAndCreatesNothing`: entries empty, `complete`, the folder still
    does not exist, `listing() == nil`.
  - **Review Focus 2:** `walkStopsAtLimit`: 30 files with `limit: 10` gives `walked == 10`, `!complete`, and
    `entries.count == 10`. Also `walkOf5000EntriesIsQuick`: 6,000 empty files with the default limit gives
    `walked == 5_000` in under 2 s (generous; it guards against a walk with no cap).
  - `symlinksAreListedButNotFollowed`: `link` → a folder outside holding `x.txt` gives an entry `link` of `.link`
    with size 0, and no `link/x.txt`.
  - `listingIsNewestFirstCappedAt40`: 45 files with set modification dates give `entries.count == 40`, the first is
    the newest, `total == 45`.
  - **Review Focus 1:** `displayPathReplacesControlCharacters`: `"a\nb\tc.txt"` gives `"a?b?c.txt"`.
- [ ] **Step 2: Run** `--filter WorkFolderScanTests`. Expected: FAIL to compile.
- [ ] **Step 3: Implement** the types above.
- [ ] **Step 4: Run** `--filter WorkFolderScanTests`. Expected: PASS. Remove the temp folders in each test.
- [ ] **Step 5: Commit** `Work folder: scan, listing and byte size`.

### Task 2: The files line on the live card

**Files:**
- Modify: `Sources/BismuthCore/TaskCard/TaskCardRenderer.swift` (`renderLive`, `liveLines`)
- Modify: `Tests/BismuthKitTests/NoContentSteeringTests.swift` (card frame and helper check)
- Test: `Tests/BismuthCoreTests/TaskCard/TaskCardRendererTests.swift`

**Interfaces — Consumes:** Task 1 (`FolderListing`, `FolderEntry.displayPath`, `ByteSize.text`). **Produces:**
```swift
public static func renderLive(_ card: TaskCard, contextLength: Int, toolCallsThisRun: Int = 0,
                              recent: [TaskFact] = [], toolsInUse: [String] = [],
                              files: FolderListing? = nil) -> String?
static let filesHeading = "Files in your work folder:"
static func filesLine(_ listing: FolderListing, show: Int) -> String   // R2
```
- `renderLive` returns nil only when the card, the facts, `toolsInUse` and `files` are all empty. A listing alone
  makes a card: the opening, the line, the closing. The final over-budget fallback keeps the line with 0 entries
  shown.
- The line goes right after the "Tools in use" line and before the closing. Budget stages follow R3. Existing callers
  and benches compile unchanged, because the new parameter has a default.
- Allowlist: add `card("files in work folder", "Files in your work folder: {text}")` to `NoSteeringAllowlist.taskCard`.
  In `helperTextsFromTheProductMatchTheAllowlist`, audit a `GenerateParams` whose `taskCard` is `renderLive(TaskCard(),
  contextLength: 8_192, files:)`, with a listing that holds a file, a folder and a name with a newline.

- [ ] **Step 1: Write failing tests:**
  - `filesLineAfterToolsInUse`: a card with a goal, `toolsInUse: ["fake_search"]`, and a listing of `a.txt` (12 B) and
    `data/`. The last three lines are `"Tools in use: fake_search"`, `"Files in your work folder: a.txt (12 B), data/"`
    and `"[End of task card]"`.
  - `filesLineCountsTheRest`: `total` 45 with 40 shown; the line ends with `" (+5 more)"`.
  - `filesAloneMakeACard`: `TaskCard()` plus a listing gives exactly three lines.
  - `noListingIsTodaysCard`: for the cards in `sectionsInOrderWithPlanMarks`, `files: nil` gives the same output as
    the call without the parameter.
  - `overBudgetFilesShrinkAfterFacts`: `contextLength: 2_000`, a goal, three facts, and a listing of 40 entries named
    `report-NN.csv`. The output has `utf8.count <= TaskCard.budgetTokens(contextLength: 2_000) * 4`, keeps the goal,
    has no `"Done so far"`, shows fewer than 40 entries, and ends the line with `(+N more)` where N is 40 minus the
    shown count.
  - Kit: `helperTextsFromTheProductMatchTheAllowlist` (extended as above) stays clean.
- [ ] **Step 2: Run** `--filter TaskCardRendererTests`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "TaskCardRendererTests|NoContentSteeringTests|TaskCardTurnTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Work folder: files line on the live card`.

### Task 3: Duplicate detection and the note

**Files:**
- Create: `Sources/BismuthCore/Tools/DuplicateFiles.swift`
- Modify: `Tests/BismuthKitTests/NoContentSteeringTests.swift` (tool-result frames and helper check)
- Test: `Tests/BismuthCoreTests/Tools/DuplicateFilesTests.swift`

**Interfaces — Consumes:** Task 1 (`FolderScan`, `FolderEntry`). **Produces:**
```swift
public enum DuplicateFiles {
    public static let hashLimit = 256 * 1024 * 1024
    public static let lineLimit = 5
    public static func line(copy: String, original: String) -> String   // "[Bismuth: \(copy) is identical to \(original).]"
    public static func moreLine(_ count: Int) -> String                  // "(+\(count) more identical files)"
    /// New or changed files (absent from `before`, or a different size or modification date) that match another file of
    /// `after` byte for byte. Only `.file` entries of size > 0 and ≤ hashLimit; sizes must match before any hashing.
    /// Returns [] as soon as the task is cancelled.
    public static func pairs(before: FolderScan, after: FolderScan, folder: URL,
                             hashLimit: Int = hashLimit) -> [(copy: String, original: String)]
    /// The lines for `pairs`, each ending "\n": at most lineLimit, then moreLine for the rest. "" when there are none.
    public static func note(before: FolderScan, after: FolderScan, folder: URL) -> String
}
```
Hash with `CryptoKit.SHA256`, streaming 1 MB reads through `FileHandle`, and check `Task.isCancelled` between reads.
Cache each digest by path for the call. Pick the original by R7. Copy and original names are `displayPath`.

- Allowlist: add the two frames from Global Constraints to `NoSteeringAllowlist.toolResult` (source
  `BismuthCore/Tools/DuplicateFiles.swift`). In the helper check, audit a tool message whose content is
  `DuplicateFiles.line(copy: "logo-2.png", original: "logo.png") + "\n" + DuplicateFiles.moreLine(2) + "\n" + "body"`.

- [ ] **Step 1: Write failing tests** (temp folders; build the scans with `FolderScan.scan`):
  - `copyOfExistingFileIsNamed`: `logo.png` before; after, `logo-2.png` with the same bytes. Expected:
    `note == "[Bismuth: logo-2.png is identical to logo.png.]\n"`.
  - `sameSizeDifferentBytesIsNoMatch`.
  - `changedFileThatBecameACopyIsNamed`: `b.txt` rewritten with `a.txt`'s bytes; the pair is `(b.txt, a.txt)`.
  - `unchangedDuplicatesAreNotReported`: two identical files present before and after, untouched; note `""`.
  - **Review Focus 4:** `twoNewIdenticalFilesNameTheOlder`: `b.png` (older date) and `a.png`, both new. Expected:
    exactly one pair `(a.png, b.png)`, and the same result over 5 repeated calls.
  - `emptyFilesAreNeverCompared`.
  - `filesOverTheHashLimitAreSkipped`: `hashLimit: 8` and two identical 16-byte files give no pairs.
  - `subfolderPathsAreRelative`: `data/x.csv` copied to `data/y.csv` gives the line `"[Bismuth: data/y.csv is identical to data/x.csv.]"`.
  - `noteCapsAtFiveLines`: 7 copies give 5 lines, then `"(+2 more identical files)\n"`.
  - **Review Focus 3:** `cancelledCompareGivesNoNote`: run `pairs` inside a `Task` cancelled before it starts; result `[]`.
  - Kit: `helperTextsFromTheProductMatchTheAllowlist` (extended) stays clean.
- [ ] **Step 2: Run** `--filter DuplicateFilesTests`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "DuplicateFilesTests|NoContentSteeringTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Work folder: duplicate-file note`.

### Task 4: The session keeps the listing and sends it

**Files:**
- Modify: `Sources/BismuthKit/App/ChatSession.swift` (state, `startRun`, `runStep`, `liveCardText`),
  `Sources/BismuthKit/Tools/ToolTurn.swift` (`run`: the shared work-folder URL, marking the listing stale)
- Test: `Tests/BismuthKitTests/WorkFolderTurnTests.swift` (create)

**Interfaces — Consumes:** Task 1 and Task 2 (`renderLive(…, files:)`). **Produces:**
```swift
// ChatSession
@ObservationIgnored private(set) var workFolderListing: FolderListing?
@ObservationIgnored var workFolderStale = true
@ObservationIgnored private(set) var workFolderScans = 0          // how many scans ran; for tests
func workFolder(_ app: AppModel) -> URL   // BismuthPaths.workDirectory(chatID: id, environment: ["BISMUTH_DATA_DIR": app.dataDirectory.path])
func refreshWorkFolderIfStale(app: AppModel, offersTools: Bool) async
// Test helper in WorkFolderTurnTests.swift, internal so other test files can use it:
final class FolderWritingTool: BismuthTool, @unchecked Sendable {
    init(name: String, group: ToolGroup, writes: [String: Data])   // each call writes these into context.workDirectory
}
```
Behaviour:
- `startRun` sets `workFolderStale = true`. This is the spec's "when the card is rendered for a new prompt"; it also
  catches files the user added in Finder.
- In `runStep`, right before `var params = await generateParams(...)`, call
  `await refreshWorkFolderIfStale(app: app, offersTools: !sent.isEmpty)`. With no tools, set the listing to nil and
  leave it stale (R4). When stale, scan with `Task.detached { FolderScan.scan(folder).listing() }`, store the result,
  clear the flag, and add 1 to `workFolderScans`. A step that is not stale does no file-system work.
- `liveCardText` passes `files: workFolderListing`. Nothing else changes for the estimate: `estimatePrompt` reads
  `params.taskCard` and `fixedPromptTokens` reads `liveCardText`, so the list's tokens are counted, card growth
  included.
- In `ToolTurn.run`, use `workFolder(app)` for the context. After the call settles (any outcome but cancelled), set
  `workFolderStale = true` when `call.name == "run_shell"` or `tool.spec.group == .mcp`.

- [ ] **Step 1: Write failing tests** (`AppFixture`, fake engine, tools at `.fullAccess`; file sizes chosen so the
  expected text is exact):
  - `cardListsFilesAlreadyInTheFolder`: `notes.txt` (12 bytes) written into `session.workFolder(app)` before the send;
    `params[0].taskCard` contains the line `"Files in your work folder: notes.txt (12 B)"`.
  - `listRefreshesAfterRunShell`: `FolderWritingTool(name: "run_shell", group: .shell, writes: ["out.csv": 3 bytes])`.
    Step 1's card has no `out.csv`; step 2's card line starts `"Files in your work folder: out.csv (3 B)"`.
  - `listRefreshesAfterMCPTool`: the same with `group: .mcp`.
  - `noScanOnStepsWithoutShellOrMCP`: three `read_file` stub steps give `workFolderScans == 1`.
  - **Review Focus 5:** `noLineWhenFolderMissing`: no card line, and the folder still does not exist after the reply.
    Also `folderDeletedBetweenRunsDropsTheLine`.
  - `noLineWhenNoToolsOffered`: with `tools: []`, `taskCard == nil`.
  - `estimateCountsTheList`: `fixedPromptTokens(tools: [], systemPrompt: "", contextLength: 8_192)` is larger after a
    run that listed 10 files than before it.
  - `listRidesTheStepAfterACompaction`: use the auto-compaction script of `NoContentSteeringTests` (`contextLength:
    4_096`, `summaryTokens`) with one file in the folder. The first request after the compaction block still carries
    the files line.
- [ ] **Step 2: Run** `--filter WorkFolderTurnTests`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "WorkFolderTurnTests|ToolTurnTests|TaskCardTurnTests|ChatSessionTests|CompactionTurnTests|SteerTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Work folder: the card lists the folder's files`.

### Task 5: Snapshots around run_shell and the note in the result

**Files:**
- Modify: `Sources/BismuthKit/Tools/ToolTurn.swift` (`run`: the detached tool task)
- Modify: `Tests/BismuthKitTests/NoContentSteeringTests.swift` (one scenario)
- Test: `Tests/BismuthKitTests/WorkFolderTurnTests.swift`

**Interfaces — Consumes:** Task 3 (`DuplicateFiles.note`), Task 4 (`workFolder(_:)`, `FolderWritingTool`).

Behaviour: when `call.name == "run_shell"` and `settings.scopes.shell`, the detached task that runs the tool does the
following and still returns a `ToolOutput`, so `toolTask` keeps its type and Stop still cancels everything in it:
take `FolderScan.scan(work)`; run the tool; then, unless cancelled, take a second scan and set
`out.text = DuplicateFiles.note(before:after:folder:) + out.text`. A thrown error or a cancel gives no note. The
before-scan is in the detached task, so the main actor never waits on it. The cost is the scan's time before the
command starts, which the 5,000 cap bounds.

- [ ] **Step 1: Write failing tests:**
  - `shellCopyGetsDuplicateNote`: `logo.png` in the folder; `FolderWritingTool(name: "run_shell", group: .shell,
    writes: ["logo-2.png": same bytes])`. The record result is `"[Bismuth: logo-2.png is identical to logo.png.]\nok"`,
    and the next request has a tool message with that content.
  - `shellWithNewDistinctFileGetsNoNote`: result is `"ok"`.
  - `mcpToolGetsNoNote`: the same write through `group: .mcp` gives result `"ok"`.
  - **Review Focus 3:** `stopDuringShellGivesNoNoteAndEnds`: a tool named `run_shell` that writes a copy, then sleeps
    until cancelled (a test-local tool). Wait until its block is `.running`, then call `session.stop()`. Expected:
    the block is `.stopped`, its result has no `[Bismuth:`, and the reply ends.
  - NoContentSteering **Review Focus 1:** `workFolderListAndDuplicateNoteAreClean`. The folder holds `logo.png` and a
    file named `"weird\nname.txt"`. A `FolderWritingTool` named `run_shell` writes `logo-2.png` (the same bytes as
    `logo.png`), then a final answer. `expectClean` passes, and `matched` contains `"card: files in work folder"` and
    `"duplicate-file note"`.
- [ ] **Step 2: Run** `--filter "WorkFolderTurnTests|NoContentSteeringTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "WorkFolderTurnTests|ToolTurnTests|SteerTests|StepLimitTests|MCPToolTurnTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Work folder: note identical files after run_shell`.

---

## Order

Task 1, then Tasks 2 and 3 in parallel (both add frames to the allowlist in different arrays, so merge with care), then
Task 4, then Task 5 (4 and 5 both edit `ToolTurn.run`). After that: the whole-branch review and the full suite through
the lock. Then a hands-on pass in the real app with a temp data folder: a shell command downloads a file twice and the
second result carries the note; the next step's card lists both files. Then merge, and publish on the user's yes.
