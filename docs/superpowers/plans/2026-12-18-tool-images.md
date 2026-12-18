# Pictures from Tools Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `read_file` on an image file hands the model the picture (or its recognised text for a model that can't see),
and shows it under the step. Every tool picture gets a per-picture `Hide`, which collapses it to `Image hidden · Show`
and is saved with the chat. A setting starts new chats with tool pictures hidden. The iPhone shows the same pictures with
the same Hide/Show.

**Architecture:** `read_file` (BismuthCore) gets a `ToolImages` saver through its `ToolContext`. It saves the picture
where the chat's snapshots live and returns it as `imageForModel`, the path MCP images already use. For a text-only model
it returns `imageShown` with the recognised text. The hidden choice is a field on the tool block's `ToolBlockRecord`, so
it is saved with the chat and reaches the phone as an ordinary `blockChanged`. The phone fetches a small JPEG copy of
each picture with a new v4 request and toggles the field with another.

**Tech Stack:** Swift 6, MetalUI (Mac UI), Swift Testing, BismuthWire package (shared with the phone), Vision
(`TextRecognizer`), ImageIO, SwiftUI (phone, repo `~/Developer/BismuthMobile`).

**Spec:** `docs/superpowers/specs/2026-12-18-tool-images-design.md` (approved 2026-12-18).

## Global Constraints

- No text added to the model's prompt. A `read_file` image result carries `""` for a model that can see. A text-only
  model gets the attached-image lines (`[Text read from image "<name>":]` + text, or `[No text found in image "<name>".]`).
  An older picture gets the existing `[Earlier image from this tool result.]`. `read_file`'s tool description
  becomes "Read a text file or an image. Long text files are cut; the result says which offset to continue from."
  (controller ruling: a tool description says what the tool does, so the model knows it can open images). If
  `NoContentSteeringTests` checks tool descriptions, update that one entry on purpose; no other allowlist edits.
