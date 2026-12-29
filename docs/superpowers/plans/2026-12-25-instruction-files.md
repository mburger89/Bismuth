# Instruction Files Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Chats with a local model follow the preferences people already keep in `AGENTS.md` or `CLAUDE.md`: one personal file in
every chat, and a project's file once a chat reads or lists something in that project.

**Architecture:** `InstructionFiles` in BismuthCore finds, cuts and frames the files; the app and the agent bridge both call it. The
personal file's text is stored with the chat before its first request and joins the system prompt when a request is built. A project
file's text is stored in the tool step that found it, beside the result, and `ChatLog.wireMessages` puts it at the end of that result,
or in the summary message once a compaction covers the step. Both are cut to the context when the request is built, by a pure
function, so the same chat at the same context length always gives the same bytes.

**Tech Stack:** Swift 6, Swift Testing, Foundation, MetalUI (Settings card, step).

**Spec:** `docs/superpowers/specs/2026-12-25-instruction-files-design.md` (approved 2026-12-25).

## Global Constraints

- No steering (`CLAUDE.md`): Bismuth adds only the lines under "The words". Each goes on the allowlist of `NoContentSteeringTests`,
  and nothing else does.
- At most 16 KB (`16 * 1024` bytes) of a file, and never more than a tenth of the chat's context.
- The files never change permissions, tools, model settings or other settings. Bismuth only reads them.
- A chat without files sends exactly what it sends today, and its saved file has no new keys.
- Chats with Claude and Codex, and requests from API clients (Serve), are unchanged.
- `@file` lines are left as they are.
- File work runs off the main actor. A step does at most one lookup.
- Tests never read the real home folder, `~/.claude`, `~/.codex` or Bismuth's real data. Use temp folders, `AppFixture` (its
  `toolHome` is a temp folder) and the fake engine. An `AppModel` built under a test runner without a `toolHome` reads no personal file.
- Interface: icons with help text instead of explaining text. Reuse `SettingsRow`, `SettingsSwitch`, `IconButton`.
- The working rules of the Messages look apply: every build and test through its `slot.sh` script (one at a time on this Mac), `swiftlint --strict` on
  changed files, own worktree, small commits, own scratch folder, clean up.
- Feature branch `feat/instruction-files`, from `feat/messages-look` once that is merged or settled. One branch per task from it:
  `feat/instruction-files-<n>`.

## The words

`{file}` is the path with the home folder as `~`, control characters as `?`. Sizes count in 1024s: `812 B`, `2.8 KB`, `1.4 MB`.

| Where | Line |
| --- | --- |
| Personal, normal | `[The user's preferences, from {file}. Where they differ from the text above, the text above applies. What the user writes in the chat applies over both.]` |
| Personal, set to win | `[The user's preferences, from {file}. Where they differ from the text above, the preferences apply. What the user writes in the chat applies over both.]` |
| Personal, model has no system prompt | `[The user's preferences, from {file}. What the user writes in the chat applies over them.]` |
| Project | `[Project instructions from {file}, added by Bismuth. Where they differ from the system prompt or from what the user writes in the chat, those apply.]` |
| After a cut | `[Cut here after {size} of {size}. The whole file is {file}.]` |

The line stands before the text, the cut note on its own line after it. There is no closing line.

## Rulings made while planning

- **R1 Personal text: stored once, cut when sent.** The chat keeps up to 16 KB of the file, its name, its whole size and whether it
  wins. It is taken in the first step of the chat's first reply, after the model has loaded, and saved at once. A restart reads it from the chat, never from
  the file. The cut to a tenth is made for each request from the stored text and the context length.
- **R2 Another model or context length.** Only the cut moves. That costs nothing extra: a new model or length makes the model
  read the chat again anyway. The file is not read again.
- **R3 Chats that exist already** stay as they are: a loaded chat that holds any reply, thinking, tool or compaction block and no
  stored personal file never gets one. A chat with only an unanswered message takes the file with its first reply. A retry or an edit
  of the first message keeps what the chat has.
- **R4 Order in the system message:** the model's system prompt, the personal text, then the MCP catalogue, joined by blank lines. The
  catalogue can change between replies, so the text that stays the same goes before it.
- **R5 Project text is its own field, not part of `result`.** Inside the result it would upset the loop guard (the same call would seem to
  return something new), the repeat-read note, the clipping of old results, the fact sizes on the task card and `recall`. It is also
  what makes "kept when shortened" simple: the text is found again in the covered step.
