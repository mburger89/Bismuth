# Chats with Claude and Codex: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Chat with Claude or Codex in Bismuth on the user's own subscription, through the programs they installed.

**Architecture:** A new module `BismuthAgents` starts the program, speaks its protocol and turns everything into one kind of event. `ChatSession` gets a
second reply path that applies those events to the same log; it never touches the engine. Which side a chat is on is stored per chat.

**Tech stack:** Swift 6, MetalUI, Swift Testing. Bismuth's own `ServerProcess`, `JSONRPCConnection`, `NDJSONLineDecoder` and `LoginPath` (BismuthCore) do the
process and JSON work, so nothing is copied from Alloy except knowledge of the message formats and the idea of its scripted fake agent.

**Spec:** `docs/superpowers/specs/2026-12-24-agent-chats-design.md`. Its section "Change after the first real messages" wins over the older text.

## Global Constraints

- Local chats stay exactly as they are: same files on disk, same speed, memory and start time. With the switch off, nothing is looked up or started.
- Bismuth never reads, stores, copies or logs a login, and never logs message text.
- Tests never start `claude`, `codex` or `codex-acp`, never use the network, the real home folder, `~/.claude`, `~/.codex`, the Keychain or a login shell. They use
  temp folders and `BismuthFakeAgent`.
- New text sent to a model goes into the allowlist of `NoContentSteeringTests`, and only text that makes the app work.
- Only `PATH` is taken from the login shell. The child's environment is exactly `PATH`, `HOME`, `USER`, `TMPDIR`, `LANG`, `ProcessSweep.variable`, plus what a task names.
- Allowed tools in this version: Claude `WebSearch`, `WebFetch`; Codex web search. Any other tool that starts ends the reply, except a refused file edit.
- Exact copy, from the spec: "Online, on your account", "Leaves this Mac", "Claude Code isn't installed. See Settings.", "Claude Code isn't signed in. Run `claude auth login` in
  Terminal.", "Couldn't reach Anthropic. Check your connection.", "Codex stopped unexpectedly. Send again to restart it.", "Codex isn't starting. macOS may be waiting for you
  to allow it.", "Codex tried to use a tool that isn't allowed in chats, so the reply was stopped.", "Claude can't watch videos.", "This chat belongs to Claude. Start a new chat to use a local model."
  Names swap (Claude/Codex, Anthropic/OpenAI, Claude Code/Codex).
- Work in `Developer/worktrees/bismuth/agent-chats`, branch `feat/agent-chats`. Builds with `-j 2` while another session holds the shared lock. No model is loaded by any task except the
  measurement in Task 10, which takes the lock.
- MetalUI gaps are reported, not worked around.

## Review Focus

1. **A message starting with `/`** ("/logout", " /compact", "/usr/bin is a folder"): the agent gets it as text and runs nothing. (Tasks 2, 8)
2. **A chat that ends up on the wrong side** (the local model switched, the phone picks a model, the switch turned off mid-chat): a message never goes online from a local chat,
   nor to a local model from an agent chat. (Tasks 4, 5, 7)
3. **Closing the window, deleting the chat or quitting while an answer is being written:** the partial text is kept (not for a delete) and no program is left running. (Tasks 2, 5)
4. **An answer that contains `<think>`, `<tool_call>` or a long repeated line:** shown as written; the local models' parsers never see it. (Task 3)
5. **The usage limit is reached, or the login expired, in the middle of a chat:** one plain line, the message stays and can be sent again. (Tasks 2, 5, 8)

## Files

