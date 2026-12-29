# Effort Levels Implementation Plan

> **Changed 2026-12-22:** the Thinking toggle moved from the message box to the model's settings. Decide where the Effort menu
> goes before starting this work.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Real effort levels for models whose template takes `reasoning_effort` (Qwen4, Inkling 2, gpt-oss and any
template that names its levels): an Effort menu in place of the Thinking toggle, saved per model, sent as the template
variable, and shown at the end of the status line on the Mac, the iPhone and in `bismuth-cli` (`/effort`).

**Architecture:** A pure `EffortSupport.read(template:architecture:)` in BismuthCore finds a model's levels from the
chat template the catalog already holds (`GGUFInfo.chatTemplate`, for GGUF and MLX alike), with a built-in list for
three known families. `AppModel` caches the answer per model until the model list changes. `ModelSettings` gains an
optional level; `GenerateParams` gains an optional `effort` that `PromptRenderer` sets as `reasoning_effort` when
Thinking is on. A shared `EffortState` in BismuthWire holds the menu titles and the line words for all three clients.
The flags carry the levels and the shown level as optional fields, and a new `effort` request sets the level.

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, swift-jinja (prompt rendering), BismuthWire package (shared
with the phone), SwiftUI (phone, the BismuthMobile repo).

**Spec:** `docs/superpowers/specs/2026-12-18-effort-levels-design.md` (approved 2026-12-18).

## Global Constraints

- Builds after `feat/qwen4` merges to master (its `effortWordForOff` plus `probe()` confirmation decides the word Off sends).
  Feature branch `feat/effort-levels` from that merge; the phone branch `feat/effort-levels` in BismuthMobile.
- No text Bismuth writes goes into the prompt: the level is the template variable `reasoning_effort` and nothing else.
  `NoContentSteeringTests` passes with no allowlist edits.
- `ComposerKeystrokeCostTests` budget of 47 element requests per keystroke holds with an effort model chosen.
- Wire: `RemoteProtocol.version` stays `3`; `phoneVersions` stays `2...3`. New fields are optional. The phone and the
  terminal send the new request only when the Mac's flags carry levels.
- Vocabulary, in order of strength: `minimal, low, medium, high, xhigh, max`. `off` and `none` are never levels.
- Families: Qwen4 → `low, high, xhigh` (default `high`); Inkling 2 → `minimal, low, medium, high, xhigh, max`
  (default `high`); gpt-oss → `low, medium, high` (default `medium`). Fewer than two levels found → on/off.
- Copy, verbatim: `high effort`, `default effort`, `no thinking`, `thinking`; menu title `Effort`; menu items `Off`,
  `Minimal`, `Low`, `Medium`, `High`, `Extra high` (for `xhigh`), `Max`. The status line separator stays `" · "`.
- Tests never touch the real engine, home folder, Keychain or zsh: the fake engine, temp dirs, `MemorySecretStore`,
  `ScriptedPtySpawner`, as the existing suites do.