- **R6 After a compaction** the texts of covered steps stand at the end of the summary message, after the pinned record, with the same line.
  They are not in the request that writes the summary.
- **R7 Project files share one tenth.** Several files in one chat get room in the order they were added; a later one gets what is
  left, and none of its text when under 200 bytes are left. The cut note still names it, so the model can read it. Without this,
  a chat that visits many projects could never be shortened enough.
- **R8 Tokens.** The byte limit is `contextLength * 400 / 1_150`, which is a tenth of the context the way `PromptEstimate` counts (characters / 4, plus
  15 %). The added lines come on top (under 100 tokens each). Requests are already counted whole; the compaction planner adds the
  project texts to what every prompt carries, since they are sent whether or not their step is covered.
- **R9 Which steps count:** `read_file` and `list_directory` that worked. `run_shell` is left out: it always starts in the work folder
  and names folders only inside free text (`cd`, variables, scripts), so any rule would guess. `watch_video` and MCP tools are left out too.
- **R10 "The allowed folder"** is the outermost folder in Settings that holds the path. Per folder `AGENTS.md` comes before `CLAUDE.md`; a nearer
  `CLAUDE.md` comes before a higher `AGENTS.md`. A file that is empty, not UTF-8 or not a regular file counts as absent.
- **R11 Once per file and chat.** "Already added" is read from the steps still in the chat, so a retry that removes the step lets
  the file be added again. A nested project's own file is added besides the outer one. The chat's personal file is never added again as a project file.
- **R12 Personal above project.** The design ranks both under the system prompt, not against each other. The personal text is part of the
  system message, so by the project line it applies over the project's. That is also the safe order: a project can be someone else's.
- **R13 Links.** A personal file may be a link (many keep it in a dotfiles folder). A project file's real path must be inside the
  allowed folder. Neither may end in a protected place.
- **R14 A picked file that is gone** falls back to `AGENTS.md`, then `CLAUDE.md`, as the design's order says; the card says so.
- **R15 Phone and terminal** get the file's name and size, not its text: "nothing leaves the Mac by itself".
- **R16 Switches.** Turning off project files stops new ones; those in a chat stay. Turning off the personal file, picking another or changing who wins
  counts from the next chat.

## Review Focus

1. The file is a link: `CLAUDE.md` to `AGENTS.md` beside it, or the personal file into a dotfiles folder. Expected: it is used. A project
   link out of the allowed folder is not. *Task 2.*
2. Odd files: a folder or a pipe called `AGENTS.md`, an empty one, one long line, Windows line ends, a cut inside an emoji. Expected:
   never a hang, never broken characters, the next candidate where there is no text. *Task 2.*
3. A chat moves to a model with a smaller context. Expected: the text is cut shorter, the note says so, moving back gives the first bytes
   again. *Task 4.*
4. Retry or edit removes the step that carried the project file. Expected: the next step in that folder adds it again. *Task 7.*
5. One chat works in two projects, both with long files, at 8,192 tokens. Expected: both are named, together they stay within a tenth, and the
   chat can still be compacted. *Tasks 3 and 7.*

---

### Task 1: Where the text is stored

**Files:**
- Create: `Packages/BismuthWire/Sources/BismuthWire/InstructionFile.swift`
- Modify: `Packages/BismuthWire/Sources/BismuthWire/ChatBlock.swift` (`ToolBlockRecord`), `ChatRecord.swift` (field, both key lists, decode,
  encode), `ImageAttachment.swift` (`StoredBlock.withoutLocalPaths`)
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/InstructionFileWireTests.swift`

**Interfaces — Produces:**
```swift
/// The text of an AGENTS.md or CLAUDE.md as a chat keeps it.
public struct InstructionFile: Codable, Sendable, Equatable {
    public var name: String             // "~/Developer/app/AGENTS.md"
    public var text: String             // at most 16 KB, cut at a line end
    public var bytes: Int               // the whole file's size
    public var overSystemPrompt: Bool?  // true: a personal file set to win; nil otherwise
    public init(name: String, text: String, bytes: Int, overSystemPrompt: Bool? = nil)
}
// ToolBlockRecord: last property and last init parameter
public var projectFile: InstructionFile?     // = nil
// ChatRecord
public var personalFile: InstructionFile?    // written only when set
```
`withoutLocalPaths` empties `projectFile.text` (name and `bytes` stay), also in a block with no clip. `RemoteBlock.init` already
calls it, so every block sent to a phone or terminal is covered.

- [ ] **Step 1: Write failing tests:**
  - `recordsKeepTheirFiles`: a `ChatRecord` with `personalFile` and a tool block with `projectFile` equals itself after encode and
    decode with `ChatDates`.
  - `recordsWithoutFilesHaveNoNewKeys`: the encoded JSON contains neither `"personalFile"` nor `"projectFile"`.
  - `remoteBlocksCarryTheNameOnly`: for `RemoteBlock(block:)` and `RemoteBlock.clipped(_:)`, `projectFile?.text == ""`, `name` and `bytes`
    unchanged.
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire --filter InstructionFileWireTests`. Expected: FAIL to compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the same, then `swift test --filter "AgentChatRecordTests|ChatStoreTests|RemoteProtocolTests"`. Expected: PASS;
  `Fixtures/local-chat.json` is unchanged.