| File | Holds |
|---|---|
| `Sources/BismuthAgents/AgentTypes.swift` | events, messages, failures, `AgentConversation` |
| `Sources/BismuthAgents/AgentLauncher.swift` | finding programs, folders, environment |
| `Sources/BismuthAgents/ToolGuard.swift` | the list of allowed tools |
| `Sources/BismuthAgents/Claude/ClaudeWire.swift`, `ClaudeConversation.swift` | Claude's lines, and its process |
| `Sources/BismuthAgents/Codex/CodexHome.swift`, `ACPWire.swift`, `CodexConversation.swift` | Codex's folder, protocol, process |
| `Sources/BismuthFakeAgent/main.swift` | plays a script of lines, for tests |
| `Packages/BismuthWire/.../ChatAgent.swift` | which agent a chat belongs to (stored) |
| `Sources/BismuthKit/App/AppModel+Agents.swift` | switch, status, picker rows, choosing |
| `Sources/BismuthKit/App/ChatSession+Agent.swift` | the reply path |
| `Sources/BismuthKit/Settings/AgentsSettingsView.swift` | the Settings page |
| `scripts/check-agent-limits.py` | the fake-server measurement |

---

### Task 1: Types, launcher, guard and the fake agent

**Files:** Create `AgentTypes.swift`, `AgentLauncher.swift`, `ToolGuard.swift`, `Sources/BismuthFakeAgent/main.swift`, `Tests/BismuthAgentsTests/{AgentLauncherTests,ToolGuardTests,AgentFixture}.swift`. Modify `Package.swift` (targets
`BismuthAgents` → `BismuthCore`; `BismuthFakeAgent` → `BismuthCore`; test target; `BismuthKit` depends on `BismuthAgents`), `BismuthPaths.swift`.

**Produces:**

```swift
public enum AgentKind: String, Codable, Sendable, CaseIterable { case claude, codex }   // in BismuthWire/ChatAgent.swift
extension AgentKind { var name: String /* Claude, Codex */; var programName: String /* Claude Code, Codex */; var company: String /* Anthropic, OpenAI */ }

public struct AgentPicture: Sendable, Equatable { public var mediaType: String; public var data: Data }
public struct AgentMessage: Sendable, Equatable { public var text: String; public var pictures: [AgentPicture] }
public struct AgentModel: Codable, Sendable, Equatable { public var id: String; public var name: String }

public enum AgentEvent: Sendable, Equatable {
    case session(String)                                  // the id to resume with; before any text
    case models([AgentModel])
    case text(String), thinking(String)
    case toolStarted(id: String, name: String, input: [String: JSONValue])
    case toolFinished(id: String, result: String, failed: Bool)
    case refused(tool: String)                            // a permission request Bismuth said no to
    case finished
    case stopped
    case failed(AgentFailure)
}
public enum AgentFailure: Error, Sendable, Equatable {
    case notInstalled, notSignedIn, sessionGone, offline, notStarting, crashed, silent
    case limit(String), forbiddenTool(String), other(String)
    public func line(_ kind: AgentKind) -> String
}
public protocol AgentConversation: Actor {
    /// Ends with exactly one of finished, stopped, failed.
    func send(_ message: AgentMessage) -> AsyncStream<AgentEvent>
    /// False when it can't join the running reply.
    func steer(_ message: AgentMessage) async -> Bool
    func stop() async
    /// Ends the program and waits for it (terminate, then kill after 2 s).
    func close() async
}
public struct AgentTiming: Sendable { public var idle: Duration = .seconds(300), silent: Duration = .seconds(600), starting: Duration = .seconds(20) }

public struct AgentLauncher: Sendable {
    public init(dataDirectory: URL, home: URL, loginPath: @escaping @Sendable () async -> String = { await LoginPath.current() })
    public func locate(_ kind: AgentKind) async -> String?          // "claude" / "codex-acp" on the PATH
    public func environment() async -> [String: String]
    public func workFolder(_ kind: AgentKind) throws -> URL         // <data>/Agents/<kind>/work, 0700, made if missing
}
public struct ToolGuard: Sendable { public init(kind: AgentKind); public func allows(_ tool: String) -> Bool }
public enum AgentText { public static func plain(_ text: String) -> String }
```

`AgentText.plain` puts U+200B in front when the text, trimmed, starts with `/`; otherwise it returns the text unchanged. (Measured 2026-12-25: Claude Code
runs or refuses `/context` even with `--disable-slash-commands`, and codex-acp trims before it looks for `/`.) `ToolGuard`'s list is one value, so a later MCP tool can be added.

