# The Messages Look: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bismuth's islands show the approved "9 Messages" screens: bubbles, a grouped chat list, and icons with help text.

**Architecture:** The existing views are restyled in place, one area per task; models, actions and accessibility identifiers stay. New stored data is
limited to message times and thinking durations. Lists and previews are worked out in pure functions with tests of their own.

**Tech stack:** Swift 6, MetalUI, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-25-messages-look-design.md`, with the Sketch document "bismuth ui" for sizes and positions. Limits:
`docs/superpowers/specs/2026-12-25-agent-limits-design.md`.

## Global Constraints

- The Sketch frame named in a task decides sizes, spacing and icons; the spec's colour table decides colours. The app uses the system font.
- Every icon button has a help text and an accessibility label with the same words. Every action can be reached without the pointer.
- Accessibility identifiers stay as they are; a control that moves keeps its identifier. No action of today is removed.
- Exact copy: "Needs you", "Working", "Idle", "Queued, not sent yet", "3 queued, not sent yet" (any count from 2), "Waiting for your OK", "Leaves this Mac", "Shortened", "Answer again",
  "Show the summary", "Steering…", "Stopping…".
- Nothing sent to a model changes. `NoContentSteeringTests` passes unchanged.
- No figure is guessed: a missing time, duration, percentage or limit shows nothing.
- `ComposerKeystrokeCostTests` keeps its limit. A streamed word redraws only the last bubble. Hover state lives in the row it belongs to.
- Text contrast is at least 4.5:1 for every pair used, dark and light, glass on and off.
- Tests use temp folders, `MemorySecretStore` and `ScriptedPtySpawner`; never the real Keychain, home folder, config files or logins.
- Work on `feat/messages-look` in `Developer/worktrees/bismuth/messages-look`. Builds with `-j 2` while another session holds the shared lock. MetalUI gaps are reported, not worked around.
- No merge, publish or message on the user's subscriptions without the user's yes. Everything made for testing is deleted when read.

## Review Focus

1. **A chat from an older version** (no times, no thinking durations): opens, shows neither, and is not rewritten just by opening it. (Tasks 2, 5)
2. **A narrow window or a very long title, model name or path:** Stop, "Full access" and "Sandbox off" stay visible and nothing overlaps. (Tasks 3, 9)
3. **Keyboard and VoiceOver only:** stopping a background chat, removing a queued message, reading the context and a setting's explanation all work. (Tasks 3, 6, 8)
4. **A chat changes group while the user points at it or searches** (a reply ends, an approval arrives): the selection stays, and a click never hits another chat. (Task 3)
5. **A queue with pictures, a long text, or an item taken on the phone:** each shows its state, and only that item is acted on. (Task 6)

## Files

| File | Holds |
|---|---|
| `Support/Theme.swift` | the new colour values |
| `Support/IconButton.swift`, `Support/HelpWords.swift` | the icon button; each icon with its words, in one place |
| `Support/Ring.swift`, `Chat/Bubble.swift`, `Settings/SettingsCard.swift` | ring; bubble shape and runs; card, row, tab strip |
| `App/ChatGroups.swift`, `App/ChatRowText.swift` | grouping; second line and time of a row |
| `Chat/StepChip.swift`, `Chat/TimeMarks.swift` | chips; where a time stands |
| `App/AgentLimits.swift` | limits as values, colour level, names |

Paths are under `Sources/BismuthKit/`.

---

### Task 1: Colours and shared pieces

**Sketch:** "Icons and help text", both modes.
**Files:** create `IconButton.swift`, `HelpWords.swift`, `Ring.swift`, `Bubble.swift`; modify `Theme.swift`; test `ThemeContrastTests.swift`, `SharedPiecesTests.swift`.

**Produces:**
- `struct IconButton: Component { init(_ icon: HelpIcon, help: String? = nil, id: String, action: @escaping @MainActor () -> Void) }`, 28×28, own hover fill
- `enum HelpIcon: CaseIterable { var symbol: String; var words: String }`
- `struct Ring: Component { init(percent: Int, level: ContextLevel) }`
- `enum BubbleSide { case sent, reply }`; `struct BubbleShape { static func radii(_ side: BubbleSide, lastOfRun: Bool) -> RectangleCornerRadii }`
- colours `accentFill, onAccent, bubbleFill, buttonFill, codeFill, track, stepCyan, stepPink, stepYellow, stepGreen, stepOrange, stepRed`

- [ ] Write the first numbers down before anything changes: the measurement in Task 11, on master, saved in the plan's workspace. Heavy: ask the main session for a go first.
- [ ] Failing tests: every text and fill pair of the spec's table is at least 4.5:1 (glass on and off); `BubbleShape.radii(.sent, lastOfRun: true)` is 18 with bottom trailing 5, `.reply` with bottom leading 5, and
  18 everywhere when not last; every `HelpIcon` has words, and no two icons share a symbol unless listed on purpose.
- [ ] Implement; existing tokens take the new values so the whole app changes colour at once.
- [ ] `swift test --filter BismuthKitTests` passes. Commit.

### Task 2: Message times, thinking durations and previews

**Files:** modify `ChatRecord.swift` (BismuthWire), `ChatLog.swift`, `ChatStore.swift`, `ChatSummary`; test in the matching test files.

**Produces:**
- `ChatRecord.times: [String: Date]?`, `ChatRecord.thinkingSeconds: [String: Double]?` (new optional top-level keys, left out when empty)
- `ChatLog.times`, `ChatLog.thinkingSeconds`, with an injectable clock `now: () -> Date`
- `ChatSummary.preview: String` (last words of the last reply or message, one line, at most 120 characters, no Markdown marks)
- `ChatStore.search(_:) -> [ChatSummary]` fills `ChatSummary.match: SearchMatch?`; `struct SearchMatch { var text: String; var range: Range<Int> }`

- [ ] Failing tests: a sent message and a reply get their times; thinking gets its duration once, when it ends; both survive save and load; cutting a chat back drops them; an old file loads with nil and opening it
  leaves the file's bytes alone; a preview of a reply that is only code or a picture is sensible; a match near the start and end of a long text is cut with "…" and its range marks exactly the match, also with
  accents and emoji.
- [ ] Implement. The phone's protocol version does not change.
- [ ] `swift test` for Wire, Core and Kit passes. Commit.

### Task 3: Title bar and chat list

**Sketch:** "Working", "Stop a chat", "Another chat needs you", "Search", "New chat".
**Files:** create `ChatGroups.swift`, `ChatRowText.swift`; modify `SidebarView.swift`, `TitleIsland.swift`, `RootView.swift`, `AppModel.swift`; test `ChatGroupsTests.swift`, `ChatRowTextTests.swift`, `AppShellTests.swift`,
`TitleIslandTests.swift`.

**Consumes:** `preview`, `match` (Task 2), `IconButton`, `Ring` (Task 1).
**Produces:** `ChatGroups.groups(_ chats: [ChatSummary], states: [UUID: ChatRowState]) -> [ChatGroup]`; `ChatRowState` gains `.waiting(for: String?)`; `ChatRowText.line(...)`, `ChatRowText.time(_ date: Date, now: Date, calendar: Calendar, locale: Locale)`.

- [ ] Failing tests: groups in order, empty ones left out, newest first; a waiting chat is in Working; the line for each state; "3 of 4" only with a plan; times today, this week, this year, another year; selection kept when a chat changes
  group; Stop through the context menu and accessibility action; ⌘F opens search and Esc closes it and restores the list; at 640 points wide with long names, Stop, Full access and Sandbox off are fully inside the title bar.
- [ ] Implement. The title follows the divider. The gear moves to the bottom left; `open-settings`, `new-chat` and `chat-search` keep their identifiers.
- [ ] Tests pass. Screenshots of the five frames, dark and light, beside the Sketch frames. Commit.

### Task 4: Bubbles

**Sketch:** the first "9 Messages" frame, "Older chat, paused", "New chat".
**Files:** create `TimeMarks.swift`; modify `ChatView.swift`, `ChatBlockViews.swift`, `TranscriptRows.swift`, `MarkdownText.swift`, `CompactionDivider.swift`, `AnswerImageView.swift`; test `ChatViewTests.swift`, `TimeMarksTests.swift`.

**Produces:** `TimeMarks.rows(_ blocks: [ChatBlock], times: [String: Date]) -> Set<String>` (block ids with a time above); `TranscriptRow.time(id:date:)`.

- [ ] Failing tests: a time above the first message and after 15 minutes, none at 14:59, none for messages without a time; the last bubble of a run has the small corner; a streamed word rebuilds one row (`buildCount`); Edit shows on hover and through an
  accessibility action, and not during a reply; "Answer again" only under the last reply; "Shortened" with its summary; Continue and Stop in a paused chat.
- [ ] Implement. Replies are at most 520 wide and narrower when the window is. Copy on code uses `IconButton`.
- [ ] Tests pass. Screenshots beside Sketch. Commit.

### Task 5: Thinking, steps, approvals and the task card

**Sketch:** "Thinking", "Step open", "Working", the first frame's approval bubble.
**Files:** create `StepChip.swift`; modify `ToolBlockView.swift`, `BlockChrome.swift`, `BlockStyle.swift`, `TaskCardView.swift`, `WorkingRow.swift`; test `ToolBlockViewTests.swift`, `TaskCardViewTests.swift`, `WorkingRowTests.swift`.

**Produces:** `StepChip.words(_ record: ToolBlockRecord) -> (icon: String, text: String, kind: StepKind)`.

- [ ] Failing tests: chip words for each built-in tool and an MCP tool, running, done, failed and denied; a chip with no duration for old thinking; neighbouring chips share a line and wrap; an opened step shows arguments, result, "Show all", "Unsandboxed" and the
  picture switch as today; the three approval buttons call what they call today; the closed task card is a chip with "3 of 4", opened it still edits, clears and undoes, and Esc closes it.
- [ ] Implement.
- [ ] Tests pass. Screenshots beside Sketch. Commit.

### Task 6: Message box and queue

**Sketch:** "Context details", "Working", "Several queued", "Help text".
**Files:** modify `ComposerView.swift`, `QueueList.swift`, `TranscriptRows.swift`, `ChatView.swift`; replace `StatusLine.swift` with `ContextRing.swift`; test `ComposerQueueTests.swift`, `ComposerKeystrokeCostTests.swift`, `StatusLineViewTests.swift`.

**Consumes:** `Ring`, `IconButton`, `BubbleShape`. **Produces:** `TranscriptRow.queued(QueuedMessage)`, `TranscriptRow.queueLabel(Int)`; `QueueWords.label(count: Int) -> String`.

- [ ] Failing tests: label for 1, 2 and 12; rows in order after the last block and the working row; Edit, Steer and Remove act on their own item; Send instead of Steer when idle; no Steer for an agent that can't; "Steering…" and
  "Editing on iPhone" replace the icons; the round button is Send with text and Stop without during a reply, and dimmed while stopping; ring colour at 69, 70, 84, 85; no ring without a figure; its details open by pointer, click and keyboard;
  queueing keeps the chat at the bottom when it was there, and doesn't move it when the user scrolled up.
- [ ] Implement. Paste, drop, slash commands, attachments and notices keep working and take the new colours.
- [ ] Tests pass, the keystroke limit among them. Screenshots beside Sketch. Commit.

### Task 7: Model picker, model settings and small windows

**Sketch:** "Models", "Models with Claude and Codex".
**Files:** modify `ModelPickerView.swift`, `FitBadge.swift`, `ModelSettingsView.swift`, `UpdateBanner`, the raise-limit sheet and the picture and clip sheets; tests beside them.

- [ ] Failing tests: Claude and Codex rows have the cloud with "Leaves this Mac" as help and accessibility text; the reason for a model that doesn't fit stays visible; the × and Esc close it as today.
- [ ] Implement. Model settings and the sheets take the card style; they were not drawn.
- [ ] Tests pass. Screenshots. Commit.

### Task 8: Settings frame and the simple pages

**Sketch:** Settings row: Models, Claude and Codex (both), Serve, Phone, Appearance, Updates.
**Files:** create `SettingsCard.swift`; modify `SettingsWindow.swift` and those pages; test `SettingsWindowTests.swift` and each page's tests.

**Produces:** `SettingsCard`, `SettingsRow(title: String, status: String? = nil, help: String? = nil, control:)`, `SettingsTabs`.

- [ ] Failing tests: icon tabs with help, name on the open one, arrow keys, and all tabs reachable at 420 wide; every explanation shown today is the help and accessibility hint of its row (a list of the old texts, checked one by one); "Leaves this Mac" and
  the missing folder line are visible text.
- [ ] Implement. No Pictures tab yet.
- [ ] Tests pass. Screenshots beside Sketch. Commit.

### Task 9: Permissions, MCP servers and their sheets

**Sketch:** Settings row: Permissions, MCP servers; the four "Settings sheet" frames.
**Files:** modify `PermissionsSettingsView.swift`, `MCPSettingsView.swift`, `MCPServerEditor.swift`, `MCPPasteSheet.swift`, `CommandLineInstallRow.swift`; tests beside them.

- [ ] Failing tests: "Never reachable" lists all its entries on request; Secret and Mark as safe are switches to VoiceOver with their state; a failed server shows its reason and "Unsandboxed" as text; a long path or server name never pushes the
  controls out at 420 wide; the sheets save, cancel and refuse as today.
- [ ] Implement.
- [ ] Tests pass. Screenshots beside Sketch. Commit.

### Task 10: Limits for Claude and Codex

**Sketch:** "Claude limits", "Claude limit reached", "Settings, Claude and Codex".
**Files:** create `AgentLimits.swift`; modify `CodexWire.swift`, `CodexConversation.swift`, `ClaudeWire.swift`, `ClaudeConversation.swift`, `AppModel+Agents.swift`, `ChatSession+Agent.swift`, `ContextRing.swift`, `AgentsSettingsView.swift`; tests with `BismuthFakeAgent`.

**Produces:** `struct AgentLimit: Equatable, Sendable { var name: String; var percent: Int?; var resetsAt: Date? }`; `AgentLimits.merge(_ full: [AgentLimit], update: [AgentLimit])`; `AgentLimits.fullest(_:) -> AgentLimit?`.

- [ ] Codex, failing tests: names from the window length (300 minutes is "5-hour limit", 10080 is "Weekly limit", others by hours or days); a partial update keeps the other window; nothing reported shows nothing, not 0 %; a passed reset time drops the figure; the limit
  line says which limit and when it starts again.
- [ ] Implement for Codex. For Claude read `resetsAt` and `utilization` from `rate_limit_event` when they are there.
- [ ] **Stop: ask the user** before `/usage` is tried once on their account. With a yes, note whether it uses allowance or leaves a history entry, then build it or leave it out. The rest of the plan doesn't wait for this.
- [ ] Tests pass. Commit.

### Task 11: Compare, measure, hand over

- [ ] Every Sketch frame of the two rows (without the two picture ones) beside the app, dark and light, glass on and off. Differences are fixed or listed.
- [ ] Measure as in Task 1, with the same chat of 2,000 blocks: scrolling frame times, a streaming reply, a keystroke, start time, memory; three runs each, nothing else heavy running. Compare with the first numbers.
- [ ] Hands-on in the built app: a local chat with tools, an approval, a queue of three, search, a background chat stopped by keyboard, VoiceOver through the list and the message box.
- [ ] All test suites pass. The iPhone app and the terminal client still work with it.
- [ ] Update `docs/future-features.md`; delete screenshots, builds and test chats. Ask the user before merging.