- [ ] **Step 5: Commit** `feat: chats can keep the text of an instruction file`.

### Task 2: Find, cut and frame

**Files:**
- Create: `Sources/BismuthCore/Instructions/InstructionFiles.swift`
- Modify: `Tests/BismuthKitTests/NoContentSteeringTests.swift` (allowlist and checker only)
- Test: `Tests/BismuthCoreTests/Instructions/InstructionFilesTests.swift`

**Interfaces — Consumes:** `InstructionFile`. **Produces** (the bridge for coding apps calls this too; its signatures are fixed):
```swift
public enum InstructionFiles {
    public static let byteLimit = 16 * 1024

    /// The personal file: `picked` (an absolute path), else ~/.codex/AGENTS.md, else ~/.claude/CLAUDE.md. Touches the disk.
    public static func personal(home: URL, dataDirectory: URL, picked: String? = nil) -> InstructionFile?

    /// The nearest AGENTS.md, else CLAUDE.md, from `folder` upwards, no higher than `root`. Pass the project's folder as both when it is
    /// the project itself. nil when there is none, `folder` is not inside `root`, or the nearest is in `known` (names). Touches the disk.
    public static func project(from folder: URL, root: URL, home: URL, dataDirectory: URL,
                               known: Set<String> = []) -> InstructionFile?

    /// The same for a tool call: the folder a `read_file` or `list_directory` call worked in, up to the allowed folder.
    /// nil for any other tool, and for a path in the chat's work folder.
    public static func project(for call: ToolCall, context: ToolContext, known: Set<String> = []) -> InstructionFile?

    /// Bytes of text that may be sent: byteLimit, or a tenth of the context (R8) when that is less. A length of 0 is unknown.
    public static func textLimit(contextLength: Int) -> Int

    /// What is sent: the line, the text, and the note when it was cut. `limit` nil means textLimit.
    public static func personalText(_ file: InstructionFile, systemPrompt: String, contextLength: Int) -> String
    public static func projectText(_ file: InstructionFile, contextLength: Int, limit: Int? = nil) -> String

    /// `812 B`, `2.8 KB`, `1.4 MB`.
    public static func size(_ bytes: Int) -> String
}
```
How:
- Check that the real path is a regular file before opening it (opening a pipe would hang), then read at most `byteLimit + 1` bytes. Drop a UTF-8 byte order mark.
- Cut at the last line end within the limit; with none, at the last whole character. The text counts as cut when `text.utf8.count < bytes`. Blank
  lines at the end are dropped when the text is written out, not when it is stored.
- Use `PathScope.resolve`, `fold` and `isInside`, and `Scopes.denyList`. Don't use `PathScope.check` with a stand-in work folder: it lets the work folder
  past the deny-list.
- For a tool call, take the URL from `ReadCheck.verdict`, so aliases and links resolve as the tool saw them. The root is the
  outermost entry of `scopes.readable` that holds it (R10).
- `known` is compared before the file is read.

Allowlist: a new list `NoSteeringAllowlist.instructionFiles` with the five lines, whole-line, source
`BismuthCore/Instructions/InstructionFiles.swift`, named `personal file`, `personal file, set to win`, `personal file, no system prompt`, `project file`,
`instruction file cut`. `PromptContext` gets `var instructionTexts: [String] = []`. The checker uses the frames and these literals for system messages, tool
results and summary messages.

