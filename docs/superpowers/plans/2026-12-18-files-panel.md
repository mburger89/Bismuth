# Files Panel Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A right-hand Files pane per chat, toggled with a title-bar button and ⌥⌘F, that lists what the chat made (its
work folder) and what it pulled in (files read, pages opened) and shows the selected item below the list, with paths in
tool steps clickable into it.

**Architecture:** Pure BismuthCore pieces build the two lists: `MadeTree` from the work-folder scanner's `FolderScan`
(with new/changed marks against the reply's first scan), `PulledIn` from the chat's saved tool blocks, and a
`FileLinkIndex` that a cheap token pass uses to link only listed paths. A per-chat `FilesModel` in `ChatUIState` holds
the lists, the selection and a small content cache; the session feeds it the scans it already takes and rebuilds the
"Pulled in" list only when `log.toolRevision` moves, so streaming never touches it. The pane is a second split pane
beside the chat island; the viewer uses MetalUI `CodeView`, the chat's Markdown blocks, `Image`, and a WebKit view
hosted through `NSViewRepresentable` with a content rule list that blocks every network load.

**Tech Stack:** Swift 6, MetalUI (`HSplitView`/`VSplitView` with an autosave store, `CodeView`, `MarkdownBlockView`,
`Image`, `Sheet`, `NSViewRepresentable`, `Text(AttributedString)` links), WebKit, UniformTypeIdentifiers, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-18-files-panel-design.md` (approved 2026-12-18).

**Depends on:** `docs/superpowers/plans/2026-12-18-work-folder-awareness.md`, which is not on master yet. Branch this
feature from master after that plan merges. This plan uses its names as they are: `FolderScan.scan(_:limit:)`,
`FolderScan.walkLimit` (5,000), `FolderScan.entries`, `.complete`, `FolderEntry` (`path`, `kind`, `size`, `modified`,
`displayPath`), `ByteSize.text(_:)`, `DuplicateFiles.pairs(before:after:folder:hashLimit:)`, `ChatSession.workFolder(_:)`,
`workFolderStale` and `refreshWorkFolderIfStale(app:offersTools:)`.

## Global Constraints

- No text is added to the model's prompt. `NoContentSteeringTests` passes unchanged, with no allowlist edits.
- `ComposerKeystrokeCostTests` budget stays at 47 element requests per keystroke (first and later keys), with the pane
  closed and with it open showing items and a selected text file. Never raise the budget.
- No dropped frames while a reply streams with the pane open. The checks are `FilesStreamingTests` (no pane build per
  token) and the frame run in Task 12 (`bismuth-bench frames` reports `over budget 0` for every streaming window).
- No file-system work on the main actor. Every scan, stat, read, decode and highlight runs in a detached task. Bodies
  read only cached model values.
- Nothing leaves the Mac. The pane never fetches a page. WebKit loads only `file:`, `data:` and `about:` URLs unless the
  user clicked **Load remote content** for that file.
- Work-folder walk cap `FolderScan.walkLimit` (5,000); code view up to `10 * 1024 * 1024` bytes; larger text files get
  the card with Quick Look.
- Copy, verbatim from the spec: `Files`, `Made`, `Pulled in`, `new`, `changed`, `Source`, `Open in Browser`,
  `Quick Look`, `Open With…` (U+2026), `Show in Finder`, `Load remote content`, `changed since step N` (N varies).
  The plan's own copy for what the spec leaves open is in R2; use it exactly.
- Shortcut ⌥⌘F (`.keyboardShortcut("f", modifiers: [.command, .option])`).
- Tests use temp dirs and the fake engine (`AppFixture`, `withFixture`), never the home folder, the real engine, the
  Keychain or zsh. A test-only tool named `run_shell` writes files (`FolderWritingTool` from the work-folder plan).
- Builds and tests run only through the shared build lock, with focused filters and at least 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter "<X>"`.
- Worktrees in the usual worktrees folder, `worktrees/bismuth/files-<n>`. Feature branch `feat/files-panel`.
- No bare `git stash`. Never commit `.superpowers/`. MetalUI gaps go to the MetalUI session (Task 1). Do not work
  around them.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 Layout.** The second slot of `IslandRow`'s split becomes `ChatAndFiles`, an `HSplitView` holding the chat island
  and, when `app.filesPanelOpen`, the Files island (`island.files`). The chat pane stays first, so opening or closing
  the pane never rebuilds the chat column. The outer split keeps two panes, so the sidebar's width never resets. The
  inner split has its own autosave store, so the Files width comes back. Frames: chat `minWidth 420, maxWidth .infinity`;
  Files `minWidth 260, idealWidth 340, maxWidth 640`. Inside the pane a `VSplitView` puts the lists above (`minHeight
  120, idealHeight 240`) and the viewer below (`minHeight 160, maxHeight .infinity`). The lists are one `ScrollView`
  with a `LazyVStack`: heading `Made`, its rows, heading `Pulled in`, its rows. The toggle is a pill button in the title
  island after Model settings: `Image(systemName: "sidebar.right")`, `.help("Files")`, `.accessibilityLabel("Files")`,
  identifier `files-toggle`. With no chat open, the pane shows both empty states.
- **R2 Plan copy** (the spec leaves empty states to the builder). Made empty: `No files in the work folder yet.`
  Pulled in empty: `Nothing read yet.` Viewer with no selection: `Select a file to see it here.` A file that is gone:
  `This file is no longer there.` A file that can't be read: `Bismuth can’t read this file.` (U+2019) Step numbers on a
  Pulled-in row: `step 3`, or `steps 3, 7, 12`. Image sheet button: `Close` (the app's existing word).
- **R3 Made items and marks.** `MadeTree` is built from `FolderScan.entries`, so hidden entries are left out and links
  are listed but not followed, like the model's list. Folders sort by the newest modification date in their subtree,
  then by name. Children sort the same way. Folders start collapsed, and clicking a folder row toggles it. A link row
  opens the card with **Show in Finder** only. Marks: the first scan `FilesModel` adopts after a reply starts is that
  reply's baseline. A file is `new` when it is absent from the baseline and `changed` when its size or modification
  date differs. This is `FolderScan.changes(since:)`, the rule `DuplicateFiles.pairs` already uses, factored out so both
  call it. A folder is `new` when it is absent from the baseline, else `changed` when anything inside it is marked.
  Marks clear when the next message starts a run. The per-call before/after pair around `run_shell` stays inside the
  tool task. It covers one call and no MCP tool, while the reply baseline covers every call of the reply with the same
  scanner and the same rule.
- **R4 Pulled-in items.** Built by `PulledIn.items` from the tool blocks, with `.done` blocks only, in order of first
  use. A `read_file` with a string `path` gives a file item, keyed by the path normalised lexically (`~` expanded,
  relative paths joined to the work folder, `.` and `..` removed, no disk access). `web_open`, `web_follow` and
  `web_read` give a page item, keyed by `record.url`, else the `url` argument, without its fragment. `web_search` gives a
  search item keyed by its address (`record.url`, else the query) and titled with the query. `list_directory`,
  `web_back`, `web_look`, `run_shell` and MCP calls give no item. A page's title is the newest non-empty `Title: ` line
  of its `web_open` or `web_follow` results, else the host. Reader text is the page's `web_read` results in step order
  (duplicates dropped, the `[Web content from …]` wrapper line dropped), joined with blank lines. A page that was
  opened but never read shows its open result, so the pane shows the text the model got. A search shows its result list.
- **R5 When the folder is scanned.** The pane adds a scan only when it is needed. The session already scans before tool
  steps (work-folder plan) and forwards each scan to `FilesModel.adopt(scan:)` at no extra cost. `FilesModel.refresh()`
  (one detached `FolderScan.scan`, and calls that arrive while one runs are folded into one rerun) runs in four cases:
  when the pane appears (opened, or the chat switched while it is open); when a reply ends with `workFolderStale` set
  and the pane open; when a chat column first appears and its `FilesModel` has never scanned; and when the user selects a Made
  item (to re-stat it). With the pane closed, no extra scan ever runs.
- **R6 Path matching** (`FileLinkIndex.links(in:)`). It is one pass over at most the first 65,536 characters and makes
  dictionary lookups only. Candidates are as follows. A span starting `http://` or `https://` runs to whitespace or one
  of `"'<>` and loses trailing `.,;:)`. Any other span is a maximal run of characters outside whitespace and
  ``"'`<>()[]{},;|&=``. Each such span is tried whole, then without trailing `.:,`, then without a trailing `:<digits>`
  or `:<digits>:<digits>`. Quoted spans `"…"` and `'…'` up to 1,024 characters are tried whole. The index holds exact
  keys only, so a key matches a whole candidate, never a prefix or substring. Keys: for each Made entry, its relative
  path (folders without the `/`), `./` plus that path, and the absolute path in the work folder. For each Pulled-in
  file, its normalised path and that path with home as `~`. For each page, its address and page key. For each search,
  its address. When a key names both a Made and a Pulled-in item, it maps to the Made item. Matching is case-sensitive.
- **R7 Links in tool steps.** Links appear only in an expanded step: in the arguments text of `read_file`, `run_shell`
  and the four web tools, and in the shown result text of `run_shell` and the web tools. Both texts go through the R6
  pass. Each link is a `Text(AttributedString)` run whose `link` is `bismuth-file:<percent-encoded item id>`. The
  block's `.environment(\.openURL, …)` handles that scheme by calling `ui.files.reveal(id)`, which opens the pane,
  expands the ancestor folders and selects the item. It discards every other URL. A `read_file` path argument links its
  Pulled-in item first, because that is the item the step used. Shell paths link Made first. Unlisted text stays plain.
- **R8 Viewer kinds** (`FileKindRules.classify`, by extension and `UTType` first, then by a sniff of the first 8 KB).
  Markdown (`md`, `markdown`) is rendered with the chat's `MarkdownTopBlock` up to 512 KB, with the `Source` toggle.
  Larger Markdown opens in Source. Text and source code, or an unknown type with no NUL in the head, open in the code
  view up to 10 MB. Coloring uses `bismuthCodeHighlighter` for the languages it knows (`swift`, `py`, `js`/`jsx`/`mjs`/
  `cjs`, `ts`/`tsx`, `json`/`jsonc`, `sh`/`bash`/`zsh`, `md`), on files up to 2 MB, computed off the main actor and
  pushed as one owner's highlights (`CodeDecorationOwner("files")`). Larger files show plain. Pictures `ImageIO` can
  decode open in the image viewer. SVG, HTML and PDF open in WebKit. Everything else, and text over 10 MB, gets the
  card: name, `ByteSize.text(size)`, the kind (`localizedTypeDescription`, not following links) and the buttons.
- **R9 WebKit host** (`FileWebPolicy`, `FileWebHost` in BismuthBrowse). The configuration: `websiteDataStore =
  .nonPersistent()`, `defaultWebpagePreferences.allowsContentJavaScript = false`, `preferences
  .javaScriptCanOpenWindowsAutomatically = false`, `preferences.isFraudulentWebsiteWarningEnabled = false` (Safe
  Browsing calls out), and `allowsLinkPreview = false`. The page loads with `loadFileURL(file, allowingReadAccessTo:
  file.deletingLastPathComponent())`. A compiled content rule list blocks every URL except `^(file|data|about):`. It is
  compiled once per process. If compilation fails, nothing loads and the card shows instead. The navigation delegate
  allows `file:` URLs inside the folder, plus `data:` and `about:blank`. A user click on an `http(s)` link in the main
  frame opens it in the default browser. Everything else is cancelled. **Load remote content** shows only for HTML and
  SVG, applies to that file for the session (`FilesModel.remoteAllowed`, not saved), swaps the rule list for one that
  still blocks literal local-network addresses (`localhost`, `127.`, `10.`, `192.168.`, `169.254.`, `172.16–31.`,
  `[`), and reloads. Scripts stay off.
- **R10 Caching.** "Pulled in" is rebuilt only when `log.toolRevision` changes (a guard in `log`'s `didSet`, like
  `refreshCardFacts`). The Made tree and the link index are rebuilt in a detached task per adopted scan or Pulled-in
  change, and only the newest result lands. `FileLinkIndex.==` compares a generation number, not its dictionary. Each
  step's linked texts are cached in `ChatUIState` by block id and index generation. Viewer contents are kept for the 4
  most recent items (LRU), keyed by item id and the file's size and modification date. The cache is dropped when the
  pane closes. Pictures decode at `max(512, pane width in pixels rounded up to 256)` and decode again only when the pane
  grows past that.
- **R11 Shortcut and saved state.** There is one main window, so the pane's state is app-wide. `AppModel.filesPanelOpen`,
  the Files width and the list/viewer split are saved in `settings.json` under `filesPanel`. They are read synchronously
  before the first frame (as Glass is) and written on change. The ⌥⌘F shortcut sits on the title island's toggle
  button, the way ⌘N sits on the sidebar's New Chat button.
- **R12 `changed since step N`.** This applies to Pulled-in files outside the work folder. When the viewer loads one, it
  compares the file's content modification date (the stamp `RepeatRead` and the scanner use) with the
  `finishedAt` of the item's last step. N is that step. A nil `finishedAt` (older chats) shows no note.
- **R13 Card buttons.** `Open With…` is a MetalUI `Menu` of `NSWorkspace.urlsForApplications(toOpen:)`, with the default
  app first and at most 12 apps, opened with `NSWorkspace.open(_:withApplicationAt:configuration:)`. `Show in Finder`
  calls `activateFileViewerSelecting`. `Quick Look` waits for MetalUI's `quickLookPreview` (gap G1, Task 11). All three
  go through a `FileWorkspace` protocol so tests record calls.
- **R14 Full size.** A click on a picture opens a sheet, the pattern the chat's image thumbnails and page snapshots use.
  The sheet decodes up to 1,600 px (`AnswerImages.decodePixels`), fits within 960 × 640 pt, and has `Close`.

## Review Focus

1. Shell output that mentions paths that are not listed (`/etc/passwd`, `../secret.txt`) or that only contain a listed
   name (`data.csv.bak`, `old-data.csv` when `data.csv` is listed). Expected: plain text, no link, and nothing opens.
   *Tests in Task 4 and Task 10.*
2. A listed file is deleted, renamed or replaced after it was listed, while it is selected or before it is clicked.
   Expected: the viewer says `This file is no longer there.` with no crash, the next scan drops the Made row, and a
   Pulled-in row stays because it records a read. *Tests in Task 5 and Task 6.*
3. A hostile HTML file in the work folder (downloaded by the model) with scripts, a remote image, a stylesheet, a meta
   refresh to `http:`, and an iframe on `file:///etc/hosts`. Expected: no request reaches any server, no script runs,
   nothing outside the file's folder loads, and the view stays on the file. *Tests in Task 9.*
4. A `.txt` or `.log` that is huge (over 10 MB), binary or not valid UTF-8. Expected: the huge one gets the card with
   its size; the binary one gets the card; the invalid one opens with U+FFFD in place of bad bytes. The main actor is
   never blocked by a read. *Tests in Task 5.*
5. A symlink in the work folder that points outside it, for example at a private file. Expected: listed as a link, never
   followed by the scan, the viewer or the index. Selecting it shows only the card with `Show in Finder`.
   *Tests in Task 2, Task 5 and Task 8.*

---

### Task 1: Report the MetalUI gaps

**Files:** none in this repo.

- [ ] **Step 1: Send the MetalUI session these two requests, each with the Bismuth use and a test it can own:**
  - **G1 Quick Look.** SwiftUI's `quickLookPreview(_ item: Binding<URL?>)` (and the `(_:in:)` form) is missing.
    Bismuth's Files panel needs a **Quick Look** button for files it can't show. Without the modifier, an app has no
    responder in the chain to control `QLPreviewPanel`.
  - **G2 Off-main code buffers.** `CodeBuffer` is `@MainActor` and its `build` is private, so a 10 MB file costs an
    O(n) build on the main thread when it is selected. The request is a `Sendable` prepared form built off the main
    actor (for example `nonisolated static func prepare(utf8:) -> CodeBufferContents` and `init(prepared:)`, O(1) on
    main).
- [ ] **Step 2: Record the replies** (issue or PR numbers) in the branch's notes. Task 11 adopts both. Every other task
  goes ahead without them.

### Task 2: Made tree and change marks

**Files:**
- Create: `Sources/BismuthCore/Files/MadeTree.swift`
- Modify: `Sources/BismuthCore/Tools/WorkFolderScan.swift` (`changes(since:)`), `Sources/BismuthCore/Tools/DuplicateFiles.swift`
  (`pairs` calls `changes(since:)` to find new or changed files)
- Test: `Tests/BismuthCoreTests/Files/MadeTreeTests.swift`

**Interfaces — Consumes:** `FolderScan`, `FolderEntry` (work-folder plan). **Produces:**
```swift
public enum ChangeMark: String, Sendable, Equatable { case new, changed }
extension FolderScan {
    /// `.file` entries absent from `before` or with a different size or modification date, by path.
    public func changes(since before: FolderScan) -> [String: ChangeMark]
}
public struct MadeNode: Sendable, Equatable {
    public var entry: FolderEntry
    public var name: String        // last component of displayPath, no trailing "/"
    public var newest: Date        // entry.modified; for a folder the newest in its subtree, itself included
    public var mark: ChangeMark?
    public var children: [MadeNode]
}
public struct MadeRow: Sendable, Equatable, Identifiable {
    public var id: String          // "made:" + entry.path
    public var path: String; public var name: String; public var kind: FolderEntry.Kind
    public var size: Int; public var depth: Int; public var mark: ChangeMark?; public var isExpanded: Bool
}
public struct MadeTree: Sendable, Equatable {
    public var roots: [MadeNode]   // newest first, then by name; children the same
    public var complete: Bool
    public init(scan: FolderScan, baseline: FolderScan?)   // no baseline → no marks
    public var isEmpty: Bool
    public func rows(expanded: Set<String>) -> [MadeRow]   // depth-first; a folder's children only when its path is in `expanded`
    public static func ancestorFolders(of path: String) -> [String]   // "a/b/c.txt" → ["a/", "a/b/"]
}
```

- [ ] **Step 1: Write the failing tests** (temp folders, set modification dates, scans from `FolderScan.scan`):
  - `newestFirstWithFoldersByNewestInside`: `old.txt` (t1), `data/` holding `new.csv` (t3), `mid.txt` (t2). The root
    order is `data/`, `mid.txt`, `old.txt`.
  - `collapsedFoldersHideChildren`: `rows(expanded: [])` has no `data/new.csv`. With `["data/"]` it does, at depth 1,
    and `isExpanded` is true on `data/`.
  - `noBaselineNoMarks`.
  - `marksNewAndChanged`: baseline `a.txt`, `b.txt`. After the change, `b.txt` is rewritten with a new size and `c.txt`
    is added. Expected: `b.txt` `.changed`, `c.txt` `.new`, `a.txt` nil.
  - `folderMarks`: a new `out/` folder is `.new`. A folder with a changed file inside is `.changed`. An untouched folder
    is nil.
  - `hiddenEntriesStayOut`: `.git/config` and `.env` are absent.
  - **Review Focus 5:** `linkIsListedNotFollowed`: `link` points at a folder outside holding `secret.txt`. Expected: one
    row `link` of kind `.link`, and no `link/secret.txt` with any `expanded` set.
  - `ancestorFolders`: `"a/b/c.txt"` gives `["a/", "a/b/"]`, and `"x.txt"` gives `[]`.
  - `changesMatchDuplicateRule`: a renamed-in copy is `.new`. The same bytes rewritten with a new modification date are
    `.changed`.
- [ ] **Step 2: Run** `--filter MadeTreeTests`. Expected: FAIL to compile.
- [ ] **Step 3: Implement** the types above. `DuplicateFiles.pairs` keeps its behaviour and swaps its own new/changed
  test for `after.changes(since: before)`.
- [ ] **Step 4: Run** `--filter "MadeTreeTests|DuplicateFilesTests|WorkFolderScanTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: made tree and change marks`.

### Task 3: Pulled-in items from the tool blocks

**Files:**
- Create: `Sources/BismuthCore/Files/PulledIn.swift`
- Test: `Tests/BismuthCoreTests/Files/PulledInTests.swift`

**Interfaces — Consumes:** `ToolBlockRecord`, `ChatBlock`, `ToolSteps.numbers(in:)`. **Produces:**
```swift
public struct PulledItem: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case file, page, search }
    public var id: String            // "file:" + path | "page:" + page key | "search:" + address
    public var kind: Kind
    public var title: String         // file: last path component; page: R4 title; search: the query
    public var detail: String        // file: path with home as "~"; page and search: the address
    public var path: String?         // file only: the normalised absolute path
    public var address: String?      // page and search
    public var steps: [Int]          // ascending, no repeats
    public var lastFinishedAt: Date? // finishedAt of the block of steps.last
    public var blockIDs: [String]    // in step order
    public var insideWorkFolder: Bool
}
public enum PulledIn {
    public static func items(from blocks: [ChatBlock], workDirectory: URL, home: URL) -> [PulledItem]   // R4
    public static func normalizedPath(_ path: String, workDirectory: URL, home: URL) -> String         // no disk access
    public static func pageKey(_ address: String) -> String                                            // fragment dropped
    public static func readerText(of item: PulledItem, in blocks: [ChatBlock]) -> String               // R4
    public static func stepsText(_ steps: [Int]) -> String   // "step 3" | "steps 3, 7, 12"
}
```

- [ ] **Step 1: Write the failing tests** (blocks built by hand, `finishedAt` set):
  - `readFileIsAFileItemWithSteps`: `read_file notes.txt` (step 1, done), `run_shell` (step 2), `read_file ./notes.txt`
    (step 3). Expected: one item with id `"file:<work>/notes.txt"`, `steps == [1, 3]`, `insideWorkFolder`, and
    `lastFinishedAt` equal to step 3's.
  - `homeAndRelativePathsNormalise`: `~/a/../b.txt` gives `<home>/b.txt` with `detail == "~/b.txt"`. An absolute path
    stays absolute.
  - `onlyDoneStepsCount`: failed, denied, stopped and blocked reads give no item.
  - `listDirectoryBackLookShellAndMCPGiveNoItem`.
  - `pageFromOpenThenRead`: `web_open` (result `"[Web content from https://a.test/x#top. …]\nTitle: Ex\nURL: …"`,
    `url` `https://a.test/x#top`), then `web_read` part 1 and part 2 with the same `record.url`. Expected: one page item,
    title `Ex`, `steps == [1, 2, 3]`, and reader text equal to part 1 and part 2 without wrappers, joined with `"\n\n"`.
  - `followLandsOnSamePage`: a `web_follow` whose `record.url` is the opened page adds its step to that item.
  - `pageWithoutReadShowsOpenResult`: reader text is the open result without its wrapper line.
  - `pageTitleFallsBackToHost`.
  - `searchIsListedAsTheSearch`: `web_search` query `swift actors`. Expected: kind `.search`, title `swift actors`, and
    reader text equal to the numbered list.
  - `orderIsFirstUse`, and `duplicateReadsOfAPartAppearOnce`.
  - `stepsText`: `[3]` gives `"step 3"`, and `[3, 7, 12]` gives `"steps 3, 7, 12"`.
- [ ] **Step 2: Run** `--filter PulledInTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** One pass over the blocks with `ToolSteps.numbers(in:)`.
- [ ] **Step 4: Run** `--filter PulledInTests`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: pulled-in items from tool steps`.

### Task 4: The link index and the path-matching pass

**Files:**
- Create: `Sources/BismuthCore/Files/FileLinks.swift`
- Test: `Tests/BismuthCoreTests/Files/FileLinksTests.swift`

**Interfaces — Consumes:** `FolderEntry` (work-folder plan), `PulledItem` (Task 3). **Produces:**
```swift
public struct FileLink: Sendable, Equatable { public var range: Range<String.Index>; public var itemID: String }
public struct FileLinkIndex: Sendable, Equatable {
    public static let scanLimit = 65_536     // characters looked at
    public static let quotedLimit = 1_024
    public static let empty: FileLinkIndex
    public let generation: Int               // `==` compares this only
    public init(made: [FolderEntry], pulled: [PulledItem], workDirectory: URL, home: URL, generation: Int)
    public func item(for candidate: String) -> String?   // exact key → item id (R6 keys; Made wins a shared key)
    public func pulledItem(for candidate: String) -> String?   // Pulled-in keys only (read_file arguments, R7)
    public func links(in text: String) -> [FileLink]     // R6 pass; non-overlapping, in text order
}
```

- [ ] **Step 1: Write the failing tests** (`made` has `out.csv`, `data/` and `data/input.csv`; `pulled` has a file
  `<home>/docs/a.md` and a page `https://a.test/x`):
  - `relativeAndAbsoluteMadePathsLink`: `"wrote out.csv and <work>/data/input.csv"` gives two links, `made:out.csv`
    and `made:data/input.csv`, whose ranges cover exactly those texts.
  - `dotSlashAndFolderWithoutSlash`: `./out.csv` and `data` link.
  - `grepStyleSuffixAndPunctuation`: `out.csv:12:3:` and `(out.csv).` link `out.csv` only (the range excludes the
    suffix).
  - `tildePathLinksPulledFile`: `cat ~/docs/a.md` links `file:<home>/docs/a.md`.
  - `quotedNameWithSpaces`: with `my report.txt` in `made`, `'my report.txt'` links it.
  - `urlWithQueryLinksPage`: with page `https://a.test/x?q=1&p=2`, the result line `URL: https://a.test/x?q=1&p=2.`
    links it without the dot.
  - **Review Focus 1:** `unlistedPathsStayPlain`: `/etc/passwd`, `../secret.txt`, `data.csv.bak`, `old-out.csv`,
    `out.csvx` and `xout.csv` give no links.
  - `caseMustMatch`: `OUT.CSV` gives no link.
  - `scanStopsAtLimit`: a listed name after 70,000 characters is not linked.
  - `equalityIsGeneration`: two indexes with the same generation and different content are `==`.
- [ ] **Step 2: Run** `--filter FileLinksTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** Keys in one `[String: String]`, built once in `init`. `links(in:)` walks the text once by
  `String.Index` and never builds a substring that fails a dictionary lookup only to allocate. Use `Substring` keys,
  converted only on a hit.
- [ ] **Step 4: Run** `--filter FileLinksTests`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: link index and path matching`.

### Task 5: File kinds and the content loader

**Files:**
- Create: `Sources/BismuthCore/Files/FileKind.swift`, `Sources/BismuthKit/Files/FileContent.swift`
- Test: `Tests/BismuthCoreTests/Files/FileKindTests.swift`, `Tests/BismuthKitTests/FileContentLoaderTests.swift`

**Interfaces — Produces:**
```swift
// BismuthCore
public enum FileViewKind: Sendable, Equatable { case code(language: String?), markdown, image, web, other }
public enum FileKindRules {
    public static let codeViewLimit = 10 * 1024 * 1024
    public static let highlightLimit = 2 * 1024 * 1024
    public static let markdownRenderLimit = 512 * 1024
    public static let sniffBytes = 8_192
    public static func classify(url: URL, size: Int, head: Data) -> FileViewKind   // R8; .code over codeViewLimit → .other
    public static func language(forExtension ext: String) -> String?              // R8 list → the highlighter's info string
}
// BismuthKit
struct FileFacts: Sendable, Equatable { var name: String; var size: Int?; var kindName: String; var isLink: Bool }
enum FileContent: Sendable {
    case code(bytes: [UInt8], language: String?, runs: [MarkdownCodeRun])   // runs empty when uncoloured
    case markdown(text: String)
    case image(ImageBitmap, file: URL)
    case web(file: URL, isHTML: Bool)       // isHTML: HTML or SVG (gets Load remote content)
    case page(title: String, address: String, text: String)
    case card(FileFacts, file: URL)
    case missing
    case unreadable
}
enum FileContentLoader {
    /// All disk work; callers run it detached. A link entry is never opened: `.card` with `isLink`.
    nonisolated static func load(_ file: URL, isLink: Bool, imagePixels: Int) -> FileContent
    /// Content modification date; nil when the file is gone.
    nonisolated static func modified(_ file: URL) -> Date?
}
```

- [ ] **Step 1: Write the failing tests.**
  Core: `classifyByExtension` (`.swift` → `.code("swift")`, `.md` → `.markdown`, `.png` → `.image`, `.pdf`, `.html` and
  `.svg` → `.web`, `.zip` → `.other`), `unknownTextIsCode` (`notes.weird` with ASCII head → `.code(nil)`),
  `unknownBinaryIsOther` (head with a NUL), `textOverLimitIsOther` (size `codeViewLimit + 1`), `languages` (`jsx` →
  `"jsx"`, `zsh` → `"zsh"`, `rb` → nil).
  Kit (temp folder): `codeHasHighlightRuns` (a Swift file → `.code` with a non-empty `runs`), `largeCodeIsUncoloured`
  (2 MB + 1 of `let x = 1\n` → `runs` empty), `markdownOverRenderLimitOpensAsCode` (`.code(language: "md")`),
  `imageDecodesAtPaneSize` (a 2,000 px PNG with `imagePixels: 768` → bitmap width 768), `brokenImageIsCard`,
  **Review Focus 4:** `hugeLogIsCard` (a sparse 11 MB `.log` → `.card` with size 11 MB), `binaryTxtIsCard`,
  `invalidUTF8OpensRepaired` (bytes `0x61 0xFF 0x62` → `.code`, and the bytes the view gets decode to `"a\u{FFFD}b"`),
  **Review Focus 2:** `deletedFileIsMissing`, `unreadableFileIsUnreadable` (mode `000`), **Review Focus 5:**
  `linkIsNeverOpened` (`isLink: true` on a link to a text file → `.card` with `isLink`, and the target's bytes never read:
  the target is mode `000` and the result is still `.card`).
- [ ] **Step 2: Run** `--filter "FileKindTests|FileContentLoaderTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.** Classify with `UTType(filenameExtension:)` conformance (`.sourceCode`, `.text`, `.image`,
  `.pdf`, `.html`, `.svg`). Decode with `SnapshotThumbnails.decode(_:maxPixels:)`. Highlight with
  `bismuthCodeHighlighter.highlight(code:language:isClosed: true)`. Invalid UTF-8 is repaired the way `CodeBuffer(utf8:)`
  repairs it, so the runs' byte ranges match.
- [ ] **Step 4: Run** the same filter. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: file kinds and content loader`.

### Task 6: `FilesModel`, session wiring and saved pane state

**Files:**
- Create: `Sources/BismuthKit/Files/FilesModel.swift`, `Sources/BismuthKit/Files/FilesPanelLayoutStore.swift`,
  `Sources/BismuthKit/Files/FileWorkspace.swift`
- Modify: `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatUIState.files`, `linkedTexts`),
  `Sources/BismuthKit/App/ChatSession.swift` (init, `log` `didSet`, `startRun`, `finishReply`,
  `refreshWorkFolderIfStale`), `Sources/BismuthKit/App/AppModel.swift` (`filesPanelOpen`, `filesPanelLayout`,
  `adoptSavedFilesPanel`), `Sources/BismuthCore/Chat/SettingsStore.swift` (`filesPanel`), `Sources/Bismuth/main.swift`
  (one line next to `adoptSavedGlass`)
- Test: `Tests/BismuthKitTests/FilesModelTests.swift`, `Tests/BismuthKitTests/FilesPanelLayoutTests.swift`,
  extend `Tests/BismuthCoreTests/Chat/SettingsStoreTests.swift`

**Interfaces — Consumes:** Tasks 2–5. **Produces:**
```swift
// BismuthCore, SettingsStore.swift
public struct FilesPanelSaved: Codable, Sendable, Equatable {
    public var open = false; public var sizes: [Double]?; public var split: [Double]?
}
public var filesPanel: FilesPanelSaved                       // on SettingsStore; default closed
public static func savedFilesPanel(in file: URL) -> FilesPanelSaved
public func setFilesPanel(_ value: FilesPanelSaved) throws
// BismuthKit
@MainActor protocol FileWorkspace: AnyObject {
    func apps(for file: URL) -> [URL]                        // default first, at most 12
    func open(_ file: URL, with app: URL)
    func showInFinder(_ file: URL)
}
@MainActor final class SystemFileWorkspace: FileWorkspace     // NSWorkspace, R13
@MainActor public final class FilesPanelLayoutStore: SplitViewAutosaveStore {
    public static let paneName = "files-panel", splitName = "files-panel-split"
    init(saved: FilesPanelSaved, save: @escaping @MainActor (FilesPanelSaved) -> Void)
    var saved: FilesPanelSaved
}
@MainActor @Observable public final class FilesModel {
    public private(set) var tree: MadeTree?                 // nil until the first scan lands
    public private(set) var madeRows: [MadeRow] = []
    public private(set) var pulled: [PulledItem] = []
    public private(set) var selection: String?              // a MadeRow or PulledItem id
    public private(set) var content: FileContent?           // for the selection; nil while loading
    public private(set) var changedSinceStep: Int?          // R12
    public private(set) var links = FileLinkIndex.empty
    public private(set) var remoteAllowed: Set<String> = []
    public var expanded: Set<String> = []                   // didSet: madeRows from tree
    public var showsSource = false                          // reset on each select
    @ObservationIgnored var openPanel: @MainActor () -> Void = {}
    @ObservationIgnored var readerText: @MainActor (PulledItem) -> String = { _ in "" }
    @ObservationIgnored var workspace: any FileWorkspace = SystemFileWorkspace()
    @ObservationIgnored var imagePixels = 512               // written by the viewer's geometry, R10
    @ObservationIgnored private(set) var scansStarted = 0
    @ObservationIgnored private(set) var pulledRebuilds = 0
    let markdownCache = MarkdownCache()
    static let cacheLimit = 4
    func configure(workFolder: URL, home: URL)
    func adopt(scan: FolderScan)                            // the reply baseline rule of R3, then tree and index rebuilt detached
    func replyStarted()                                     // marks cleared; the next adopted scan is the baseline
    func refresh()                                          // R5; no-op before configure
    func refreshIfNeverScanned()
    func updatePulled(_ items: [PulledItem])                // no-op when equal
    func select(_ id: String?)                              // loads content detached, through the LRU cache
    func reveal(_ id: String)                               // expands ancestors, selects, openPanel()
    func allowRemote(_ id: String)
    func dropCache()
}
// AppModel
public var filesPanelOpen: Bool            // didSet: layout.saved.open, saved; closing calls current?.ui.files.dropCache()
public let filesPanelLayout: FilesPanelLayoutStore
public func adoptSavedFilesPanel(_ saved: FilesPanelSaved)
```
Session behaviour. Both inits call `ui.files.configure(workFolder: workFolder(app), home: app.toolHome)` and set
`openPanel` (`app.filesPanelOpen = true`) and `readerText` (`PulledIn.readerText(of:in: log.blocks)`). The `log`
`didSet` calls `refreshPulledIn()`, which is guarded by its own `pulledRevision` against `log.toolRevision` and calls
`ui.files.updatePulled(PulledIn.items(...))`. `startRun` calls `ui.files.replyStarted()`. In
`refreshWorkFolderIfStale`, the detached task returns the scan with its listing, and the session calls
`ui.files.adopt(scan:)`. `finishReply` calls `ui.files.refresh()` when `workFolderStale && app.filesPanelOpen`. A
selection whose id is in neither list after a rebuild is cleared.

- [ ] **Step 1: Write the failing tests.**
  Settings: `filesPanelDefaultsClosed`, `filesPanelRoundTrips`, `savedFilesPanelReadsSynchronously`,
  `otherSettingsSurviveFilesPanelWrite` (glass and `lastModelID` kept).
  Layout: `layoutStoreServesSavedSizes` (`paneSizes(forName: "files-panel") == saved.sizes`; `"files-panel-split"` →
  `split`; another name → nil), `dragEndSaves`, `openingSaves` (`f.app.filesPanelOpen = true` → after the flush,
  `SettingsStore.savedFilesPanel(in:).open`), `relaunchRestoresOpenAndWidth` (`f.relaunch()` plus `adoptSavedFilesPanel`).
  Model (fixture, tools at `.fullAccess`, `FolderWritingTool` named `run_shell`): `pulledListFollowsReads` (a stub
  `read_file` step → `pulled.count == 1`), `streamingDoesNotRebuildPulled` (400 plain tokens; `pulledRebuilds` is the same
  before and after), `madeListAfterShellStep` (writes `out.csv` → a row `made:out.csv` with mark `.new` once the reply
  ends), `marksClearOnNextMessage`, `noExtraScanWhilePanelClosed` (a two-step shell reply → `scansStarted == 0`; the
  session's own scans are adopted), `panelOpenAtReplyEndRescansWhenStale` (a reply stopped right after a `run_shell` step
  with the pane open → one `refresh`), `revealOpensPanelAndExpands` (`reveal("made:data/input.csv")` →
  `app.filesPanelOpen`, `"data/"` in `expanded`, `selection` set), `cacheKeepsFourItems`,
  **Review Focus 2:** `selectedFileDeletedShowsMissing` (select `out.csv`, delete it, select again → `.missing`; after
  `refresh`, the Made row is gone and the selection is cleared), `pulledRowSurvivesDeletion`,
  `editDropsLaterPulledItems` (editing the first message removes the later step's item),
  `pulledListSurvivesRelaunchAndCompaction` (after `/compact` and `f.relaunch()`, the reopened chat lists the same
  items with the same steps).
- [ ] **Step 2: Run** `--filter "FilesModelTests|FilesPanelLayoutTests|SettingsStoreTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.** Detached rebuilds carry a generation number. Results older than the newest are dropped.
- [ ] **Step 4: Run** `--filter "FilesModelTests|FilesPanelLayoutTests|SettingsStoreTests|ChatSessionTests|WorkFolderTurnTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: per-chat model, session wiring, saved state`.

### Task 7: The pane, the toggle and the lists

**Files:**
- Create: `Sources/BismuthKit/Files/FilesPane.swift` (`FilesPane`, `FilesLists`, `MadeRowView`, `PulledRowView`)
- Modify: `Sources/BismuthKit/App/RootView.swift` (`ChatAndFiles` in `IslandRow`), `Sources/BismuthKit/Islands/TitleIsland.swift`
  (the toggle), `Sources/BismuthKit/Chat/ChatView.swift` (`ChatColumn` `.onAppear { host.ui.files.refreshIfNeverScanned() }`)
- Test: `Tests/BismuthKitTests/FilesPaneTests.swift`, `Tests/BismuthKitTests/FilesStreamingTests.swift`, extend
  `Tests/BismuthKitTests/ComposerKeystrokeCostTests.swift`

**Interfaces — Consumes:** Task 6. **Produces:**
```swift
struct ChatAndFiles: Component, Equatable          // app identity, as the other screen components
struct FilesPane: Component, @MainActor Equatable { let model: FilesModel?; let style: AppearanceStyle
    @MainActor static var buildCount = 0 }
struct FilesLists: Component, @MainActor Equatable { let model: FilesModel; @MainActor static var buildCount = 0 }
struct MadeRowView: Component, @MainActor Equatable { let row: MadeRow; let selected: Bool; let model: FilesModel }
struct PulledRowView: Component, @MainActor Equatable { let item: PulledItem; let selected: Bool; let model: FilesModel }
// FileViewer (Task 8) sits in the lower split; until then a placeholder with `files-viewer`.
```
The layout follows R1 and the copy follows R2. Rows are size 12 with names on one line, truncated in the middle. A Made
row shows its name, then `ByteSize.text(size)` (files only) in `.mutedInk`, then its mark in `.mutedInk` with the
identifier `files-mark-<id>`. A Pulled-in row shows an icon (`doc.text` / `globe` / `magnifyingglass`), its title, its
`detail` in `.mutedInk`, and `PulledIn.stepsText(steps)`. The selected row has the selection fill. Identifiers:
`island.files`, `files-made`, `files-pulled`, `files-row-<id>`, `files-empty-made`, `files-empty-pulled`. `FilesPane`
has `.onAppear { model?.refresh() }` and `.id(session id)`. The inner `HSplitView` carries
`.splitViewAutosaveName(FilesPanelLayoutStore.paneName, store: app.filesPanelLayout)` and the outer split's hidden,
gutter-wide divider. The pane's `VSplitView` carries `FilesPanelLayoutStore.splitName` with the same store.

- [ ] **Step 1: Write the failing tests** (window 1,100 × 750 unless said):
  - `toggleButtonOpensAndCloses`: click `files-toggle`, then `island.files` exists. Click again, then it is gone.
  - `shortcutToggles`: `typeKey("f", modifierFlags: [.command, .option])` toggles `app.filesPanelOpen` both ways.
  - `paneSitsRightOfChat`: `island.files` minX ≥ `island.chat` maxX, the width is 340 by default, and the frames lie
    inside the window.
  - `sidebarWidthSurvivesToggle`: drag the sidebar divider, then toggle the pane twice. The `island.sidebar` width is
    unchanged.
  - `chatColumnNotRebuiltOnToggle`: the composer draft `"abc"` and the transcript scroll position survive a toggle.
  - `emptyStatesShowCopy`: a fresh chat shows `No files in the work folder yet.` and `Nothing read yet.`.
  - `madeRowsAndMarks`: after a shell step that wrote `out.csv` (3 B), `files-row-made:out.csv` shows `out.csv`, `3 B`
    and `new`.
  - `folderRowToggles`: clicking `files-row-made:data/` shows `files-row-made:data/input.csv`.
  - `pulledRowShowsSteps`: two reads of `notes.txt` (steps 1 and 3) show `steps 1, 3`.
  - `noChatShowsEmptyPane`.
  - **Streaming:** `paneDoesNotRebuildWhileStreaming` in `FilesStreamingTests`. The pane is open over a work folder of
    5,000 entries and a selected text file. A 400-token reply streams over 20 ticks. `FilesPane.buildCount` and
    `FilesLists.buildCount` are the same before and after. Task 8 adds `FileViewer.buildCount` to this test.
  - **Keystroke:** `typingWithFilesPanelOpenStaysInBudget`. The pane is open with Made rows, a Pulled-in row and a
    selected text file. First and later keys are ≤ 47. The existing four tests cover the closed pane. If they rise
    above 47 because of the `ChatAndFiles` wrapper, stop and report the MetalUI cost. Do not raise the budget and do
    not drop the wrapper.
- [ ] **Step 2: Run** `--filter "FilesPaneTests|FilesStreamingTests|ComposerKeystrokeCostTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "FilesPaneTests|FilesStreamingTests|ComposerKeystrokeCostTests|AppShellTests|TitleIslandTests|IslandPrimitivesTests|ChatViewTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: pane, toggle and lists`.

### Task 8: The viewer: code, Markdown, pictures, pages and the card

**Files:**
- Create: `Sources/BismuthKit/Files/FileViewer.swift` (`FileViewer`, `FileCodeView`, `FileCard`, `FileImageSheet`)
- Modify: `Sources/BismuthKit/Files/FilesPane.swift` (the viewer in place of the placeholder)
- Test: `Tests/BismuthKitTests/FileViewerTests.swift`

**Interfaces — Consumes:** `FilesModel` (Task 6), `FileContent` (Task 5), `MarkdownTopBlock`, `ui.openURL`.
**Produces:**
```swift
struct FileViewer: Component, @MainActor Equatable { let model: FilesModel; let openURL: @MainActor (URL) -> Void
    @MainActor static var buildCount = 0 }   // == : model identity
struct FileCodeView: Component, @MainActor Equatable { let itemID: String; let bytes: [UInt8]; let runs: [MarkdownCodeRun] }
    // builds CodeBuffer(utf8:) (isReadOnly) and CodeDecorations once per itemID, held in the model's cache entry;
    // CodeView(...).codeViewEditable(false).font(size: 12); runs pushed with owner CodeDecorationOwner("files")
struct FileCard: Component { let facts: FileFacts; let file: URL; let workspace: any FileWorkspace }
struct FileImageSheet: Component { let file: URL; let name: String; let model: FilesModel }   // R14
```
The viewer has a header line with the item's name, size 13, semibold, on one line. For Markdown, the header holds a
`Source` toggle (`files-source`). When `changedSinceStep` is set, the header shows `changed since step N`
(`files-changed-since`, `.warnInk`). The bodies follow R8. Markdown renders as `ScrollView { LazyVStack {
ForEach(document.blocks) { MarkdownTopBlock(blockID: "files-\(id)", block: $0) } } }`, with the document from
`model.markdownCache`. A picture is `Image(bitmap).resizable().scaledToFit()`; a click opens `FileImageSheet`. A page
shows its title, then its address in `.mutedInk` on one line, then an `Open in Browser` button (`files-open-in-browser`,
`openURL(address)`), then the reader text as `Text` paragraphs (split on blank lines) in a lazy scroll. The card shows the
name, the size, the kind, and the buttons `Open With…` (a `Menu`, `files-open-with`) and `Show in Finder`
(`files-show-in-finder`). A link item gets only `Show in Finder`. The viewer's `onGeometryChange` writes
`model.imagePixels` only when the rounded value changes.

- [ ] **Step 1: Write the failing tests:**
  - `noSelectionShowsHint`: shows `Select a file to see it here.`.
  - `swiftFileOpensInCodeView`: the code view element exists and is not editable (typing into it leaves the file's
    bytes unchanged on disk and in the buffer).
  - `markdownRendersThenSource`: `# Title` renders as a heading. Click `Source`, and the code view shows `# Title`.
    Selecting another item resets `showsSource`.
  - `pictureFitsPaneAndOpensSheet`: the image frame width is ≤ the pane width. A click opens the sheet, and `Close`
    closes it.
  - `pageShowsReaderTextAndOpensBrowser`: the title, the address and the reader text show. `Open in Browser` calls
    `ui.openURL` with the address (a recorded fake), and nothing else is fetched.
  - `cardButtonsCallWorkspace`: a `.zip` shows the card with its name, `ByteSize.text`, and a kind. `Show in Finder`
    and an `Open With…` menu item call the fake `FileWorkspace` with the file.
  - `changedSinceStepShows`: a Pulled-in file outside the work folder, read at step 2 and then rewritten with a later
    modification date, shows `changed since step 2`. The same file unchanged shows nothing. A file inside the work
    folder never shows it.
  - **Review Focus 5:** `linkItemShowsOnlyShowInFinder`: no `files-open-with` and no content.
  - **Review Focus 2:** `goneFileShowsCopy`: shows `This file is no longer there.`.
  - Extend `paneDoesNotRebuildWhileStreaming` (Task 7) with `FileViewer.buildCount`, which is unchanged.
- [ ] **Step 2: Run** `--filter FileViewerTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** Measure `CodeBuffer(utf8:)` for a 10 MB file once (`BISMUTH_PERF=1` test
  `codeBufferBuildCost`, which prints `PERF files codeBuffer ms=`) and put the number in the report for G2.
- [ ] **Step 4: Run** `--filter "FileViewerTests|FilesPaneTests|FilesStreamingTests|ComposerKeystrokeCostTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: viewer for code, Markdown, pictures, pages and other files`.

### Task 9: WebKit for HTML, SVG and PDF, with Load remote content

**Files:**
- Create: `Sources/BismuthBrowse/FileWebView.swift` (`FileWebPolicy`, `FileWebHost`),
  `Sources/BismuthKit/Files/FileWebElement.swift`
- Modify: `Sources/BismuthKit/Files/FileViewer.swift` (the `.web` body), `Tests/BismuthBrowseTests/LocalPageServer.swift`
  (`requestedPaths`, lock-guarded)
- Test: `Tests/BismuthBrowseTests/FileWebHostTests.swift` (inside `WebKitSuites`), `Tests/BismuthKitTests/FileWebElementTests.swift`

**Interfaces — Produces:**
```swift
// BismuthBrowse
@MainActor public enum FileWebPolicy {
    public static let blockRemoteRules: String          // R9 JSON: block ".*", ignore-previous for ^(file|data|about):
    public static let blockLocalNetworkRules: String    // R9 JSON, used once remote content is allowed
    public static func ruleLists() async -> FileWebRules?   // compiled once per process; nil on failure
    public static func configuration() -> WKWebViewConfiguration   // R9 settings
    public enum Decision: Equatable { case allow, cancel, openInBrowser(URL) }
    public static func decide(_ url: URL, folder: URL, isMainFrame: Bool, userClicked: Bool, remoteAllowed: Bool) -> Decision
}
public struct FileWebRules { public let blockRemote: WKContentRuleList; public let blockLocal: WKContentRuleList }
@MainActor public final class FileWebHost: NSObject, WKNavigationDelegate {
    public let webView: WKWebView
    public init(rules: FileWebRules, openInBrowser: @escaping @MainActor (URL) -> Void)
    public func show(_ file: URL, remoteAllowed: Bool)  // no-op when both are unchanged
    public private(set) var shownFile: URL?
}
// BismuthKit
struct FileWebElement: NSViewRepresentable, Equatable {   // == : file, remoteAllowed
    let file: URL; let remoteAllowed: Bool; let rules: FileWebRules; let openURL: @MainActor (URL) -> Void
    // Coordinator = FileWebHost; makeNSView → host.webView; updateNSView → host.show(file, remoteAllowed:)
}
// FilesModel gains: private(set) var webRules: FileWebRules?, loaded on the first .web selection
```
The viewer shows nothing in the body until `webRules` lands. With nil rules (compilation failed), it shows the card.
HTML and SVG get a `Load remote content` button (`files-load-remote`) above the view, hidden once allowed.

- [ ] **Step 1: Write the failing tests.**
  Policy (no WebKit run): `fileInsideFolderAllowed`, `fileOutsideFolderCancelled` (`file:///etc/hosts`), `dotDotEscapeCancelled`
  (`<folder>/../x.html`), `dataAndAboutAllowed`, `clickedHTTPOpensInBrowser`, `unclickedMainFrameHTTPCancelled`,
  `subframeHTTPCancelledUnlessRemote`, `otherSchemesCancelled` (`ftp:`, `javascript:`, `bismuth-file:`),
  `configurationIsLockedDown` (JavaScript off, data store not persistent, fraud warning off, link preview off),
  `rulesDecode` (both JSON strings decode to the R9 trigger lists).
  Live, in `WebKitSuites` with `LocalPageServer`: **Review Focus 3:** `hostileFileLoadsNothingRemote`. In a temp folder,
  `evil.html` holds `<img src=…/pixel>`, `<link rel=stylesheet href=…/style.css>`, `<script>document.title='ran'</script>`,
  `<meta http-equiv=refresh content="0;url=…/hello.html">` and `<iframe src="file:///etc/hosts">`. After the load
  finishes plus 1 s: `server.requestedPaths == []`, `webView.title != "ran"`, `webView.url` is still the file, and no
  frame loaded `/etc/hosts`. Then `remoteAllowedLoadsImageNoScript`: `show(file, remoteAllowed: true)` gives
  `requestedPaths` containing `/pixel` and still no `ran`. Then `pdfShows`: a one-page PDF written with `CGContext`
  loads, and `shownFile` is the PDF.
  Kit: `htmlShowsLoadRemoteButton`, `pdfHasNoLoadRemoteButton`, `loadRemoteIsPerFile` (allowed for `a.html` → `b.html`
  still shows the button), `ruleFailureShowsCard`.
- [ ] **Step 2: Run** `--filter "FileWebHostTests|FileWebElementTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "FileWebHostTests|FileWebElementTests|FileViewerTests|HiddenBrowserTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: WebKit viewer with no network by default`.

### Task 10: Clickable paths in tool steps

**Files:**
- Create: `Sources/BismuthKit/Files/FileLinkURL.swift` (`FileLinkURL`, `LinkedToolText`)
- Modify: `Sources/BismuthKit/Chat/ToolBlockView.swift` (arguments text and `ToolResultText`),
  `Sources/BismuthKit/Chat/ChatUI.swift` (`linkedTexts` cache)
- Test: `Tests/BismuthKitTests/ToolStepLinksTests.swift`, run `ToolBlockViewTests`

**Interfaces — Consumes:** `FileLinkIndex` (Task 4), `FilesModel.links` and `reveal` (Task 6). **Produces:**
```swift
enum FileLinkURL {
    static let scheme = "bismuth-file"
    static func url(for itemID: String) -> URL
    static func itemID(from url: URL) -> String?   // nil for any other scheme
}
enum LinkedToolText {
    static let linkedTools: Set<String>    // read_file, run_shell, web_open, web_read, web_follow, web_search
    /// `text` with a link run per FileLink; read_file arguments prefer `pulledItem(for:)` (R7). Cached in
    /// ui.linkedTexts by "\(kind)-\(blockID)" and links.generation.
    @MainActor static func text(_ text: String, kind: String, blockID: String, toolName: String, ui: ChatUIState) -> AttributedString
}
// ToolResultText gains `let linksGeneration: Int` (in ==) and `let toolName: String`
```
Links are read only inside `if expanded`, so a collapsed step never observes `ui.files.links`. When `ToolResultText`
shows all of a long result, the text after `FileLinkIndex.scanLimit` is appended plain. The block's content carries
`.environment(\.openURL, OpenURLAction { url in … })` per R7.

- [ ] **Step 1: Write the failing tests:**
  - `shellResultLinksListedFile`: the step result `"wrote out.csv"` after the scan lands shows a link labelled
    `out.csv`. Clicking it gives `app.filesPanelOpen == true` and `ui.files.selection == "made:out.csv"`.
  - `readFileArgumentLinksPulledItem`: with `notes.txt` in both lists, clicking the argument's link selects
    `file:<work>/notes.txt`.
  - `webOpenAddressLinksPage`.
  - **Review Focus 1:** `unlistedPathIsPlain`: a result with `/etc/passwd` and `out.csv.bak` has no link element, and
    clicking that text changes nothing.
  - `collapsedStepHasNoLinksAndIsNotRebuilt`: the index changes while every step is collapsed, and
    `ToolBlockView.buildCount` is unchanged.
  - `mcpAndListDirectoryStepsHaveNoLinks`.
  - `otherURLsDiscarded`: the handler given `https://x.test` returns `.discarded`, and `ui.openURL` is not called.
- [ ] **Step 2: Run** `--filter ToolStepLinksTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** If MetalUI link runs cannot be clicked inside `BlockChrome`'s body, stop and report it to
  the MetalUI session.
- [ ] **Step 4: Run** `--filter "ToolStepLinksTests|ToolBlockViewTests|FilesStreamingTests|ComposerKeystrokeCostTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: clickable paths in tool steps`.

### Task 11: Adopt MetalUI G1 and G2

Runs once Task 1's requests have landed in MetalUI.

**Files:** Modify `Sources/BismuthKit/Files/FileViewer.swift` (`FileCard`, `FileCodeView`) and
`Sources/BismuthKit/Files/FileContent.swift`. Test: `Tests/BismuthKitTests/FileViewerTests.swift`.

- [ ] **Step 1: Write the failing tests:** `cardHasQuickLook` (a `Quick Look` button, `files-quick-look`, sets the
  preview binding to the file), `hugeTextOffersQuickLook`, `linkItemHasNoQuickLook`, and `codeBufferPreparedOffMain`
  (the loader returns the prepared contents, and the main-actor build is O(1)). Rerun `codeBufferBuildCost` and compare.
- [ ] **Step 2: Run** `--filter FileViewerTests`. Expected: FAIL.
- [ ] **Step 3: Implement** with the MetalUI APIs as landed.
- [ ] **Step 4: Run** `--filter "FileViewerTests|FilesStreamingTests|ComposerKeystrokeCostTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Files panel: Quick Look and off-main code buffers`.

### Task 12: Frame check while streaming with the pane open

**Files:** none changed.

- [ ] **Step 1: Prepare** a temp data folder. Its `settings.json` holds `{"filesPanel":{"open":true}}`, and its
  `Work/<chat>` folder holds 5,000 small files. Ask the main session before using the GPU.
- [ ] **Step 2: Run** the bundled app with `BISMUTH_DATA_DIR=<temp>`, `BISMUTH_FRAME_TIMING=1`,
  `BISMUTH_AUTOPILOT_MODEL=<a small model>`, `BISMUTH_AUTOPILOT_PROMPT` asking for a 600-word answer, and
  `BISMUTH_AUTOPILOT_QUIT=1`. Then run `bismuth-bench frames <temp>/frame-timing.json`.
  Expected: every `streaming #n` line says `over budget 0`. Do the same run with the pane closed, and compare p99.
- [ ] **Step 3: Add** both runs as JSON lines to the perf history file. Delete the temp folder and the dump. Kill only
  your own app process.

---

## Order

Task 1 first, so the MetalUI session works in parallel. Then Tasks 2, 3, 4 and 5 in parallel: they are pure, and Task 2
touches `DuplicateFiles`. Then Task 6. Then Task 7, followed by Tasks 8 and 10 in parallel (8 owns the viewer files,
10 owns `ToolBlockView`). Task 9 comes after Task 8. Task 11 runs when G1 and G2 land. Task 12 runs last. Then the
whole-branch review, the full suite through the lock, and a hands-on pass in the real app with a temp data folder: a
shell command writes files, a page is read, ⌥⌘F, clicking paths in steps, a hostile HTML file, a narrow window. Then
merge, and publish on the user's yes.