- Hiding is display only: a hidden picture is sent to the model exactly as a shown one is.
- `read_file` image types are `ImageIntake.imageExtensions` (the composer's), at most `ImageIntake.maxFileBytes`
  (50 MB, the composer's limit, moved from `ComposerModel.maxFileBytes`).
- Pictures decode off the main actor (`SnapshotThumbnails` on the Mac, `byPreparingForDisplay()` on the phone). A hidden
  picture is not decoded. A Hide or Show rebuilds only that block's `ToolBlockView`, and the transcript's other rows are
  not rebuilt.
- Copy, verbatim: `Hide`, `Image hidden ·` followed by a `Show` button, `Start new chats with pictures from tools hidden`,
  `That picture is gone.`, `Not supported.`, `No chat is open.`
- `RemoteProtocol.version = 4`; `RemoteProtocol.phoneVersions = 2...4`. A v2 or v3 phone keeps today's behaviour (no
  pictures, and records decode with the new keys ignored). The terminal is unchanged apart from the version number.
- `ComposerKeystrokeCostTests` budget 47 element requests per keystroke holds.
- Tests never touch the real engine, home folder, Keychain or zsh. Use the fake engine as `ToolTurnTests` and
  `MCPToolTurnTests` do, plus temp dirs, `MemorySecretStore` and `ScriptedPtySpawner`. Test images are made in code into
  temp dirs that each test removes.
- Builds and tests go through the lock, with ≥ 6 GB free:
  `lockf -k <shared build lock> swift test -j 4 --filter <X>`.
- Worktrees: `~/Developer/worktrees/bismuth/pictures-<n>`. The phone works in
  `~/Developer/worktrees/bismuthmobile/pictures-7`, with `BISMUTH_WIRE_PATH` pointing at the feature branch's
  `Packages/BismuthWire`.
- Feature branch `feat/tool-pictures` from master `ddd6d8e`; phone branch `feat/tool-pictures` in BismuthMobile.
- No bare `git stash`. Never commit `.superpowers/`. MetalUI gaps go to the MetalUI session and are not worked around.
- Commit trailers: the session's standard co-author trailers.

## Rulings made while planning

- **R1 A text-only model's picture still shows.** The model reads the recognised text, and the user still sees the
  picture under the step, as an attached image still shows its chip. It goes through `ToolOutput.imageShown` (saved, never
  sent as an image). `ToolBlockRecord.modelImage` stays nil, so `hasModelImage` is false and no "Earlier image" line is
  added.
- **R2 `hasModelImage` keys on a stored flag.** `modelImage == true` is set whenever a call's `imageForModel` was used.
  Old records keep their meaning through `origin != nil` (MCP) and `isPageLook`.
- **R3 A model that can see gets the picture only.** Its tool text is `""`, as an image-only MCP result's is. No
  recognition runs for it.
- **R4 "New chats" is fixed per chat at its first run.** A chat takes the setting the first time a run starts in it. The
  value is saved as `ChatRecord.hidesToolPictures` and never changes after that. Chats from older files, and chats
  started with the setting off, show their pictures.
- **R5 Image reads get no repeat-read note**, and they are not remembered for one. A picture is handed over afresh.
- **R6 The phone fetches pictures on demand** with `toolPicture(blockID:)`. The reply is a JPEG with its longest side at
  most 1024 px. The phone caches up to 20 in memory and none offline.
- **R7 The setting lives on the Appearance tab**, under Glass, and is stored in the settings file beside `glass`.

## Review Focus

1. A file with an image extension that isn't an image (text saved as `notes.png`, or broken bytes as `x.jpg`) should read
   as today, as lines or the binary note. Nothing is saved and no picture shows. *Test in Task 2.*
2. An image over the intake limit should get today's `Binary file, N bytes. Not shown.` with nothing saved. A very large
   pixel size within the limit is scaled by the existing model copy and thumbnail decode. *Test in Task 2.*
3. A picture file that is gone (the 50 MB snapshot trim, or a deleted chat folder) should leave the Mac with the
   placeholder and a working Hide. The phone gets `That picture is gone.`, and the model gets the earlier-image line.
   *Tests in Tasks 5 and 6.*
4. When the Mac and the phone toggle the same picture, both should end on the last write, and each device should see the
   other's change without reopening the chat. *Test in Task 6.*
5. Chat files from before this change should open with every picture shown. Their MCP and page-look pictures still go to
   the model as before. *Tests in Tasks 1 and 4.*

---

### Task 1: Wire v4 and record fields

**Files:**
- Modify: `Packages/BismuthWire/Sources/BismuthWire/ChatBlock.swift` (`ToolBlockRecord`)
- Modify: `Packages/BismuthWire/Sources/BismuthWire/ChatRecord.swift`
- Modify: `Packages/BismuthWire/Sources/BismuthWire/RemoteProtocol.swift`
- Modify: `Packages/BismuthWire/Tests/BismuthWireTests/QueueWireTests.swift` (the version test moves to v4)
- Test: `Packages/BismuthWire/Tests/BismuthWireTests/ToolPictureWireTests.swift` (create)

**Interfaces — Produces:**
```swift
// ToolBlockRecord (init gains both, last, defaulting to nil)
public var pictureHidden: Bool?   // true: the step's picture is collapsed; nil shows it (never stored as false)
public var modelImage: Bool?      // true: snapshotFile is also the picture the model was given; nil in older files
public var hasModelImage: Bool { isPageLook || (status == .done && snapshotFile != nil && (origin != nil || modelImage == true)) }
// ChatRecord: public var hidesToolPictures: Bool?   // key "hidesToolPictures" in CodingKeys and knownTopKeys; nil unless true
// RemoteRequest (v4): case toolPicture(blockID: String), setPictureHidden(blockID: String, hidden: Bool)
// RemoteReply: case picture(blockID: String, jpeg: Data)   // add "picture" to knownCases
RemoteProtocol.version = 4; RemoteProtocol.phoneVersions = 2...4
```

- [ ] **Step 1: Write failing tests.** `recordPictureFieldsRoundTrip`, and `nilPictureFieldsAreNotWritten` (the encoded
  JSON contains neither `"pictureHidden"` nor `"modelImage"`). **Review Focus 5:** `olderToolRecordDecodes` (a record
  JSON without the keys gives both nil; an MCP record with `snapshotFile` still has `hasModelImage`; a done `web_look`
  still has it). `readFileWithModelImageHasModelImage`, `readFileWithoutModelImageHasNone`,
  `chatRecordHidesToolPicturesRoundTrips` (absent → nil, and nil is not written), `pictureRequestsRoundTrip`,
  `pictureReplyRoundTrips`, `versionsAre4And2to4`, `negotiateV3PhoneWithV4MacPicks3`
  (`negotiate(phone: 2...3, mac: 2...4) == .success(3)`). Replace `versionsAre3And2to3`.
- [ ] **Step 2: Run** `swift test --package-path Packages/BismuthWire` (through the lock). Expect compile failures.
- [ ] **Step 3: Implement** the fields and cases. In this repo's exhaustive switches over `RemoteRequest` and
  `RemoteReply` (the control server and the terminal), add the minimal case: the server replies
  `.refused("Not supported.")` until Task 6. The phone's switches are Task 7's.
- [ ] **Step 4: Run** the wire tests, then `swift build` (through the lock). Expected: PASS, and it builds.
- [ ] **Step 5: Commit** `Wire v4: tool picture requests and record fields`.

### Task 2: `read_file` reads images

**Files:**
- Modify: `Sources/BismuthCore/Tools/ToolTypes.swift`, `Sources/BismuthCore/Tools/Builtin/FileTools.swift`,
  `Sources/BismuthCore/Images/ImageIntake.swift`, `Sources/BismuthCore/Images/ImagePolicy.swift`,
  `Sources/BismuthKit/Chat/ComposerModel.swift` (`maxFileBytes` refers to `ImageIntake.maxFileBytes`)
- Test: `Tests/BismuthCoreTests/Tools/ReadFileImageTests.swift` (create; render test text the way `TextRecognizerTests`
  does, and use `ImageIntakeTests.makeImage` for pictures)

**Interfaces — Produces:**
```swift
public struct ToolImages: Sendable {
    public var canSee: Bool
    /// Saves engine-ready bytes (data, file extension) where the chat's snapshots live; returns the saved file.
    public var save: @Sendable (_ data: Data, _ fileExtension: String) throws -> URL
    public init(canSee: Bool, save: @escaping @Sendable (Data, String) throws -> URL)
}
// ToolContext: public var images: ToolImages?   (init parameter `images: ToolImages? = nil`, last). nil: images read as today.
// ToolOutput:  public var imageShown: URL?      (init parameter `imageShown: URL? = nil`, last)
//   An image the tool saved in the chat's snapshot store that the step shows but the model is not given.
// ImageIntake
public static let maxFileBytes = 50 << 20
/// PNG and JPEG unchanged; any other decodable format as PNG (first frame, orientation applied). nil when it does not decode.
public static func modelReady(_ data: Data, typeHint: String?) -> (data: Data, ext: String, width: Int, height: Int)?
// ImagePolicy — the text-only branch of userContent, shared:
public static func textOnlyContent(name: String, recognized: String, budgetChars: Int) -> String
```

Behaviour:
- An image is a file whose extension, lowercased, is in `ImageIntake.imageExtensions`. Before today's line reading, an
  image read takes over when `context.images != nil`, the file size is ≤ `maxFileBytes`, `modelReady` decodes it and
  `save` succeeds. If any of these fails, the read goes on exactly as today.
- `canSee` → `ToolOutput(text: "", imageForModel: saved)`. Otherwise → `TextRecognizer.recognize(saved)`, then
  `ToolOutput(text: textOnlyContent(name: <last component of the model's path>, recognized:, budgetChars:
  resultBudgetTokens * 4), imageShown: saved)`.
- `offset` and `limit` are ignored for an image. Reading, decoding and recognition stay off the caller's actor.
- `ingestSync` uses `modelReady`, and `ImageIntakeTests` pass unchanged. `userContent` calls `textOnlyContent` for its
  text-only branch.

- [ ] **Step 1: Write failing tests:** `imageToSeeingModelIsHandedOver` (8×8 PNG: `imageForModel` exists with the
  original bytes, `text == ""`, `imageShown == nil`), `tiffIsSavedAsPNG` (saved extension `png`),
  `imageToTextOnlyModelGetsRecognisedText` (rendered "HELLO 42": text has the prefix
  `[Text read from image "note.png":]\n` and contains `HELLO`, `imageShown` is set, `imageForModel == nil`),
  `blankImageToTextOnlyModelSaysNoText` (`== "[No text found in image \"blank.png\".]"`),
  `withoutImagesKeepsBinaryNote` (`images: nil` → `Binary file, N bytes. Not shown.`),
  `saveFailureFallsBackToBinaryNote`, `outsideScopeStillRefused`, and `textOnlyContentMatchesAttachedImages` (the
  `userContent` text-only output for one image equals `textOnlyContent`). **Review Focus 1:**
  `fakeImageExtensionReadsAsBefore` (text in `notes.png` gives its lines; bytes with NULs in `x.jpg` give the binary
  note; `save` is never called). **Review Focus 2:** `imageOverIntakeLimitGetsBinaryNote` (a PNG header truncated out to
  `maxFileBytes + 1` → binary note, `save` never called).
- [ ] **Step 2: Run** `--filter ReadFileImageTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ReadFileImageTests|FileToolsTests|ImageIntakeTests|ImagePolicyTests|RepeatReadTests|ComposerImageTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `read_file: hand image files to the model, or their text`.

### Task 3: Image reads in chat turns

**Files:**
- Modify: `Sources/BismuthKit/Tools/ToolTurn.swift` (`run`), `Sources/BismuthCore/Chat/ChatLog.swift` (`wireMessages`)
- Test: `Tests/BismuthKitTests/ReadFileImageTurnTests.swift` (create; fake engine with `canSeeImages` in the script,
  `ToolRegistry(tools: [ReadFileTool()])`, a temp folder added to the readable scopes as `NoContentSteeringTests`' rig
  does)

**Interfaces — Consumes:** Task 1 (`modelImage`, `hasModelImage`) and Task 2 (`ToolImages`, `imageShown`).

Behaviour (keep `run`'s current shape):
- The `ToolContext` gets `images: ToolImages(canSee: app.loadedCanSeeImages, save:)`. The closure saves through
  `app.snapshotStore` under block id `"read-\(UUID().uuidString)"` and returns `store.url(chatID:file:)`.
- `snapshotFile = (out.imageForModel ?? out.imageShown)?.lastPathComponent` (unless stopped, as today). Set
  `record.modelImage = true` when `imageForModel` was used.
- R5: when the output carries a picture, skip `repeatReadNote` entirely.
- `wireMessages`: the earlier-picture line is `record.isPageLook ? <page line> : "\n[Earlier image from this tool result.]"`.
  Existing output is unchanged.

- [ ] **Step 1: Write failing tests:** `visionModelGetsThePictureAndStepShowsIt` (`snapshotFile` has the prefix `read-`,
  `modelImage == true`, the sent tool message has one existing `imagePaths` entry and content `""`),
  `textOnlyModelGetsTextAndStepStillShowsPicture` (`snapshotFile` set, `hasModelImage == false`, content has the prefix
  `[Text read from image`, `imagePaths == nil`, no engine refusal), `rereadOfImageHasNoRepeatNote`,
  `olderPictureGoesAsEarlierImageLine` (three image reads with a seeing model: the oldest tool message has no
  `imagePaths` and ends with `\n[Earlier image from this tool result.]`), `stepTitleIsReadPath`
  (`ToolBlockView.title(record) == "Read <path>"`).
- [ ] **Step 2: Run** `--filter ReadFileImageTurnTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ReadFileImageTurnTests|ToolTurnTests|MCPToolTurnTests|ChatLogToolTests|ChatLogTests|NoContentSteeringTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Chat: image reads show under the step and reach the model`.

### Task 4: Hidden state, saved, and the new-chat setting

**Files:**
- Modify: `Sources/BismuthCore/Chat/ChatLog.swift`, `Sources/BismuthCore/Chat/SettingsStore.swift`,
  `Sources/BismuthKit/App/ChatSession.swift` (init, `startRun`), `Sources/BismuthKit/Tools/ToolTurn.swift`,
  `Sources/BismuthKit/App/AppModel.swift` (`start`, `persist`, setting)
- Test: `Tests/BismuthCoreTests/Chat/ChatLogPictureTests.swift`, `Tests/BismuthKitTests/ToolPictureHideTests.swift`

**Interfaces — Consumes:** Task 1 (`pictureHidden`, `hidesToolPictures`). **Produces:**
```swift
// ChatLog: only for a tool block with a snapshotFile. Sets pictureHidden (true or nil), journals .updated, and leaves
// toolRevision alone. Returns whether anything changed.
@discardableResult public mutating func setPictureHidden(_ blockID: String, _ hidden: Bool) -> Bool
// ChatSession
public func setPictureHidden(_ blockID: String, hidden: Bool)   // log, then app.persist when changed
var toolPicturesStartHidden: Bool?   // init(app:) nil; init(record:) record.hidesToolPictures ?? false
// SettingsStore (file key "hideToolPicturesInNewChats"; false when absent)
public var hideToolPicturesInNewChats: Bool
public func setHideToolPicturesInNewChats(_ on: Bool) throws
// AppModel
private(set) var hideToolPicturesInNewChats: Bool        // read in start() beside glass
func setHideToolPicturesInNewChats(_ on: Bool)           // set now; saved behind on persistChain, as setGlass is
```
Behaviour: `startRun` sets `toolPicturesStartHidden = app.hideToolPicturesInNewChats` when it is nil (R4). When
`ToolTurn.run` gives a record a picture and `toolPicturesStartHidden == true`, it sets `record.pictureHidden = true` in
the same update. `persist` writes `record.hidesToolPictures = session.toolPicturesStartHidden == true ? true : nil`.

- [ ] **Step 1: Write failing tests.** ChatLog: `setPictureHiddenFlipsAndJournals`, `showingStoresNil`,
  `setPictureHiddenDoesNotBumpToolRevision`, and `setPictureHiddenIgnoresBlocksWithoutPicture` (returns false, no
  journal entry). Kit: `hideIsSavedWithTheChat` (hide, then reload the record from the store → `pictureHidden == true`),
  `settingOnHidesPicturesInNewChat`, `settingOffShowsThem`, and `settingChangeDoesNotAffectStartedChat` in both
  directions. Then `reopenedChatKeepsItsChoice` (a record with `hidesToolPictures: true` and the setting off → the new
  picture is hidden) and `settingIsSavedAndReadBack` (`SettingsStore` round trip; absent → false). **Review Focus 5:**
  `olderChatFileStartsShown` (a record without the key, with the setting on → a new picture is shown, and the old ones
  have `pictureHidden == nil`).
- [ ] **Step 2: Run** `--filter "ChatLogPictureTests|ToolPictureHideTests"`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ChatLogPictureTests|ToolPictureHideTests|ReadFileImageTurnTests|ChatSessionTests|ChatStoreTests|LogJournalTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Pictures: hidden per picture, saved, and a new-chat setting`.

### Task 5: The Mac window, Hide and Show

**Files:**
- Modify: `Sources/BismuthKit/Chat/ToolBlockView.swift` (`ToolBlockView`, `PageLinks`, `SnapshotThumbnail`),
  `Sources/BismuthKit/Chat/ChatBlockViews.swift`, `Sources/BismuthKit/Chat/ChatView.swift`,
  `Sources/BismuthKit/Chat/ChatUI.swift` (`ChatHost`), `Sources/BismuthKit/Settings/AppearanceSettingsView.swift`
- Test: extend `Tests/BismuthKitTests/ToolBlockViewTests.swift`, `Tests/BismuthKitTests/SettingsWindowTests.swift`

**Interfaces — Consumes:** Task 4 (`ChatSession.setPictureHidden`, the AppModel setting).
```swift
// ChatHost requirement, with a no-op default in an extension (test stubs need nothing):
func setPictureHidden(_ blockID: String, hidden: Bool)
// ChatBlockView and ToolBlockView: var onPictureHidden: ((String, Bool) -> Void)?   (presence compared in ==)
// PageLinks: + hidden: Bool, onPictureHidden: ((String, Bool) -> Void)?
// SnapshotThumbnail: + label: String   ("Page snapshot" for web_ calls, "Picture" otherwise)
```
Behaviour:
- Shown: the thumbnail as today, then one row with `Hide` (11 pt, `.mutedInk`, plain) and, for web calls,
  `Open in Safari`.
- Hidden: one row with `Text("Image hidden ·")` (11 pt, `.mutedInk`) and a plain `Show` button. `Open in Safari` stays
  for web calls. No `SnapshotThumbnail` is built, so nothing is decoded.
- No Hide control when `onPictureHidden` is nil. `ChatView` passes `{ id, hidden in host.setPictureHidden(id, hidden: hidden) }`.
- Appearance tab: a `Toggle` labelled `Start new chats with pictures from tools hidden`, under Glass.
- Accessibility ids: `snapshot-<id>` (as today), `snapshot-hide-<id>`, `snapshot-hidden-<id>` (the row),
  `snapshot-show-<id>`, `settings-appearance-hide-tool-pictures`.

- [ ] **Step 1: Write failing tests:** `pictureShowsHideControl`, `hideCallsHost` (click `snapshot-hide-k1` → the stub
  records `("k1", true)`), `hiddenRecordShowsOneLine` (`snapshot-hidden-k1` and `snapshot-show-k1` present, `snapshot-k1`
  absent), `showCallsHost`, `hiddenPictureIsNotDecoded` (after render and a settle, `ui.snapshots.bitmaps["k1"] == nil`),
  `hidingRebuildsOnlyThatBlock` (a real session with two picture blocks: `ToolBlockView.buildCount` goes up by exactly 1
  after `setPictureHidden`), `readFilePictureShowsUnderStep` (no `open-in-safari-<id>`), and
  `appearanceToggleSavesSetting`. **Review Focus 3:** `missingPictureFileKeepsPlaceholderAndHide` (the `snapshotFile`
  names a file that does not exist → the placeholder and `snapshot-hide-<id>` show, with no crash).
- [ ] **Step 2: Run** `--filter "ToolBlockViewTests|SettingsWindowTests"`. Expect failures.
- [ ] **Step 3: Implement.** Report any MetalUI gap (do not work around it), and stop and say so in the report.
- [ ] **Step 4: Run** `--filter "ToolBlockViewTests|SettingsWindowTests|ChatViewTests|BrowseInAppTests|ComposerKeystrokeCostTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Pictures: Hide and Show in the window, and the setting`.

### Task 6: Control server, pictures for phones

**Files:**
- Modify: `Sources/BismuthKit/Remote/ControlServer.swift`
- Create: `Sources/BismuthKit/Remote/PhonePicture.swift`
- Test: `Tests/BismuthKitTests/ControlPictureTests.swift` (create)

**Interfaces — Consumes:** Task 1 wire and Task 4 `setPictureHidden`. **Produces:**
```swift
enum PhonePicture {
    static let longestSide = 1024
    static let quality = 0.8
    /// A JPEG copy, orientation applied, longest side at most 1024 px, never enlarged; nil when it can't be read.
    nonisolated static func jpeg(at url: URL) -> Data?
}
// Client: var hasToolPictures: Bool { version >= 4 }
```
Behaviour:
- `.toolPicture(blockID)`: a client below v4 gets `.refused("Not supported.")`. With no session, the reply is
  `.refused("No chat is open.")`. When the block isn't a tool with a `snapshotFile`, the file is gone, or the copy fails,
  the reply is `.refused("That picture is gone.")`. Otherwise it is `.picture(blockID:, jpeg:)`, with the copy made off
  the main actor from `app.snapshotStore.url(chatID:file:)`.
- `.setPictureHidden(blockID, hidden)`: the same first two refusals apply. A block with no picture gets
  `That picture is gone.` Otherwise the server calls `session.setPictureHidden` and replies `.ok`. Followers learn of it
  through the existing journal `blockChanged`, with no new event.

- [ ] **Step 1: Write failing tests:** `v4PhoneGetsPictureJPEG` (the reply decodes as a JPEG with longest side ≤ 1024),
  `v3PhonePictureRequestsRefused`, `setPictureHiddenFromPhoneHidesOnMac` (session record `pictureHidden == true`, and
  saved), `macHideReachesPhoneAsBlockChanged`, `phoneCopyCapsLongestSide` (3000×2000 → 1024×683) and
  `phoneCopyNeverEnlarges` (200×100 stays 200×100). **Review Focus 4:** `bothDevicesToggleEndOnLastWrite` (phone Hide,
  then window Show → the record's `pictureHidden == nil`, and the phone's last `blockChanged` carries nil). **Review
  Focus 3:** `pictureFileGoneIsRefused` (file removed → `That picture is gone.`).
- [ ] **Step 2: Run** `--filter ControlPictureTests`. Expect failures.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter "ControlPictureTests|ControlServerTests|PhoneControlTests|ControlQueueTests|ControlActionTests|TerminalEndToEndTests"`. Expected: PASS.
- [ ] **Step 5: Commit** `Pictures: control server requests for phones`.

### Task 7: iPhone app (repo `~/Developer/BismuthMobile`)

**Files:**
- Modify: `BismuthMobileKit/Sources/BismuthMobileKit/Model/ChatModel.swift`, `App/MessageViews.swift` (`ToolCardView`),
  `BismuthMobileKit/Tests/BismuthMobileKitTests/FakeMac.swift`
- Test: `BismuthMobileKit/Tests/BismuthMobileKitTests/ToolPictureModelTests.swift` (create)

**Interfaces — Consumes:** Task 1 wire only.
```swift
// ChatModel
public var supportsToolPictures: Bool { connection.negotiatedVersion >= 4 }
/// The picture's JPEG. Cached in memory (at most 20; the least recently used go first), one request per block at a time,
/// cleared when the open chat changes. nil when unsupported, refused or offline.
public func picture(_ blockID: String) async -> Data?
public func setPictureHidden(_ blockID: String, hidden: Bool) async   // a refusal sets lastError
```
Views: `ToolCardView` gets a picture row when `record.snapshotFile != nil && app.chat.supportsToolPictures`.
- Hidden (`record.pictureHidden == true`): `Text("Image hidden ·")` and a `Show` button.
- Shown: the picture from `picture(_:)`, decoded with `UIImage(data:)` and `byPreparingForDisplay()`, `scaledToFit`,
  at most 240 pt high, corner radius 8, followed by a `Hide` button. A secondary-fill placeholder 120 pt high stands in
  until it loads, or when the fetch fails.
- Buttons are disabled when `!canAct`. A v3 Mac shows nothing new.

- [ ] **Step 1: Write failing tests:** `pictureFetchedOnceAndCached` (two calls → FakeMac sees one `toolPicture`),
  `noPictureRequestOnV3Mac`, `cacheDropsLeastRecentPast20`, `cacheClearedOnChatChange`, `setPictureHiddenSendsRequest`,
  `refusedPictureIsNil`, and `blockChangedCarriesHiddenState` (an event with `pictureHidden: true` updates the model's
  block).
- [ ] **Step 2: Run** `swift test --package-path BismuthMobileKit` with `BISMUTH_WIRE_PATH` set. Expect failures.
- [ ] **Step 3: Implement** the kit, then the views. Build the app as the repo's README says (simulator build).
- [ ] **Step 4: Run** the kit tests and the app build. Expected: PASS.
- [ ] **Step 5: Commit** (BismuthMobile repo) `Pictures: tool pictures with Hide and Show`.

---

## Order

Tasks 1 and 2 run in parallel, then Task 3, then Task 4. Tasks 5 and 6 then run in parallel (both consume Task 4). Task 7
needs only Task 1 and can start once Task 1 is merged into the feature branch. After that come the whole-branch review,
the full suite, a hands-on pass on the Mac (temp data dir, a seeing and a text-only model) plus the phone, then merge, and
publish on the user's yes.