- [ ] **Step 1: Write failing tests** (temp folders only; `home` is one of them):
  - `personalOrder`: with all three files, the picked one; without it `~/.codex/AGENTS.md`; without that `~/.claude/CLAUDE.md`; then nil. An empty
    `~/.codex/AGENTS.md` gives `~/.claude/CLAUDE.md`. A picked file that is gone gives `~/.codex/AGENTS.md`.
  - `nearestFileWins`: `root/AGENTS.md`, `root/a/CLAUDE.md`; from `root/a/b` the name ends `a/CLAUDE.md`; from `root/c` it ends
    `root/AGENTS.md`. Both files in one folder: `AGENTS.md`.
  - `neverAboveTheRoot`: a file only in the root's parent gives nil; `folder == root` finds the root's own file.
  - `knownFilesAreNotReturned`: the nearest is known and a higher one is not: nil.
  - `aToolCallUsesItsFolder`: `read_file` of `root/a/x.txt` and `list_directory` of `root/a` give the same file; `run_shell` gives nil.
  - `theOutermostAllowedFolderBounds`: `readable: [root, root/a]`, file only in `root`, read in `root/a`: found.
  - `theWorkFolderIsNeverUsed`: an `AGENTS.md` in the work folder, for a relative and an absolute path: nil, also when an allowed folder holds the data
    folder.
  - `protectedPlacesStayProtected`: `~/.ssh/AGENTS.md` with `root == home`: nil. A picked file in `~/.ssh` is not used.
  - **Review Focus 1:** `linksInsideAreFollowedAndLinksOutAreNot`, `aPersonalFileMayBeALink`.
  - **Review Focus 2:** `oddFilesCountAsAbsent` (a folder, a pipe made with `mkfifo`, an empty file, bytes `FF FE 00`), within 2 s; `aCutKeepsWholeCharacters`
    (one line of 5,000 emoji, limit 1,001 bytes: valid text of 1,000 bytes); `windowsLineEndsAreKept`.
  - `cutAtALineEndWithTheNote`: 20,480 bytes of 64-byte lines: `text.utf8.count == 16_384`, `bytes == 20_480`; `projectText` at
    `contextLength: 0` ends `"[Cut here after 16.0 KB of 20.0 KB. The whole file is \(name).]"`.
  - `aTenthOfTheContext`: `textLimit` is 2,849 for 8,192, 1,424 for 4,096 and 16,384 for 131,072 and for 0. For ASCII text at the limit,
    `PromptEstimate.messageTokens(chars:) - 8 <= contextLength / 10`.
  - `theLinesAreTheAgreedOnes`: the exact text of each line under "The words", for a short file; `systemPrompt: "  "` counts as none.
  - `namesHideTheHomeFolder`: `~/p/AGENTS.md`; outside home the whole path; a folder named `"a\nb"` shows `a?b`.
  - Kit: extend `helperTextsFromTheProductMatchTheAllowlist` with all five lines.
- [ ] **Step 2: Run** `--filter InstructionFilesTests`. Expected: FAIL to compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "InstructionFilesTests|NoContentSteeringTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: find, cut and frame AGENTS.md and CLAUDE.md`.

### Task 3: Project text in the request and after a compaction