The fake agent reads `BISMUTH_FAKE_SCRIPT`, one JSON step per line: `{"expect":"<text the next line must contain>"}`, `{"expectMethod":"x"}` (remembers the id for `"$id"`), `{"send":{…}}`, `{"raw":"half a line"}`, `{"sleep":ms}`,
`{"stderr":"…"}`, `{"ignoreSignals":true}`, `{"hang":true}`, `{"exit":n}`; writes each received line to `BISMUTH_FAKE_LOG`, its arguments and environment names to `BISMUTH_FAKE_LOG.args`; and leaves when its parent is gone.

- [ ] **Step 1: Failing tests.** `locatesOnTheGivenPathOnly`; `environmentHoldsNothingElse` (keys equal the constraint's list, with `ANTHROPIC_API_KEY` set in the test process and absent from the result); `workFolderIsPrivate` (0700);
  `guardAllowsOnlyWeb` (Claude: `WebSearch`, `WebFetch` true; `Bash`, `Read`, `Edit`, `Task`, `""` false); `slashIsPlainText` (`"/logout"`, `"  /logout"`, `"\n/x"` get the prefix; `"a /b"`, `"hi"` don't);
  `failureLines` (every line of the constraint list for both agents).
- [ ] **Step 2:** `swift test --filter BismuthAgentsTests` fails to build.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same command passes.
- [ ] **Step 5:** Commit `feat: agent types, launcher and a scripted fake agent`.

### Task 2: Claude

**Files:** Create `ClaudeWire.swift`, `ClaudeConversation.swift`, `Tests/BismuthAgentsTests/{ClaudeWireTests,ClaudeConversationTests}.swift`, recorded lines under `Tests/BismuthAgentsTests/Scripts/`.

**Produces:**

```swift
public struct ClaudeSetup: Sendable { public var model: String; public var session: UUID; public var resume: Bool; public var webSearch: Bool; public var mcpServers: [String: JSONValue] = [:]
    public func arguments() -> [String] }
public actor ClaudeConversation: AgentConversation { public init(setup: ClaudeSetup, launcher: AgentLauncher, timing: AgentTiming = .init()) }
public enum ClaudeStatus { public static func signedIn(launcher: AgentLauncher) async -> Bool? }   // `claude auth status`, JSON field loggedIn; nil when it can't tell within 10 s
```

Exact arguments: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --safe-mode --strict-mcp-config --disable-slash-commands --thinking-display summarized
--permission-prompt-tool stdio --tools WebSearch,WebFetch --allowedTools WebSearch,WebFetch --model <model> --system-prompt "You are chatting with someone in a Mac app. Your answers are shown as Markdown."`, then
`--session-id <id>` or `--resume <id>`. Web search off: `--tools ""` and no `--allowedTools`.

Wire: in, `system/init` (session id; its `tools` list is checked with `ToolGuard` before anything else, unknown → `forbiddenTool`), `stream_event` text and thinking deltas, `assistant` tool_use blocks, `user` tool_result, `control_request/can_use_tool` (always
answered `deny`, message "Not available in this chat."), `rate_limit_event`, `result`. Out, `user` with text and base64 pictures, `control_request/interrupt`. Text already streamed is not repeated from the whole `assistant` message.
The program starts at the first `send`, stays for `timing.idle` after a reply, then closes; the next `send` starts it with `--resume`.

- [ ] **Step 1: Failing wire tests:** `argumentsAreExact` (both web settings, new and resume); `decodesDeltas`; `halfALineIsKept`; `unknownLinesAreIgnored`; `writesPicturesAsBase64`.
- [ ] **Step 2: Failing conversation tests** against the fake: `answersInOrder` (session, thinking, text, finished); `secondMessageUsesTheSameProgram`; `resumesAfterIdle` (idle 50 ms; the second start has `--resume`); `slashArrivesAsText` (the log holds U+200B before `/logout`);
  `aForbiddenToolEndsTheReply` (`Bash` tool_use → `forbiddenTool`, program gone); `aForbiddenToolInTheListEndsTheReply` (init lists `Bash`); `permissionIsRefused` (a deny line in the log); `stopWhileStarting`, `stopWhileWriting`, `stopTwice` (each ends `stopped`, the program can answer again or is gone);
  `steerJoinsTheReply`; `limitTextIsKept` (result error with limit text → `limit` with that text); `notSignedIn`; `resumeOfAMissingSession` → `sessionGone`; `offline`; `crashMidAnswer` → `crashed` after the partial text; `silentProgram` (silent 100 ms); `neverStarts` (starting 100 ms → `notStarting`);
  `closeKillsAStubbornProgram` (ignores signals; gone within 3 s).
- [ ] **Step 3:** `swift test --filter BismuthAgentsTests` fails. **Step 4:** Implement. **Step 5:** Passes, run 3 times. **Step 6:** Commit `feat: talk to Claude Code`.

### Task 3: The chat file and the log

**Files:** Create `ChatAgent.swift` (BismuthWire). Modify `ChatRecord.swift`, `ChatSummary` (add `agent: AgentKind?`), `ChatStore.swift`, `ChatLog.swift`. Create `Sources/BismuthCore/Chat/ChatTranscript.swift`. Tests in `BismuthCoreTests`: `AgentChatRecordTests`, `AgentLogTests`, `ChatTranscriptTests`.

**Produces:**

```swift
public struct ChatAgent: Codable, Sendable, Equatable { public var kind: AgentKind; public var model: String; public var modelName: String; public var session: String?
    public var title: String  /* "Claude Opus", "Codex" */ }
// ChatRecord: public var agent: ChatAgent?
// ChatLog:
public mutating func beginAgentReply(modelName: String)
public mutating func applyAgentText(_ piece: String)
public mutating func applyAgentThinking(_ piece: String)
// ends with the existing finishReply(nil, stoppedText:) or failReply(_:)
public enum ChatTranscript { public static func text(of blocks: [ChatBlock], before message: String) -> String; public static func pictures(of blocks: [ChatBlock], limit: Int) -> [ImageAttachment] }
```

- With an agent, `version` is written as the string `"agent-2"`, which every released version fails to read as a number, so it skips the file and leaves it alone. Reading takes a number or that string. Without an agent the file is byte for byte what it was.
- `applyAgentText` appends without `ThinkingSplitter`, `ToolCallParser` or `RepeatingText`.
- Transcript format, exactly: `Earlier in this chat:`, blank line, then `User: …` and `Assistant: …` paragraphs, blank line, `The next message:`, blank line, the message. Thinking, notices and tool rows are left out. Pictures newest first up to `limit`; one left out is named in its message as `[picture: <name>]`.

- [ ] **Step 1: Failing tests:** `localFileIsUnchanged` (encode a fixture, compare bytes with one saved before the change); `agentFileRoundTrips`; `aNumberDecoderRejectsIt` (decode only `version` as `Int` throws); `oldStoreSkipsAndKeeps` (a file with an unknown version string is counted unreadable, bytes unchanged);
  `summaryNamesTheAgent`; `thinkTagsStayText` (`"<think>x</think> <tool_call>{}</tool_call>"` in one text block); `repeatedLinesAreNotCut` (400 equal lines kept); `thinkingThenTextMakesTwoBlocks`; `transcriptExact`; `transcriptPictures`.
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** `swift test --filter BismuthCoreTests` passes. **Step 5:** Commit `feat: chats that belong to an agent`.

### Task 4: The switch, the programs and choosing

**Files:** Create `AppModel+Agents.swift`, `Tests/BismuthKitTests/AgentChoiceTests.swift`. Modify `SettingsStore.swift` (`agentsOn` default false, `agentWebSearch` default true, `codexModels: [AgentModel]`), `AppModel.swift`, `ChatSession.swift` (stored `agent: ChatAgent?`, read and written with the record).

**Produces:**

```swift
enum AgentStatus: Equatable { case unknown, checking, notInstalled, notSignedIn, ready }
extension AppModel {
    var agentsOn: Bool { get }; func setAgentsOn(_ on: Bool); func setAgentWebSearch(_ on: Bool)
    var agentStatus: [AgentKind: AgentStatus] { get }; func refreshAgents() async     // does nothing with the switch off
    var agentRows: [ChatAgent] { get }        // Claude Opus, Sonnet, Haiku, Fable; Codex, then its models. Only installed agents, only with the switch on
    func choose(_ agent: ChatAgent)           // window
}
typealias MakeConversation = @MainActor (ChatAgent, _ resume: Bool) -> any AgentConversation   // AppModel.makeConversation, replaced in tests
```

Choosing: in an empty chat it sets `agent`; for the same kind in a chat with messages it changes the model; otherwise it opens a new window chat with `agent` set and moves the composer's text and attachments to it. `choose(_ model: ModelEntry)` from an agent chat with messages does the same with `agent` nil, then selects the model; from an empty agent chat it
clears `agent`. New chats always start with `agent == nil`.

- [ ] **Step 1: Failing tests:** `offMeansNothingRuns` (launcher closure never called at start, on opening the picker or Settings); `rowsNeedTheProgram`; `emptyChatSwitchesInPlace`; `crossingStartsANewChatAndKeepsTheDraft` (text and a picture move; the old chat is unchanged); `sameAgentKeepsTheChat`;
  `newChatIsLocal`; `agentSurvivesReopen`; `turningOffClosesConversations`; `localSwitchLeavesAgentRepliesAlone` (an agent chat generating is neither stopped nor counted when another local model is selected).
- [ ] **Step 2:** Fail. **Step 3:** Implement (`stopAllRunning(origin: .modelSwitch)` skips agent sessions; shutdown does not). **Step 4:** Pass. **Step 5:** Commit `feat: choose Claude or Codex for a chat`.

### Task 5: The reply

**Files:** Create `ChatSession+Agent.swift`, `Tests/BismuthKitTests/AgentTurnTests.swift` (a scripted `AgentConversation` in memory). Modify `ChatSession.swift` (`startReply`, `runReply`, `stop`, `steerQueued`, `rerunLast`, `edit`, `send(images:)`, `status`), `ReadAhead.swift`, `AppModel.swift` (delete, shutdown, release), `NoContentSteeringTests.swift`.

**Produces:** `func runAgentReply(_ agent: ChatAgent) async`, called at the top of `runReply` before the engine turn is taken; `var conversation: (any AgentConversation)?`.

Rules: the engine turn, `ensureLoaded`, tools, task card, compaction, read-ahead and saved pieces are never reached. The switch off → notice "Claude and Codex are switched off in Settings." and nothing is sent. The first event `.session` is saved at once. After an edit, a retry or `.sessionGone`, the conversation is closed, `session` cleared, and the message goes with
`ChatTranscript` in front, once. Tool events become tool rows (`WebSearch` and `WebFetch` show their query or address). `.refused` leaves a row with status `denied`. A steer that returns false stays queued. A video in the message is refused with its line before anything is added. `status` gives `"<title> · Leaves this Mac"` and no figures. The conversation closes with the last holder of the chat, on delete, on
switching off and on quit (within the existing 2.5 s wait; partial text saved first).

- [ ] **Step 1: Failing tests:** `answerIsShownAndSaved`; `engineIsNeverAsked` (fake engine saw no request, no load, turn line untouched); `runsBesideALocalReply` (both generating at once, both finish); `localChatNeverReachesAnAgent`; `agentChatNeverReachesTheEngine` (after switching the local model meanwhile); `stopKeepsPartialText`; `queueGoesNext`; `steerFallsBackToTheQueue`;
  `editStartsOverWithTheTranscript` (exact text sent); `sessionGoneRetriesOnce`; `limitLineAndSendAgain`; `videoIsRefused`; `switchedOffSendsNothing`; `deleteWhileWritingLeavesNothing`; `quitWhileWritingKeepsText`; `statusSaysItLeaves`. In `NoContentSteeringTests`, record what the conversation is given and add the frames for the system prompt and the transcript.
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** `swift test --filter BismuthKitTests` passes. **Step 5:** Commit `feat: answers from Claude in a chat`.

### Task 6: The screens

**Files:** Create `AgentsSettingsView.swift`, `Tests/BismuthKitTests/AgentViewTests.swift`. Modify `SettingsWindow.swift` (tab "Claude and Codex", after MCP), `ModelPickerView.swift`, `SidebarView.swift` (`ChatRow` cloud mark, label "Leaves this Mac"), `RootView.swift`, `ChatView.swift`, `ComposerView.swift`, `SlashCommands.swift` (`/compact`, `/task`, `/clear-task` answer "Not available in chats with Claude." there).

Settings text, exact: "Chats with Claude and Codex are sent to Anthropic or OpenAI, or to another service if you set one up in Claude Code or Codex. They go through the program you installed, on your own account. Your other chats stay on this Mac." and "Deleting a chat here leaves the copy that Claude Code or Codex keeps in its own history." Rows: Ready / Not installed with the install command and Copy / Not signed in with the command and Copy. Install commands:
`brew install --cask claude-code`, `npm install -g @agentclientprotocol/codex-acp`. The Codex row stays out until Task 9.

- [ ] **Step 1: Failing tests** (MetalUITesting): `pickerHeadingOnlyWithTheSwitchOn`; `rowsSayTheyLeave`; `choosingARowClosesThePicker`; `statusLineSaysItLeaves`; `sidebarMark`; `noTaskCardOrFiguresInAgentChats`; `settingsStates` (each status, its command, Copy); `keystrokeCostUnchanged` (the existing `ComposerKeystrokeCostTests` still pass).
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** Pass. **Step 5:** Commit `feat: Claude in the picker, Settings and sidebar`.

### Task 7: Phone, terminal and the local server

**Files:** Modify `ControlServer.swift` (flags and snapshot use the session's `status.modelName`; the would-stop count leaves agent chats out; picking a model for a client whose chat has an agent is refused), `RemoteCommandHost.swift`, `ServeHost.swift` only if a test shows it needs it. Test: `Tests/BismuthKitTests/AgentRemoteTests.swift`.

- [ ] **Step 1: Failing tests:** `clientSeesTheAgentsName` ("Claude Opus · Leaves this Mac" in flags and snapshot); `clientCanContinue`; `pickingALocalModelIsRefused` (exact line; the Mac's model unchanged); `terminalMaySendTheFirstMessage`; `phoneNewChatIsLocal`; `serverListsNoAgents` (`/v1/models` with the switch on).
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** Pass. **Step 5:** Commit `feat: agent chats on the phone and in the terminal`.

### Task 8: Codex, the connection

Changed 2026-12-25 after the proof (design: "Codex on the sign-in that is already there").

**Files:** Create `scripts/check-agent-limits.py`, `CodexLimits.swift`, `CodexWire.swift`, `CodexConversation.swift`, `Tests/BismuthAgentsTests/{CodexLimitsTests,CodexConversationTests}.swift`. Modify `AgentLauncher.swift` (program name `codex`), `ToolGuard.swift`.

**Produces:**

```swift
public enum CodexLimits { public static func arguments(webSearch: Bool, servers: [String]) -> [String]      // ["app-server", …]
    static func serverNames(fromList json: Data) throws -> [String] }
public actor CodexConversation: AgentConversation { public init(model: String?, session: String?, webSearch: Bool, launcher: AgentLauncher, timing: AgentTiming = .init()) }
public enum CodexStatus { public static func signedIn(launcher: AgentLauncher) async -> Bool? }              // `codex login status`, exit code
```

Arguments: `--disable` for apps, browser_use, browser_use_external, browser_use_full_cdp_access, code_mode, code_mode_only, computer_use, goals, hooks, image_generation, in_app_browser, multi_agent, plugins, remote_plugin, shell_snapshot, shell_tool, skill_mcp_dependency_install, skill_search, sleep_tool, tool_suggest, unified_exec, unified_exec_tty, view_image, workspace_dependencies, worktrees; `--enable code_mode_host`; `-c notify=[]`, `-c project_doc_max_bytes=0`, `-c skills.include_instructions=false`, `-c skills.bundled.enabled=false`, `-c web_search="live"` or `"disabled"`, `-c mcp_servers.<name>.enabled=false` per server (names quoted as TOML keys). Environment as usual, nothing added.
Protocol: `initialize`, `initialized`, `model/list`, `thread/start` or `thread/resume` (`approvalPolicy: "never"`, `sandbox: "read-only"`, `cwd`: the work folder), `turn/start`, `turn/steer`, `turn/interrupt`; item and delta notifications.
Allowed items: userMessage, agentMessage, reasoning, webSearch, plan, contextCompaction, and the script tool that searches run through. fileChange: refused row, the reply goes on. Anything else that starts ends the reply. Every request from the program is refused.

- [ ] **Step 1: The check script.** A fake model server on 127.0.0.1, the installed `claude` and `codex` with the arguments above (temp folders, dummy key, a planted MCP server, hook, `notify` and skill). It makes the script tool call every command tool, `apply_patch`, and a helper agent that does the same. Exit 1 when anything runs, is written, is started, or is offered outside the allowed list. Done within a minute.
- [x] **Step 2: The proof** (2026-12-25, passed).
- [ ] **Step 3: Failing tests:** `argumentsAreExact`; `oddServerNamesAreQuoted`; `noListNoStart`; `answersInOrder`; `modelsAreListed`; `resumesAThread` (old items are not shown); `slashArrivesAsText`; `requestsAreRefused`; `aCommandEndsTheReply`; `anEditIsRefusedAndTheReplyGoesOn`; `webSearchIsShown`; `steerGoesOnInTheSameReply`; the stop, crash, silent, not starting, not signed in, limit and close tests of Task 2.
- [ ] **Step 4:** Fail. **Step 5:** Implement. **Step 6:** Pass, 3 times. **Step 7:** Commit `feat: talk to Codex`.

### Task 9: Codex in the app

**Files:** Modify `AppModel+Agents.swift` (`offeredAgents` gets both), `AgentsSettingsView.swift`, `AgentChoiceTests`, `AgentViewTests`, `AgentTurnTests`.

- [ ] **Step 1: Failing tests:** `codexRowAndSignIn` (`brew install --cask codex`, `codex login`); `personalNotesAreMentioned` (only whether `~/.codex/AGENTS.md` exists is looked at); `codexModelsAppearAfterFirstUse` and are remembered; `steerForCodex`; `codexAnswer`; `crossingFromClaudeToCodexStartsANewChat`.
- [ ] **Step 2:** Fail. **Step 3:** Implement. **Step 4:** Pass. **Step 5:** Commit `feat: Codex in the picker and Settings`.

### Task 10: Whole check, numbers and notes

- [ ] **Step 1:** Both suites that changed, then everything, split into parts that can run side by side with `-j 2`; the known timing tests in `future-features.md` are the only accepted failures, each passing alone.
- [ ] **Step 2: Local chats before and after** (shared lock, 4B model, `bismuth-bench`): start time, idle memory, tokens per second, app size. Worse than run-to-run noise means fix before going on.
- [ ] **Step 3: In a test copy of the app** with its own data folder, after the user's yes for the messages: Settings, sign-in states, a chat with each agent with a web search, a picture, Stop, edit, quit and reopen, crossing sides, delete. No program left afterwards.
- [ ] **Step 4:** README (one section and the changed promise, not published), `future-features.md` (done, what is left, the `check-agent-limits.py` habit after updating either program). Remove test copy, folders and logs.
- [ ] **Step 5:** Commit `docs: chats with Claude and Codex`.

## Order

Tasks 1 to 7 give a complete Claude version. Task 3 depends only on `AgentKind`, so it can run beside Task 2. Task 8's proof can happen as soon as the check script exists.