- Every build and test goes through the shared build lock (see house rules), with ≥ 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter "<X>"`; the wire package and the phone kit the same way with
  `--package-path` / from their folder.
- Worktrees in the usual worktrees folder: `worktrees/bismuth/effort-<n>`; the phone in
  `worktrees/bismuthmobile/effort-8` with `BISMUTH_WIRE_PATH` pointing at the feature branch's `Packages/BismuthWire`.
- No bare `git stash`; never commit `.superpowers/`. MetalUI gaps go to the MetalUI session; do not work around them.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 Levels are worked out in the app, from the catalog's template, and cached in memory.** The template is already
  in `ModelEntry.info.chatTemplate` (the GGUF `tokenizer.chat_template` via `GGUFReader`, kept in `catalog.json`), so
  the menu works before a model loads and no engine round trip is needed. `AppModel.effortSupport(for:)` computes on
  first ask and caches by model id. The cache is cleared where `models` is assigned (`refreshModels`, the only
  assignment). It is not saved, so an app update's new family rules apply at the next launch without a rescan.
- **R2 The scan.** The template must contain `reasoning_effort`, otherwise nil (on/off), whatever the family. A level is
  a vocabulary word that appears as a whole quoted literal, `'w'` or `"w"`, anywhere in the template, returned in
  vocabulary order. Inkling 2's `effort_map` gives all six; the Qwen4 fixture's allowed list gives `low, high, xhigh`.
- **R3 Families are recognised by architecture** (`GGUFInfo.architecture`, which is GGUF `general.architecture` or the
  MLX `model_type`). Names checked in the llama.cpp b13468 build Bismuth links: Qwen4 `qwen4`, `qwen4exp`; Inkling 2
  `inkling2`, `inkling2v`, or a template with both `<|content_thinking|>` and `<|content_invoke_tool_json|>` (the
  markers `ToolFormatDetector` uses); gpt-oss `gpt-oss` (llama.cpp) and `gpt_oss` (MLX). A recognised family replaces
  the scan, still only when the template uses `reasoning_effort`. The gpt-oss template names only its default
  (`"medium"`), so the scan alone would find one level, which is why it needs the family list.
- **R4 MLX folders need no new code.** `MLXFolder.read` already puts the template in `info.chatTemplate`:
  `chat_template.jinja` first, then `tokenizer_config.json`'s `chat_template` string, or its entry named `default`.
  A test pins that the levels come through.
- **R5 What is sent.** `GenerateParams.effort: String?`. The session sends the saved level only when Thinking is on and
  the level is in the model's list; an unset level sends nil, which leaves `reasoning_effort` undefined as today. The
  family default is never sent. Thinking off leaves the Qwen4 branch's off word untouched. If a render with a level
  throws (an odd template that quotes a word it rejects), the renderer renders again without the level, so the
  template's default applies and it never falls back to legacy or ChatML. The local model server (`ServeHost`) and
  compaction summaries send `effort: nil` (spec non-goal).
- **R6 Saved.** `ModelSettings.effort: String?`. Choosing a level sets `effort = level` and `thinking = true`. Off sets
  `thinking = false` and keeps the saved level, so `/thinking on` brings it back.
- **R7 Shown level** is the saved level when the model still lists it, else the family default, else nil
  (`default effort`). The wire's `effort` field carries this shown level and `effortLevels` carries the list. Both are
  nil for an on/off model.
- **R8 The Mac menu control.** MetalUI's `Menu` with `Toggle` items. MetalUI menus take Button, Toggle, Divider and
  submenu items, and leave out `Picker` on purpose; a Toggle item draws the checkmark. The composer has
  `Menu("Effort")` in `PillButtonStyle` with id `effort-menu`, in place of the Thinking toggle. The status line's item
  is a `Menu` labelled with the line words, under `.buttonStyle(.plain)` and `.menuIndicator(.hidden)`, with id
  `status-effort`. Item ids are `effort-off` and `effort-<level>`. If the status-line Menu still draws its chrome under
  `.buttonStyle(.plain)`, that is a MetalUI gap: report it to the MetalUI session and stop.
- **R9 On/off models' status-line menu** has one Toggle item, `Thinking` (the existing toggle's word), with id
  `effort-thinking`.
- **R10 Line words for a level** are the menu title in lower case plus ` effort`: `low effort`, `high effort`,
  `extra high effort`, `max effort` (see the open questions).
- **R11 No "default" item.** The spec's menu is Off plus the levels. While the level is unset and no family default is
  known, no item is checked except Off when Thinking is off.
- **R12 The request.** `RemoteRequest.effort(level: String?)`, where nil means Off. The Mac refuses a level the model does
  not list: `.refused("This model has no effort level \"<word>\".")`. With no chat open it gives
  `.refused("No chat is open.")` (existing words).
- **R13 Terminal.** `/effort` with no argument prints the line words, then the usage line. `/effort off|<level>`
  (case-insensitive) sends the request and, on `.ok`, prints the new line words dim. Proposed copy:
  usage `Use /effort off, low, high or xhigh.` (built from the model's levels: `off`, then the levels, the last joined
  by ` or `), on/off model `This model has no effort levels. Use /thinking on or off.`, help entry `/effort off|<level>`,
  `how hard the model thinks`.
- **R14 Phone.** The same items in SwiftUI: a `Menu("Effort", systemImage: "brain")` of Toggle items in the More menu
  in place of the Thinking toggle (only when the flags carry levels). In the status line, a `Menu` labelled with the
  line words.

## Review Focus

1. A saved level the model no longer lists (the model file was replaced, its template changed, or the setting came
   from another build) → treated as unset: the family default is shown and checked, nothing is sent, no error.
   *Tests in Task 2 and Task 4.*
2. A template that quotes a vocabulary word but throws when it gets that word → the chat still renders with the
   template's own default; never the ChatML fallback, never a failed reply. *Test in Task 3.*
3. Mixed versions: a new phone or terminal with an older Mac (no `effortLevels`) shows the Thinking toggle or the
   on/off line and never sends `effort`; an older phone or terminal decodes a new Mac's flags. *Tests in Task 1,
   Task 7 and Task 8.*
4. Switching models → effort is per model: a level chosen for Qwen4 is never sent to another model; the line, the menu
   and the phone follow the switch. *Tests in Task 4 and Task 6.*
5. A narrow window or terminal → the effort part stays whole and the model name gives way first.
   *Tests in Task 5 and Task 7.*

---

### Task 1: Wire — `EffortState`, the flag fields, the request, the status line's last part

**Files:**
- Create: `Packages/BismuthWire/Sources/BismuthWire/EffortState.swift`
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift` (`RemoteFlags`, `RemoteRequest`),
  `Packages/BismuthWire/Sources/BismuthWire/ChatStatus.swift`,
  `Sources/BismuthKit/Remote/ControlServer.swift` (placeholder case only, see Step 3)
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/EffortWireTests.swift`

**Interfaces — Produces:**
```swift
public struct EffortState: Equatable, Sendable {
    public var thinking: Bool
    public var levels: [String]?   // nil: an on/off model
    public var level: String?      // the shown level (R7); nil: the template's own default
    /// Fewer than two levels are stored as nil (on/off); with no levels, level is nil.
    public init(thinking: Bool, levels: [String]? = nil, level: String? = nil)
    public init(flags: RemoteFlags)                 // thinking, effortLevels, effort
    public var hasLevels: Bool                      // levels != nil
    public var lineText: String  // !thinking "no thinking"; no levels "thinking"; level "<title lowercased> effort"; else "default effort"
    public func isChecked(_ level: String?) -> Bool // nil (Off): !thinking; a level: thinking && self.level == level
    public static let vocabulary = ["minimal", "low", "medium", "high", "xhigh", "max"]
    public static let noEffortWords: Set<String> = ["off", "none"]
    public static let menuTitle = "Effort", offTitle = "Off", thinkingTitle = "Thinking"
    public static func title(of level: String) -> String  // Minimal, Low, Medium, High, "Extra high", Max; other words capitalised
}
// RemoteFlags, new optional fields (init parameters defaulting to nil, after tokensPerSecond):
public var effortLevels: [String]?
public var effort: String?
// RemoteRequest, new case:
case effort(level: String?)      // nil = Off
// ChatStatus:
public var effort: EffortState?                     // nil: no effort part (no model)
public init(modelName:contextPercent:tokensPerSecond:effort: EffortState? = nil)
// init(flags:fallbackModelName:) sets effort = EffortState(flags:) when the resulting modelName is non-nil, else nil
public var effortText: String?                      // effort?.lineText
// line(modelText:) appends effortText last
```

- [ ] **Step 1: Write failing tests:** `titlesAreTheSpecWords` (all six words → `Minimal`, `Low`, `Medium`, `High`,
  `Extra high`, `Max`), `lineWords` (`EffortState(thinking: false, levels: L, level: "high")` → `"no thinking"`;
  `EffortState(thinking: true)` → `"thinking"`; `EffortState(thinking: false)` → `"no thinking"`;
  `(true, L, "high")` → `"high effort"`; `(true, L, "xhigh")` → `"extra high effort"`; `(true, L, nil)` →
  `"default effort"`, with `L = ["low", "high", "xhigh"]`), `oneLevelIsOnOff` (`levels: ["high"]` → `hasLevels == false`,
  `lineText == "thinking"`, `level == nil`), `checkedItems` (Off checked only when thinking is off; `"high"` checked
  only when thinking is on and the level is `"high"`), `stateFromFlags`, `statusLineEndsWithEffort`
  (`ChatStatus(modelName: "M", contextPercent: 42, tokensPerSecond: 38, effort: EffortState(thinking: true, levels: L, level: "high")).line(modelText: "M") == "M · Ctx ▇▇▇░░░░ 42% · 38 tok/s · high effort"`),
  `flagsStatusHasEffortOnlyWithAModel` (`ChatStatus(flags: RemoteFlags(thinking: true), fallbackModelName: "A").effort == EffortState(thinking: true)`;
  no model name anywhere → `effort == nil`), `effortRequestRoundTrips` (`.effort(level: "low")` and
  `.effort(level: nil)` through `RemoteProtocol.line` and back), `effortFlagsRoundTrip`,
  **Review Focus 3:** `flagsWithoutEffortDecodeAsNil` (the JSON
  `{"generating":false,"stopping":false,"compacting":false,"thinking":true}` → both new fields nil, and
  `EffortState(flags:)` is on/off).
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire` (through the lock). Expect compile failures.
- [ ] **Step 3: Implement** the types and fields above. So the Mac package keeps building, `ControlServer`'s request switch
  gains `case .effort: reply(client, id, .refused("Not supported yet."))` (the existing words); Task 6 replaces it.