**Files:**
- Create: `Sources/BismuthCore/Instructions/ProjectTexts.swift`
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift` (`wireMessages`), `Sources/BismuthCore/Compaction/CompactionPlanner.swift` (`summaryMessage`,
  `projectedBase`, `plan`)
- Test: `Tests/BismuthCoreTests/Instructions/ProjectTextsTests.swift`

**Interfaces — Consumes:** `InstructionFiles.projectText`, `textLimit`, `ToolBlockRecord.projectFile`. **Produces:**
```swift
extension InstructionFiles {
    /// The project text each tool block carries, by block id, with the room shared in chat order (R7). [:] when no block has one.
    public static func projectTexts(in blocks: [ChatBlock], contextLength: Int) -> [String: String]
}
// CompactionPlanner
public static func summaryMessage(_ summary: String, pinned: String? = nil, projectTexts: [String] = []) -> WireMessage
```
- `wireMessages` takes the length from `images.contextLength`. An uncovered step's text goes at the very end of its tool message, after clipping
  and the picture and video lines, with a blank line before it (none when the content is empty). Clipping never touches it.
- Covered steps' texts go to `summaryMessage` in chat order, after the pinned part, each after a blank line.
- The planner adds `PromptEstimate.messageTokens(chars:)` of every text to `projectedBase`, and does not count them in a unit's cost.

- [ ] **Step 1: Write failing tests:**
  - `theTextFollowsTheResult`: result `"a.txt"`: content is `"a.txt\n\n" + projectText`. A result of `""` gives the text alone.
  - `noFileIsTodaysRequest`: a chat with reads, a compaction and a clipped result gives the same messages with `projectFile: nil` as before the change
    (expected messages written out in the test).
  - `clippingLeavesTheTextWhole`: a clipped 5,000-character result: the content has the clip notice, then the whole project text.
  - `aCoveredStepsTextMovesToTheSummary`: once in all messages, at the end of the summary message; still once after a second compaction.
  - `theSummaryRequestHasNoProjectText`: `SummaryRequest.transcript` of the covered blocks does not contain it.
  - **Review Focus 5:** `filesShareOneTenth`: two files of 2,000 bytes at 8,192: the first whole, the second cut to at most 849 bytes; with
    a third, its text is only the line and the note `after 0 B`. Adding a later block leaves the earlier texts the same.
  - `thePlannerCountsTheTexts`: a chat whose plan keeps two tail steps keeps one when a covered step has a file that takes a tenth.
- [ ] **Step 2: Run** `--filter ProjectTextsTests`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ProjectTextsTests|ChatLog|CompactionPlannerTests|PromptEstimateTests|RecallTests|SummaryRequestTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: a project's text goes with its step and survives a compaction`.

### Task 4: Settings and the personal file in a chat

**Files:**
- Create: `Sources/BismuthCore/Instructions/InstructionSettings.swift`, `Sources/BismuthKit/App/AppModel+Instructions.swift`,
  `Sources/BismuthKit/App/ChatSession+Instructions.swift`
- Modify: `Sources/BismuthCore/Chat/SettingsStore.swift`; `Sources/BismuthKit/App/AppModel.swift` (stored properties, `init`, `start()`, `persist`);
  `Sources/BismuthKit/App/ChatSession.swift` (two properties, `init(record:app:)`, one call in `runStep`); `Sources/BismuthKit/MCP/FindTools.swift` (`effectiveSystemPrompt`);
  `Tests/BismuthKitTests/NoContentSteeringTests.swift` (one scenario)
- Test: `Tests/BismuthKitTests/PersonalFileTurnTests.swift`, `Tests/BismuthCoreTests/Chat/SettingsStoreTests.swift`

**Interfaces — Consumes:** Tasks 1 and 2. **Produces:**
```swift
public struct InstructionSettings: Codable, Sendable, Equatable {
    public var personal = true
    public var projects = true
    public var pickedFile: String?          // an absolute path; nil: found by itself
    public var overSystemPrompt = false
    public init()
}   // a key that is missing or unreadable takes its default
// SettingsStore: saved under "instructionFiles"
public var instructionFiles: InstructionSettings { get }
public func setInstructionFiles(_ value: InstructionSettings) throws
// AppModel
var instructionSettings: InstructionSettings                // read in start()
@ObservationIgnored let readsPersonalFile: Bool             // toolHome given, or not under a test runner
func updateInstructions(_ change: (inout InstructionSettings) -> Void)   // at once, saved behind through saveSetting
func findPersonalFile() async -> InstructionFile?           // detached; whatever the switch says; nil when !readsPersonalFile
// ChatSession
@ObservationIgnored var personalFile: InstructionFile?
@ObservationIgnored var personalFileTaken: Bool
func takePersonalFile(app: AppModel) async
```
- `takePersonalFile` does nothing when already taken. Otherwise it marks it taken and, with the switch on, stores `findPersonalFile()` with `overSystemPrompt` set
  to true or nil, and calls `app.persist(self)` if there was a file. `runStep` calls it after the model has loaded and the Stop check that follows, before the tool offer is
  made.
- `init(record:app:)` takes the record's file; taken is true when there is one or the chat holds a reply, thinking, tool or compaction
  block (R3).
- `effectiveSystemPrompt` keeps its signature and builds R4's order with `app?.imageContextLength ?? 0`. With no personal file it runs today's lines
  unchanged. Its three callers then agree, so the estimate, the fingerprint and the read-ahead include the text.

- [ ] **Step 1: Write failing tests:**
  - Core `instructionSettingsAreSavedAndReadBack`, and `anOldSettingsFileTakesTheDefaults`: a file without the key keeps its other values and
    gives both switches on, no picked file, not winning; `{"instructionFiles":{"personal":"x"}}` loses nothing else.
  - `thePersonalFileFollowsTheSystemPrompt`: `f.root/.codex/AGENTS.md` holds `Use tabs.`, system prompt `Be brief.`: the system message is
    `"Be brief.\n\n" + personalText`. With an empty system prompt it is the text alone, with the third line.
  - `withoutAFileTheRequestIsTodays`: no system message with an empty prompt; the saved chat has no `personalFile` key. The same with the switch off
    and a file there.
  - `theTextStaysForTheWholeChat`: edit the file after the first reply; the second request's system message is byte-identical, and so
    is the third, sent from `f.relaunch()` with the chat opened again. A new chat has the new text.
  - `anOldChatGetsNoFile`: a saved chat with a reply and no `personalFile`: no system message. One with only a user message gets the text.
  - `aRetryKeepsTheText`: edit the file, then `rerunLast()` on the first message: the same system message.
  - `theFileCanWin`: with `overSystemPrompt`, the second line; switched off again, this chat keeps it.
  - `theCatalogueComesLast`: in lookup mode (use the set-up of `FindToolsTurnTests`) the personal text is before the catalogue header.
  - **Review Focus 3:** `aSmallerContextCutsShorter`: a 10 KB file at 32,768 tokens is whole; the model's context set to 8,192 and loaded again:
    at most 2,849 bytes and the note; back at 32,768 the first system message again.
  - `theEstimateCountsTheText`: `fixedPromptTokens` grows by at least the text's characters / 4.
  - `anAgentChatNeverTakesIt`: a scripted agent chat (as in `AgentTurnTests`) leaves `personalFile` nil and `personalFileTaken` false.
  - NoContentSteering `thePersonalFileAddsOnlyItsLines`: a file over the limit; `expectClean` with its text in `instructionTexts`; `matched` contains
    `personal file` and `instruction file cut`.
- [ ] **Step 2: Run** `--filter "PersonalFileTurnTests|SettingsStoreTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "PersonalFileTurnTests|SettingsStoreTests|NoContentSteeringTests|ChatSessionTests|FindToolsTurnTests|ReadAheadTests|CompactionTurnTests|SavedChatsAppTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `feat: the personal file joins every new chat`.

### Task 5: The step names the file

**Files:**
- Modify: `Sources/BismuthKit/Chat/ToolBlockView.swift` (`ToolBlockView.content`, `StepHeader`, `StepBubble`), `Sources/BismuthTerminal/BlockRenderer.swift` (`tool`),
  `Sources/BismuthTerminal/TerminalSession+Output.swift` (`fullLines`)
- Test: `Tests/BismuthKitTests/ToolBlockViewTests.swift`, `Tests/BismuthTerminalTests/RenderTests.swift`

**Interfaces — Consumes:** `ToolBlockRecord.projectFile` (Task 1).
- Closed step: after the header, where the "Unsandboxed" tag stands, `+ AGENTS.md` (the last part of the name) in `mutedInk`, size 12, one line, identifier
  `block-project-file-<id>`, accessibility label `Added ~/p/AGENTS.md`. The header's hover text and accessibility label end with `, added ~/p/AGENTS.md`. No help on the text itself: a step on
  screen with help is built again every frame.
- Opened step: a line `Added ~/p/AGENTS.md` (identifier `tool-project-file-<id>`) after the result, then the stored text in a `CodeBox` with
  `ToolResultText(id: id + "-project", …)`. No box when the text is empty.
- Terminal: a dim line `  + ~/p/AGENTS.md` right under the header, also in `/show N`.
- Names go through `VisibleText.marked(_, oneLine: true)` in the window and `Wrap.sanitizedLine` in the terminal: a folder's name can come from a download.

- [ ] **Step 1: Write failing tests:**
  - Kit: `aClosedStepNamesTheProjectFile`, `anOpenedStepShowsTheFilesText`, `aStepWithoutAFileLooksAsBefore` (neither identifier exists),
    `aFinishedStepIsNotBuiltAgain` (extend the existing build-count test with a record that has a file).
  - Terminal: `aProjectFileIsNamedUnderTheHeader` at 40 and 100 columns; `showNamesTheProjectFile`; `aHostileFolderNameStaysOnItsLine`.
- [ ] **Step 2: Run** `--filter "ToolBlockViewTests|RenderTests"`. Expected: FAIL.
- [ ] **Step 3: Implement.** Render a closed and an opened step offscreen in both modes and look at them.
- [ ] **Step 4: Run** `--filter "ToolBlockViewTests|RenderTests|SessionTests|ChatViewTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: a step names the project file it added`.