- [ ] **Step 4: Run** the wire tests, then `swift build` of the Mac package and
  `--filter "StatusLineTests|ChatStatusTests|ControlStatusTests"` (through the lock). PASS.
- [ ] **Step 5: Commit** `Effort: EffortState, flag fields and the effort request`.

### Task 2: Finding a model's levels — `EffortSupport`

**Files:**
- Create: `Sources/BismuthCore/Models/EffortSupport.swift`
- Test: `Tests/BismuthEngineTests/EffortSupportTests.swift` (beside the template fixtures; `import BismuthCore`),
  extend `Tests/BismuthCoreTests/Models/MLXFolderTests.swift`

**Interfaces — Consumes:** Task 1 (`EffortState.vocabulary`, `noEffortWords`, `EffortState`). **Produces:**
```swift
public struct EffortSupport: Equatable, Sendable {
    public let levels: [String]          // ≥ 2, vocabulary order
    public let defaultLevel: String?     // the family default; nil when the scan found the levels
    public init(levels: [String], defaultLevel: String?)
    /// nil when the template is nil or does not contain "reasoning_effort", or fewer than two levels are found (R2, R3).
    public static func read(template: String?, architecture: String?) -> EffortSupport?
    public func resolved(_ saved: String?) -> String?               // saved when levels contains it, else nil
    public func state(thinking: Bool, saved: String?) -> EffortState // level: resolved(saved) ?? defaultLevel
}
```