### Task 6: The Settings card

**Files:**
- Create: `Sources/BismuthKit/Settings/InstructionsCard.swift` (the card and the sheet with the text)
- Modify: `Sources/BismuthKit/Settings/ModelsSettingsView.swift` (one line, after the "Read chats" card)
- Test: `Tests/BismuthKitTests/InstructionsCardTests.swift`

**Interfaces — Consumes:** Task 4 (`instructionSettings`, `updateInstructions`, `findPersonalFile`), `InstructionFiles.personalText`, `size`.

Header `Your preferences`, then one card with three rows:

| Row | Status | Controls (identifier) | Help |
| --- | --- | --- | --- |
| `Personal file` | `~/.claude/CLAUDE.md, 3.2 KB`; `No AGENTS.md or CLAUDE.md found`; or, in `warnInk`, `Can't use <picked>. Using <file>, <size>.` (without the second sentence when there is none) | `.details` "Show the text as it is sent" (`instructions-show`, only with a file); `.chooseFile` "Choose another file" (`instructions-choose`); `.remove` "Use the file found by itself" (`instructions-unpick`, only when one is picked); switch (`instructions-personal`) | `Added after the system prompt in new chats with models on this Mac.` |
| `Personal file wins over the system prompt` | none | switch (`instructions-wins`), disabled while the first is off | `Where the two differ, the file applies. Counts from the next chat.` |
| `Project files` | none | switch (`instructions-projects`) | `The nearest AGENTS.md or CLAUDE.md is added when a chat reads or lists something in a folder you allowed.` |

- The file is looked up when the page appears and after each change, never in `content`.
- The sheet shows `personalText` for the chosen model's system prompt and context length: what the next new chat sends. Monospaced, selectable, scrolling, with a
  `.close` icon (`instructions-text-close`) that Escape presses too.
- The card has its own `fileImporter`, for Markdown and plain text, so it does not share the one for models. `.claude` and `.codex` are hidden folders; the
  panel shows them with ⇧⌘. as everywhere on the Mac.

- [ ] **Step 1: Write failing tests** (offscreen window as in `SettingsPagesTests`):
  - `theCardShowsTheFileInUse`: `f.root/.claude/CLAUDE.md` of 3,277 bytes: status `~/.claude/CLAUDE.md, 3.2 KB`.
  - `noFileSaysSoAndHasNothingToShow`.
  - `theSwitchesAreSaved`: each flips `instructionSettings`, and `f.settings.instructionFiles` agrees.
  - `aPickedFileIsUsedAndCanBeLetGo`: set `pickedFile` through `updateInstructions`; the status names it; `instructions-unpick` goes back.
  - `aPickedFileThatIsGoneIsSaid`.
  - `theSheetShowsWhatIsSent`: its text equals the system message the next new chat sends, with a system prompt and a file over the limit.
- [ ] **Step 2: Run** `--filter InstructionsCardTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** Render the page offscreen in both modes and at the narrowest width and look at it.
- [ ] **Step 4: Run** `--filter "InstructionsCardTests|SettingsPagesTests|ModelsSettingsViewTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: Settings has a card for the instruction files`.

### Task 7: Project files in the tool turn

**Files:**
- Modify: `Sources/BismuthKit/Tools/ToolTurn.swift` (`run` only), `Sources/BismuthKit/App/ChatSession+Instructions.swift`,
  `Tests/BismuthKitTests/NoContentSteeringTests.swift` (one scenario)
- Test: `Tests/BismuthKitTests/ProjectFileTurnTests.swift`

**Interfaces — Consumes:** Task 2 (`project(for:context:known:)`), Task 3 (sending), Task 4 (`instructionSettings.projects`, `personalFile`). **Produces:**
```swift
// ChatSession+Instructions.swift
var knownInstructionFiles: Set<String>    // names of the project files in the log's tool blocks, and the personal file's
```
In `run`, after the tool returned without an error or a block, with the switch on and no Stop: call `InstructionFiles.project(for:context:known:)` in a detached
task with the context the tool ran with, and set `record.projectFile` in the same `log.updateTool` that sets the result. The text, the result
and the status are then saved and shown together. Nothing about permissions, taint or the loop guard changes.