- [ ] **Step 1: Write failing tests** (fixtures through `JinjaPromptTests.template(_:)`):
  `inklingTemplateScansAllSix` (`inkling2`, architecture `"llama"` → the six vocabulary words, `defaultLevel == nil`),
  `inklingFamilyAddsItsDefault` (architecture `"inkling2"` → same levels, default `"high"`; architecture `"llama"` with a
  template holding both Inkling markers and `reasoning_effort` → the family), `qwen4TemplateScansThree` (`qwen4-effort`,
  `"llama"` → `["low", "high", "xhigh"]`, nil default; `"qwen4exp"` and `"qwen4"` → default `"high"`),
  `gptOSSNeedsTheFamily` (template `{%- if reasoning_effort is not defined %}{%- set reasoning_effort = "medium" %}{%- endif %}Reasoning: {{ reasoning_effort }}`:
  `"gpt-oss"` and `"gpt_oss"` → `["low", "medium", "high"]`, default `"medium"`; `"llama"` → nil),
  `noEffortVariableIsOnOff` (`qwen3.6` → nil; nil template → nil; architecture `"qwen4"` with
  `{% for m in messages %}{{ m.content }}{% endfor %}` → nil), `offWordsAreNeverLevels`
  (`{{ reasoning_effort }} 'off' 'none' 'low'` → nil), `wordsMustBeWholeQuotedLiterals`
  (`{{ reasoning_effort }} 'lower' "highest" max high` → nil; `{{ reasoning_effort }} "low" 'high'` → `["low", "high"]`),
  **Review Focus 1:** `resolvedIgnoresAnUnlistedLevel` (Qwen4 support: `resolved("max") == nil`,
  `resolved("low") == "low"`, `resolved(nil) == nil`; `state(thinking: true, saved: "max").level == "high"`; a support with
  no default gives `level == nil`).
  MLX (`MLXFolderTests`): `effortLevelsFromTheFolderTemplate` (`MLXFixture.writeFolder` with `model_type` `"gpt_oss"` and
  the gpt-oss template above → `EffortSupport.read(template: info.info.chatTemplate, architecture: info.info.architecture)`
  is the gpt-oss family) and `effortLevelsFromTokenizerConfig` (`template: nil`, tokenizer
  `["chat_template": "{{ reasoning_effort }} 'low' 'high'"]`, `model_type` `"qwen3"` → `["low", "high"]`).
- [ ] **Step 2: Run** `--filter "EffortSupportTests|MLXFolderTests"`. Expect FAIL.
- [ ] **Step 3: Implement** `EffortSupport` per R2 and R3 (families as a private table: architectures, levels, default).
- [ ] **Step 4: Run** `--filter "EffortSupportTests|MLXFolderTests|ModelCatalogTests"`. PASS.
- [ ] **Step 5: Commit** `Effort: find a model's levels from its template`.

### Task 3: Sending the level — `GenerateParams.effort` through both engines

**Files:**
- Modify: `Sources/BismuthCore/Engine/EngineWire.swift` (`GenerateParams`),
  `Sources/BismuthEngineCommon/PromptRenderer.swift`, `Sources/BismuthEngine/PromptBuilder.swift`,
  `Sources/BismuthEngine/EngineServer.swift` (the `render` and `stablePrefix` calls),
  `Sources/BismuthEngineMLX/MLXEngineServer.swift` (the `render` call)
- Test: `Tests/BismuthEngineTests/EffortPromptTests.swift`

**Interfaces — Produces:**
```swift
// GenerateParams: new optional field, init parameter `effort: String? = nil` last. Absent on the wire means nil.
public var effort: String?
// PromptRenderer (package) and PromptBuilder (public), `effort` defaulting to nil, placed after `thinking`:
func render(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, effort: String? = nil, card: String?)
    -> (prompt: String, usedFallback: Bool, cardSuffix: String?)
func render(_ messages: [WireMessage], tools: [ToolSpec]? = nil, thinking: Bool, effort: String? = nil)
    -> (prompt: String, usedFallback: Bool)
func stablePrefix(_ messages: [WireMessage], tools: [ToolSpec]?, thinking: Bool, effort: String? = nil, card: String) -> String?
// PromptRenderer.renderJinja gains `effort: String? = nil` after `effortWord`
```
Behaviour: in `renderJinja`, `thinking && effort != nil` sets `context["reasoning_effort"] = .string(effort)`. The off
branch is unchanged. When that render throws, render once more without `reasoning_effort` and return that (R5). Both
engine servers pass `p.effort`. The legacy and ChatML paths ignore it.