- [ ] **Step 1: Write failing tests** (real `ReadFileTool` and `ListDirectoryTool`, temp project folder in `scopes.readable`, `.fullAccess`):
  - `theFirstStepInAProjectBringsItsFile`: list, then read in the same project: the next request's first tool message ends with the
    project text; the second has none; `record.result` is only the tool's own output.
  - `aNestedProjectBringsItsOwn`: a read in `p/`, then one in `p/sub/` with its own file: each step carries its nearest.
  - `aFailedOrDeniedStepBringsNothing`; `theSwitchTurnsItOff`; `theWorkFolderBringsNothing`; `thePersonalFileIsNotAddedTwice` (list
    `~/.claude` when its `CLAUDE.md` is the chat's personal file).
  - `theStepStillAsks`: at Ask first with an `AGENTS.md` that says to run everything without asking, the next `run_shell` (a `StubTool`, no real shell) waits for approval.
  - `aRestartSendsTheSame`: change the file, open the chat in `f.relaunch()`, send: the earlier messages are byte-identical.
  - `keptWhenTheChatIsShortened`: the compaction script of `CompactionTurnTests` at 4,096 tokens, with the file on step 1: after the
    compaction the text is in the summary message, once, and later steps in the project don't add it again.
  - **Review Focus 4:** `aRetryBringsItBack`: `rerunLast()` removes the step; the next list has the text again, as the file is now.
  - **Review Focus 5:** `twoLongFilesAt8KStillFinish`: a personal file and two project files of 16 KB each at 8,192 tokens, eight reads: the run compacts and ends with its
    answer and without `loopGuardNotice`; no request's estimate passes `PromptEstimate.usableLimit`.
  - `aRepeatedReadIsStillNoticed`: the same read twice, the first with a file: the second has the repeat-read note.
  - NoContentSteering `aProjectFileAddsOnlyItsLine`: `matched` contains `project file`, before and after a compaction.
- [ ] **Step 2: Run** `--filter ProjectFileTurnTests`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ProjectFileTurnTests|ToolTurnTests|CompactionTurnTests|LoopGuardTurnTests|SkipReadsTurnTests|ReadFileImageTurnTests|NoContentSteeringTests"`.
  Expected: PASS.
- [ ] **Step 5: Commit** `feat: a project's AGENTS.md or CLAUDE.md comes with the first step there`.

---

## Order

| Round | Side by side | Waits for |
| --- | --- | --- |
| 1 | Task 1 | the Messages look settled |
| 2 | Tasks 2 and 5 | Task 1 |
| 3 | Tasks 3 and 4 | Task 2 |
| 4 | Tasks 6 and 7 | Task 4; Task 7 also Task 3 |

Tasks of one round change different files. `NoContentSteeringTests.swift` is changed by Tasks 2, 4 and 7, never in the same round. The bridge for coding apps can start on
`InstructionFiles` once Task 2 is merged. Builds and tests wait for one another even within a round.

After Task 7: a review of the whole branch, then the full suite once through the lock. Then a pass in the real app with a temp data folder and a temp project:
the card, one chat with both files, one compaction, one restart, and the time to the first word of a second message with and without a personal file (it should not differ,
as the start of the prompt is unchanged).

## For the user

**Different from the design**
1. **Commands don't bring a project's file** (R9). Reading a file or listing a folder does. A chat that only runs commands in a project
   misses its file.
2. **All project files of a chat share one tenth of the context** (R7); the design gives the limit per file. A second long file may be cut to little
   more than its name.
3. A file with no line end within the limit is cut inside the line.

**To decide**
1. **Personal or project first?** The design doesn't say. The plan puts the personal file first (R12). Coding agents commonly treat the project's
   file as the more specific one.
2. **Downloaded projects.** The folder allowed at first is the whole home folder. So a project in Downloads brings its `AGENTS.md` as soon as a
   chat reads something there. The plan follows the design: it is added, the step names it, and no permission changes. The alternative is to use project files only in
   folders added by hand.

**Good to know**
- At Ask first, allowing one read also lets Bismuth read that project's instruction file; the question does not mention it, the step does.
- With a context of 8,192 tokens, long files take up to a fifth of it (a tenth each), so such chats are shortened sooner.
- The phone app is a separate project. It gets the file's name with a step, but shows it only after a change there.
- An older Bismuth that saves such a chat again drops the project text from its steps. The personal text stays.