- [ ] **Step 1: Write failing tests:** `qwen4LevelReachesTheTemplate` (`qwen4-effort`, thinking on, `effort: "low"` →
  not fallback, contains `Reasoning effort is set to low.`; `"xhigh"` → `set to xhigh.`), `inklingLevelReachesTheTemplate`
  (`"max"` → contains `Thinking effort level: 0.99`; `"minimal"` → `0.1`), `noLevelKeepsTheTemplateDefault` (nil →
  Qwen4 `set to high.`, Inkling `0.9`), `thinkingOffIgnoresTheLevel` (Qwen4, thinking off, `effort: "high"` → not
  fallback, `set to off.`, ends `<think></think>`), `stablePrefixUsesTheLevel` (Qwen4, card `"[Task card]\nGoal: x"`,
  `effort: "low"` → the prefix is a prefix of `render(…, effort: "low", card:)`'s prompt and contains `set to low.`),
  `paramsWithoutEffortDecode` (`GenerateParams` JSON without `effort` → nil; with it → round trip),
  **Review Focus 2:** `rejectedLevelRendersTheTemplateDefault` (`EffortWordProbeTests.template`, after `probe()`,
  thinking on, `effort: "max"` → `usedFallback == false`, suffix `effort=default`; `effort: "low"` → suffix `effort=low`).
- [ ] **Step 2: Run** `--filter EffortPromptTests`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "EffortPromptTests|InklingPromptTests|ThinkingOffEffortTests|EffortWordProbeTests|JinjaPromptTests|CardPromptTests|PromptBuilderTests"`,
  then `--filter BismuthEngineMLXTests`. PASS.
- [ ] **Step 5: Commit** `Effort: the level reaches the template as reasoning_effort`.

### Task 4: The session — saved per model, sent, shown

**Files:**
- Modify: `Sources/BismuthCore/Chat/ModelSettings.swift`, `Sources/BismuthKit/App/AppModel.swift`
  (`effortSupport(for:)`, the cache, cleared at `models = result.entries`), `Sources/BismuthKit/App/ChatSession.swift`
  (`effort`, `chooseEffort`, `generateParams`, `status`), `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatHost`
  requirements and defaults), `Tests/BismuthKitTests/AppFixture.swift` (`GGUFWriter.write` gains `architecture` and
  `chatTemplate`; `EffortFixture`)
- Test: `Tests/BismuthKitTests/EffortSessionTests.swift`, `Tests/BismuthCoreTests/Chat/SettingsStoreEffortTests.swift`;
  update `Tests/BismuthKitTests/ChatStatusTests.swift` (`statusCarriesChosenModelName`: the expected value gains
  `effort: EffortState(thinking: true)`)

**Interfaces — Consumes:** Task 1 (`EffortState`, `ChatStatus.effort`), Task 2 (`EffortSupport`), Task 3
(`GenerateParams.effort`). **Produces:**
```swift
// ModelSettings: new field, init parameter `effort: String? = nil` last; defaults(for:) leaves it nil
public var effort: String?
// AppModel
public func effortSupport(for model: ModelEntry) -> EffortSupport?   // EffortSupport.read(template: info?.chatTemplate, architecture: info?.architecture), cached (R1)
// ChatHost requirements, with defaults EffortState(thinking: thinking) and (nil → thinking = false, true; a level → false)
var effort: EffortState { get }
@discardableResult func chooseEffort(_ level: String?) -> Bool
// ChatSession: effort for app.currentModel (as `thinking` reads it): support.state(thinking:saved:), else EffortState(thinking:)
// chooseEffort: nil → thinking = false (level kept); a listed level → effort = level, thinking = true; unlisted → false, nothing changes
// status: ChatStatus(…, effort: app?.currentModel == nil ? nil : effort)
// generateParams: effort = s.thinking ? support(resolvedModel)?.resolved(s.effort) : nil
// Test support
enum GGUFWriter { static func write(to: URL, name: String, fileSize: Int64? = nil, contextLength: UInt32 = 262_144,
                                    architecture: String = "qwen3moe", chatTemplate: String = "{% for m in messages %}{{ m.content }}{% endfor %}") throws }
enum EffortFixture {
    static let qwen4 = "Qwen4 Test"     // written by the test as qwen4.gguf, architecture "qwen4"
    static let template: String        // a short template naming 'low', 'high', 'xhigh', 'off' beside reasoning_effort, rendering the messages
    static func addQwen4(_ f: AppFixture) throws
}
```

- [ ] **Step 1: Write failing tests.** Session (fake engine, `EffortFixture.addQwen4` then `refreshModels`):
  `onOffModelHasNoLevels` (Small → `session.effort == EffortState(thinking: true)`), `effortModelShowsFamilyDefault`
  (Qwen4 → `EffortState(thinking: true, levels: ["low", "high", "xhigh"], level: "high")`, and `status.effort` the same),
  `choosingALevelSavesItAndThinks` (Thinking off first; `chooseEffort("low") == true` → settings `effort == "low"`,
  `thinking == true`), `offKeepsTheSavedLevel` (`"low"` then `nil` → `thinking == false`, settings `effort == "low"`,
  `effort.lineText == "no thinking"`), `unlistedLevelIsRefused` (`chooseEffort("max") == false`, settings unchanged),
  `levelIsSentWithThinkingOn` (`"xhigh"` → `generateParams(requestID:)` has `thinking == true`, `effort == "xhigh"`),
  `unsetSendsNoLevel` (Qwen4 untouched → `effort == nil`), `offSendsNoLevel`, `levelsFollowARescannedTemplate` (rewrite
  `qwen4.gguf` with the default template and a different size, `refreshModels` → `effort.hasLevels == false`),
  `noModelFallsBackToThinking`, **Review Focus 1:** `savedLevelNoLongerListedIsIgnored` (settings `effort = "max"`
  through `updateSettings` → `effort.level == "high"`, params `effort == nil`), **Review Focus 4:** `effortIsPerModel`
  (`"low"` on Qwen4, select Small → no levels, params `effort == nil`; back to Qwen4 → `level == "low"`).
  Store: `olderSettingsWithoutEffortDecode` (a settings file written without the key → `effort == nil`, the rest intact),
  `effortRoundTripsThroughTheStore` (`SettingsStore` on a temp file).
- [ ] **Step 2: Run** `--filter "EffortSessionTests|SettingsStoreEffortTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "EffortSessionTests|SettingsStoreEffortTests|SettingsStoreTests|ChatStatusTests|ChatSessionTests|CompactionTurnTests|ServeHostTests|NoContentSteeringTests"`. PASS.
- [ ] **Step 5: Commit** `Effort: saved per model and sent with the reply`.

### Task 5: The Mac window — the Effort menu and the line's last item

**Files:**
- Create: `Sources/BismuthKit/Chat/EffortMenu.swift`
- Modify: `Sources/BismuthKit/Chat/ComposerView.swift` (the Thinking toggle row), `Sources/BismuthKit/Chat/StatusLine.swift`
- Test: `Tests/BismuthKitTests/EffortMenuTests.swift`, extend `Tests/BismuthKitTests/ComposerKeystrokeCostTests.swift`

**Interfaces — Consumes:** Task 4 (`ChatHost.effort`, `chooseEffort`, `ChatStatus.effort`, `EffortFixture`). **Produces:**
```swift
enum EffortMenu {
    /// Off plus a Toggle per level (EffortState.title(of:)), checked by isChecked; choosing one calls host.chooseEffort.
    /// An on/off model: one Toggle "Thinking" bound to host.thinking (R9).
    @MenuContentBuilder static func items<Host: ChatHost>(_ effort: EffortState, host: Host) -> some MenuContent
}
struct EffortControl<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host; let effort: EffortState; let style: AppearanceStyle
    // hasLevels: Menu("Effort") { EffortMenu.items } in PillButtonStyle, id "effort-menu"
    // else: Toggle("Thinking") as today, id "thinking-toggle"
    // == : host identity, effort, style
}
```
Behaviour: the composer reads `host.effort` once (like `host.status`) and draws `EffortControl(...).equatable()` where
the Toggle is now. `StatusLine` appends, when `status.effort` is non-nil, the separator and a `Menu` labelled
`Text(effort.lineText).lineLimit(1)` with the same items, under `.buttonStyle(.plain)` and `.menuIndicator(.hidden)`,
layout priority 1, id `status-effort` (R8). Item ids `effort-off`, `effort-<level>`, `effort-thinking`.

- [ ] **Step 1: Write failing tests** (TestWindow over the app, rig as `StatusLineViewTests` does):
  `onOffModelKeepsTheToggle` (Small → `thinking-toggle` present, `effort-menu` absent), `effortModelShowsTheMenu`
  (Qwen4 → `effort-menu` with label `Effort`, no `thinking-toggle`), `menuListsOffAndLevels` (click `effort-menu` →
  `presentedMenu` titles `["Off", "Low", "High", "Extra high"]`, only `High` `isOn`), `choosingALevelChecksIt`
  (`chooseMenuItem("Low")` → settings `effort == "low"`; reopen → only `Low` `isOn`; `status-effort` label
  `low effort`), `choosingOffTurnsThinkingOff` (→ `session.thinking == false`, label `no thinking`, only `Off` `isOn`),
  `statusLineEndsWithEffort` (label `high effort`; its frame starts after `status-model`'s and after `status-speed`'s
  once a reply has run), `statusEffortOpensTheSameMenu` (click `status-effort` → the same four titles),
  `onOffStatusMenuIsThinking` (Small: label `thinking`; click → one item `Thinking`, `isOn`; choose it → label
  `no thinking`), `unsetWithoutFamilyDefaultSaysDefaultEffort` (a GGUF with `EffortFixture.template` and architecture
  `"llama"` → label `default effort`, no item `isOn`), **Review Focus 5:** `narrowWindowKeepsEffortWhole` (column only,
  480 wide, a 60-character model name: `status-effort` ends inside the window at its 1100-wide width; `status-model` is
  narrower), keystroke cost: `typingWithEffortMenuStaysInBudget` (Qwen4 chosen, after a reply: first and later keys
  ≤ 47).
- [ ] **Step 2: Run** `--filter "EffortMenuTests|ComposerKeystrokeCostTests"`. Expect FAIL.
- [ ] **Step 3: Implement.** If MetalUI cannot draw the status-line Menu plain (chrome under `.buttonStyle(.plain)`) or a
  Toggle menu item's check, that is a MetalUI gap: report it and stop, saying so in the report.
- [ ] **Step 4: Run** `--filter "EffortMenuTests|ComposerKeystrokeCostTests|StatusLineViewTests|ComposerQueueTests|ComposerImageTests|ChatViewTests|TitleIslandTests"`. PASS.
- [ ] **Step 5: Commit** `Effort: the menu in the composer and at the end of the status line`.

### Task 6: Control server — effort in the flags, the effort request

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift` (`flags(of:)`, `arm()`, the `.effort` case)
- Test: `Tests/BismuthKitTests/ControlEffortTests.swift`

**Interfaces — Consumes:** Task 1 (fields, request), Task 4 (`effort`, `chooseEffort`, `EffortFixture`).

Behaviour: `flags(of:)` fills `effortLevels: session.effort.levels`, `effort: session.effort.level`. `arm()` also reads
`effort` of each phone feed's session and of the current session. `.effort(level)` replaces Task 1's placeholder: no
session → `.refused("No chat is open.")`; `chooseEffort(level)` true → `.ok`; false →
`.refused("This model has no effort level \"\(level ?? "")\".")` (R12).

- [ ] **Step 1: Write failing tests** (rig as `ControlStatusTests` does, plus `EffortFixture.addQwen4`):
  `snapshotFlagsCarryEffort` (Qwen4 → `effortLevels == ["low", "high", "xhigh"]`, `effort == "high"`, `thinking == true`),
  `onOffFlagsCarryNoLevels` (Small → both nil), `effortRequestSetsTheLevel` (`.effort(level: "low")` → `.ok`, settings
  `effort == "low"`, a following client gets `flagsChanged` with `effort == "low"`), `effortOffRequest` (`level: nil` →
  `.ok`, `flagsChanged` with `thinking == false`), `unlistedLevelIsRefused` (`"max"` →
  `.refused("This model has no effort level \"max\".")`), `phoneFollowerGetsEffort` (phone feed path, Mac-side
  `chooseEffort("xhigh")` → the phone's `flagsChanged` has `effort == "xhigh"`), **Review Focus 4:**
  `modelSwitchSendsTheNewModelsEffort` (Qwen4 → Small: `flagsChanged` with `effortLevels == nil`).
- [ ] **Step 2: Run** `--filter ControlEffortTests`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ControlEffortTests|ControlStatusTests|ControlServerTests|PhoneControlTests|ControlQueueTests|ControlActionTests"`. PASS.
- [ ] **Step 5: Commit** `Effort: in the chat flags, and set from the phone and the terminal`.

### Task 7: Terminal — `/effort` and the line's last part

**Files:**
- Modify: `Sources/BismuthTerminal/LocalCommands.swift` (`LocalCommand.effort`, `parse`, `catalog`),
  `Sources/BismuthTerminal/TerminalSession+Input.swift` (the `.effort` case),
  `Sources/BismuthTerminal/TerminalSession+Output.swift` (`statusLine()`)
- Test: `Tests/BismuthTerminalTests/EffortCommandTests.swift`; update `Tests/BismuthTerminalTests/StatusLineTests.swift`
  (`narrowTerminalTruncatesModel`: find and check the line by its suffix `no thinking`, not `38 tok/s`)

**Interfaces — Consumes:** Task 1 only. **Produces:** `case effort(String?)` on `LocalCommand` (nil: no argument; the
argument lowercased).

Behaviour (R13): with `EffortState(flags: flags)` on/off → print `This model has no effort levels. Use /thinking on or off.`
and send nothing. With no argument → print `lineText` dim, then the usage line. `off` → `request(.effort(level: nil))`.
A listed level → `request(.effort(level: word))`. Anything else → the usage line, nothing sent. On `.ok`, print the
new state's `lineText` dim; other replies go through `showReplyContent`. `statusLine()` adds the separator plus
`status.effortText` (dim) last, and counts it in the tail that the model name gives way to. The gate stays
`isMeasured`.

- [ ] **Step 1: Write failing tests** (Harness and `server(_:)` as `SessionTests`; snapshot flags
  `RemoteFlags(thinking: true, effortLevels: ["low", "high", "xhigh"], effort: "high")`): `parsesEffort` (`/effort` →
  `.effort(nil)`, `/effort High` → `.effort("high")`), `effortSendsTheLevel` (`/effort low` → `sent` ends with
  `.effort(level: "low")`, output `low effort`), `effortOffSendsNil` (→ `.effort(level: nil)`, output `no thinking`),
  `unknownLevelPrintsUsage` (`/effort max` → nothing sent, output `Use /effort off, low, high or xhigh.`),
  `bareEffortPrintsStateAndUsage` (output `high effort` then the usage line), `helpListsEffort`, `lineEndsWithEffort`
  (reply end with figures → output contains `· 38 tok/s · high effort`), **Review Focus 3:** `olderMacGetsNoEffortRequest`
  (flags without levels → `/effort low` sends nothing, output `This model has no effort levels. Use /thinking on or off.`),
  **Review Focus 5:** the updated `narrowTerminalTruncatesModel` (width 30 → display width ≤ 30, ends `no thinking`,
  model part ends `…`).
- [ ] **Step 2: Run** `--filter "EffortCommandTests|StatusLineTests"`. Expect FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "EffortCommandTests|StatusLineTests|CommandTests|SessionTests|RenderTests|QueueCommandTests|TerminalEndToEndTests"`. PASS.
- [ ] **Step 5: Commit** `Effort: /effort in the terminal`.

### Task 8: iPhone app (the BismuthMobile repo)

**Files:**
- Modify: `BismuthMobileKit/Sources/BismuthMobileKit/Model/ChatModel.swift`, `App/ChatView.swift` (the More menu),
  `App/StatusLineView.swift`, `App/ComposerView.swift` (passes the actions to the line)
- Create: `App/EffortMenu.swift`
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/EffortModelTests.swift`; update
  `BismuthMobileKit/Tests/BismuthMobileKitTests/StatusModelTests.swift` (the three `ChatStatus` expectations gain
  `effort: EffortState(thinking: false)`)

**Interfaces — Consumes:** Task 1 only.
```swift
// ChatModel
public var effort: EffortState { EffortState(flags: flags) }
public func setEffort(_ level: String?) async   // nothing unless effort.hasLevels; on success flags.thinking = level != nil, flags.effort = level ?? flags.effort
// App
struct EffortMenuItems: View { let effort: EffortState; let onEffort: (String?) -> Void; let onThinking: (Bool) -> Void }
// StatusLineView gains: let onEffort: (String?) -> Void, let onThinking: (Bool) -> Void
```
Behaviour (R14): `EffortMenuItems` shows Off plus a Toggle per level (`EffortState.title(of:)`, checked by `isChecked`);
for an on/off model it shows one `Thinking` Toggle. In the More menu, `Menu("Effort", systemImage: "brain")` of those
items replaces the Thinking toggle when `chat.effort.hasLevels` (else the toggle stays), disabled when read-only. The
status line ends, when `status.effort` is non-nil, with the separator and a `Menu` of the same items, labelled
`Text(effort.lineText)` (`.fixedSize()`, layout priority 1, menu indicator hidden, plain).

- [ ] **Step 1: Write failing tests** (FakeMac as `StatusModelTests`): `effortComesFromFlags` (flags with levels,
  `effort: "high"`, thinking on → `chat.effort == EffortState(thinking: true, levels: L, level: "high")`, and
  `status.effort` the same), `setEffortSendsTheLevel` (→ `received` holds `.effort(level: "low")`; `flags.effort == "low"`,
  `flags.thinking == true`), `setEffortOffSendsNil` (→ `.effort(level: nil)`, `flags.thinking == false`),
  `refusedEffortKeepsFlags` (FakeMac answers `.refused("x")` → `lastError == "x"`, flags unchanged),
  **Review Focus 3:** `olderMacNeverGetsTheEffortCommand` (snapshot flags without levels → `setEffort("low")` puts no
  `.effort` in `received`; flags unchanged).
- [ ] **Step 2: Run** `swift test` in `BismuthMobileKit` with `BISMUTH_WIRE_PATH` set (through the lock). Expect FAIL.
- [ ] **Step 3: Implement** the kit, then the views. Build the app as the README says (simulator build).
- [ ] **Step 4: Run** the kit tests and the app build. PASS.
- [ ] **Step 5: Commit** (BismuthMobile repo) `Effort: menu and status line on the phone`.

---

## Order

Task 1 → Tasks 2, 3, 7 and 8 in parallel (3, 7 and 8 need only the wire; 2 needs Task 1's vocabulary) → Task 4 (needs
2 and 3) → Tasks 5 and 6 in parallel (both need Task 4). Then the whole-branch review, the full suite, and a hands-on
pass on the Mac with a temp data dir: a Qwen4 or Inkling 2 GGUF and an on/off model; the menu in the composer and from
the line; Off and back; a model switch; a narrow window. Then the phone and `bismuth-cli` on the same Mac. Merge, then
publish when the user says yes.

## Controller rulings on the planner's open questions (2026-12-18)

1. `xhigh` on the line: `extra high effort` (as planned).
2. Terminal and refusal copy: as planned.
3. gpt-oss keeps an Off item; Off sends what Thinking off sends today.
4. No separate "Default" item when the family default is known: that level shows checked while the saved effort is
   unset. When the default is unknown, the menu shows a `Default` item (checked while unset) and the line says
   `default effort`.
5. On/off models: one checkable `Thinking` item (as planned).
6. Local model server: a request without an effort uses the template's own default (as planned).
