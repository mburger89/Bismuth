# Saved Chats Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** chats the model has read are kept on disk in shared pieces, so going back to one, or starting a new one, reads less.

**Architecture:** the engine helper copies llama.cpp's saved sequence, cuts it by position, and hands the pieces to a file store in
`BismuthCore`. The app only sends settings, chat ids and "this turn is over", and works on the files directly for size, clearing
and deleting. Task 1 proves the cutting; nothing else starts before it passes. Task 2 adds the store and the messages. Tasks 3
(engine) and 4 (app) touch different files and may run at the same time. Task 5 measures and checks the whole.

**Tech stack:** Swift 6, Swift Testing, llama.cpp b13468 (C API), CryptoKit (SHA-256), MetalUI.

**Spec:** docs/superpowers/specs/2026-12-24-saved-chats-design.md

## Global constraints

- GGUF engine only. No change to llama.cpp. The MLX engine and sliding-window models work as today.
- No reply waits for a write. Any problem with a save means a normal read, never an error the user sees.
- The same text as without it, with the existing exception for near ties. MTP and DFlash 2 keep guessing after a restore.
- Piece: 512 positions. Limit: 5 GB. No save under 10 GB free disk, none for a chat over half the limit, none when memory is short.
- Save 20 s after the end of a turn or its read-ahead; also before another chat, an unload and a stop. Never between tool calls.
- Restore only when it saves at least 1,000 tokens over what memory has. A start is kept only from 1,000 tokens.
- Stopping the helper waits at most 5 s for a save.
- Files: folders 0700, files 0600, left out of Time Machine. Logs never hold tokens, text or chat names.
- Tests use temp folders, never the real data folder, Keychain or home. They never download.
- Anything that loads a model: message the other local sessions, 60 % memory free, hold the shared GPU lock for the whole job, one
  model at a time. Agents wait for the lead's go. Live tests stay behind `BISMUTH_LIVE=1`.
- Slow independent checks run side by side only when no model is loaded. No private paths or names in committed files.

## Review focus

- A chat deleted while its save is being written: nothing of it may appear on disk afterwards (Tasks 2 and 3).
- The helper killed in the middle of a write: the next start finds the older save or none, never a mixed one (Task 2).
- A reply stopped by the user, or that failed: the save must match what the next prompt really shares (Task 3).
- A chat template that writes the current time: every new chat makes a new start, and these must not pile up (Task 2: 4 per key).
- The model file replaced under the same name: old saves must not be used (Task 2, key).

---

### Task 1: Cut and join the saved state (the proof)

**Files:**
- Create: `Sources/BismuthEngine/SeqState.swift`
- Test: `Tests/BismuthEngineTests/SeqStateTests.swift`, `Tests/BismuthEngineTests/LiveSeqStateTests.swift`

**Interfaces, produced:**

```swift
/// llama.cpp b13468's `llama_state_seq_get_data` bytes, read strictly. Offsets only; nothing is copied while parsing.
struct SeqState {
    enum Problem: Error { case layout(String) }
    static let supportedBuild = 13468
    /// `fixedBytes`: the size of the same sequence with LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY, less its 8-byte head.
    init(_ blob: Data, fixedBytes: Int) throws(Problem)
    let layout: Layout              // Codable, Equatable: ext or not, rotations, type and row size of every K and V tensor
    let positions: [Int32]          // one per cell, in the blob's order
    let fixed: Range<Int>           // the recurrent part, empty when there is none
    /// The cells whose position lies in `range`: their head records, then each tensor's rows.
    func cut(_ range: Range<Int>) -> Data
    /// A blob `llama_state_seq_set_data` takes. `cuts` in position order.
    static func join(layout: Layout, cuts: [Data], fixed: Data) throws(Problem) -> Data
}
```

**What the blob holds**, all little-endian and unaligned: `u32` magic, `i32` sequence; `u32` streams (must be 1), `u32` cells; per cell
`i32` position, `u32` count (must be 1), an optional 12-byte extension (`i32` x, y, token), `i32` sequence; `u32` v_trans (must be 0),
`u32` layers, `n_rot_k`, `n_rot_v`; for every layer's K, then every layer's V: `i32` type, `u64` row size, rows in cell order; then the fixed
part. V tensors can be missing for a layer. Whether the extension is there is found by trying both: exactly one must make every count,
sequence id and size fit, and end exactly where the fixed part starts.

- [ ] Tests on blobs built by hand (two layers, rows of 3 and 5 bytes, cells not in position order), with and without extension and
  fixed part:
  - `cutsJoinToTheSameState`: cutting at 0, 4, 8, 11 and joining gives a blob with the same positions, and for every position the
    same rows; joining the single cut `0..<11` of an ordered blob gives the same bytes.
  - `cellsSharingAPositionStayTogether`: five cells at position 4 (a picture) all land in `4..<8`.
  - `anythingOddIsRefused`: a wrong stream count, `v_trans` 1, a cell count of `UInt32.max`, a row size that overflows, one byte
    missing, one byte extra each throw and never trap.
- [ ] Run `swift test --filter SeqStateTests`: fails to compile. Implement. Run again: passes.
- [ ] Live test `restoredStateWritesTheSameReply`, per model given by environment variable: read a prompt of about 3,000 tokens,
  take the state of sequence 0, cut it into 512s plus the rest, join, clear the memory, set it back, then write 40 tokens at
  temperature 0. Equal to the tokens written without the round trip. Also `pieceBytesDoNotDependOnWhatFollows`: the pieces of the first
  1,024 positions are the same from a 1,500-token and a 3,000-token prompt with the same beginning, or the difference is reported.
- [ ] The same for each drafter: MTP's own context cut and joined the same way; DFlash 2's cache copied whole, since it keeps a
  2,048-token window. `draftedTokens > 0` in the restored reply, and the share of accepted guesses within 5 points of the original.
- [ ] Before the DFlash 2 run: its file (1.1 GB) is no longer on this Mac. Download it only with the user's yes, and delete it after Task 5.
- [ ] Run live, one model at a time, on: Qwen3.5 4B (hybrid, small), then Qwen3.8 27B with MTP, with DFlash 2 and with a picture in
  the prompt. Print sizes: per 1,000 tokens, fixed part, each drafter's part; and milliseconds for copy, cut, join and set.
- [ ] Commit, and report to the lead.

**Stop line:** if the state can't be cut and joined with the same reply on both models, stop; the user chooses again. If only a
drafter's part or pictures fail, stop too and tell the user what it costs before going on.

### Task 2: The store and the messages

**Files:**
- Create: `Sources/BismuthCore/SavedChats/SavedChatStore.swift`, `SaveKey.swift`, `PieceHash.swift`
- Modify: `Sources/BismuthCore/Engine/EngineWire.swift`, `BismuthPaths.swift` (`savedChatsDirectory`, `SavedChats`)
- Test: `Tests/BismuthCoreTests/SavedChatStoreTests.swift`, `SaveKeyTests.swift`

**Interfaces, produced:**

```swift
public struct SavedChatsParams: Codable, Sendable, Equatable { public var folder: String; public var limitBytes: Int64 }
// LoadParams.savedChats: SavedChatsParams?   nil = off, also when absent on the wire
// GenerateParams.chatID: UUID?               nil = nothing is saved; only a start may be used
// EngineMethod.turnEnded = "chat.turnEnded"  params ChatNote { chatID }: the turn is over, the 20 s start
// EngineMethod.forget    = "chat.forget"     params ChatNote: drop it, and refuse later saves of that chat
// EngineMethod.flush     = "chats.flush"     save what is due now; answers when it is on disk
// EngineMethod.saving    = "chats.saving"    params { on: Bool }: stop or go on saving with the loaded model; off drops what waits
// GenerateResult.restoredTokens: Int?        read from disk instead of by the model

public struct SaveKey { static func make(model: URL, kvCache: KVCacheType, build: String, drafter: URL?, projector: URL?,
                                         contextLength: Int?) throws -> SaveKey; let name: String }
public enum SavedItem { case token(Int32); case picture(id: String, positions: Int) }
/// Hashes of the whole pieces of `items`, each over the key, the hash before it and its own items. A picture is never split: the
/// piece ends before or after it, so pieces can be shorter or longer than 512 positions.
public enum PieceHash { static func pieces(_ items: [SavedItem], key: SaveKey) -> [(hash: String, positions: Range<Int>)] }

public struct SavedPoint: Codable, Sendable {
    public var itemsHash: String, positions: Int, pieces: [String]   // hashes, in order
    public var layout: Data                                          // SeqState.Layout, encoded by the engine
    public var drafterState: [Float]
}
/// What one save writes. `cut` is asked only for pieces that are not on disk yet.
public struct PendingSave: Sendable {
    public var point: SavedPoint
    public var tail: Data, fixed: Data                               // positions after the last whole piece; the unsplittable part
    public var drafterTail: Data?                                    // the drafter's own tail, or its whole cache when it is windowed
    public var cut: @Sendable (Range<Int>) -> (model: Data, drafter: Data?)
}
public struct FoundSave: Sendable { public var point: SavedPoint; public var pieces: [(model: Data, drafter: Data?)]
                                    public var tail: Data, fixed: Data; public var drafterTail: Data?; public var isStart: Bool }
public final class SavedChatStore: Sendable {
    public init(folder: URL, limitBytes: Int64, freeDisk: @Sendable () -> Int64)
    /// Writes the missing pieces, then the point, then the index. `chat` nil saves a start.
    public func save(_ save: PendingSave, chat: UUID?, key: SaveKey) throws
    /// The longest usable save for `items`: the chat's own point, else a start, else (no fixed part) the longest run of pieces.
    public func find(_ items: [SavedItem], chat: UUID?, key: SaveKey) -> FoundSave?
    public func delete(chat: UUID); public func clear(); public func bytesUsed() -> Int64
}
```

- [ ] Tests, each on a temp folder with small made-up pieces:
  - `sharedBeginningIsStoredOnce`: two chats with 3 common pieces and 1 own each leave 5 piece files.
  - `deletingAChatKeepsWhatAnotherUses`, `deletingTheLastUserRemovesThePieces`.
  - `overTheLimitTheOldestChatGoesFirstThenStarts`, `theChatBeingSavedStays`, `aChatOverHalfTheLimitIsNotSaved` (its older save stays).
  - `underTenGigabytesFreeNothingIsWritten`.
  - `aTruncatedOrChangedFileIsNoSave`: for the index, a point and a piece in turn; `find` returns nil and the bad file is gone.
  - `aWriteCutShortLeavesTheOldSave`: stop after the pieces, and after the point; a new store finds the old point and removes strays.
  - `aFifthStartReplacesTheOldest`, `filesArePrivateAndOutOfBackups` (0700, 0600, `isExcludedFromBackup`).
  - `twoStoresOnOneFolder`: `delete` from one while the other saves leaves nothing of that chat.
  - Key: another size, date, cache type, build, drafter or projector changes it; context length only when it is given.
  - Wire: old JSON without the new fields decodes, and nil fields are not written.
- [ ] Run `swift test --filter "SavedChat|SaveKey"`: fails. Implement: temporary name, then rename; a header with format version, length and
  SHA-256 on every file; one `flock` file in the folder around every change, because app and helper both write. Run: passes.
- [ ] Commit.

### Task 3: The engine saves and restores

**Files:**
- Create: `Sources/BismuthEngine/ChatSaver.swift` (when and what to save), `Sources/BismuthEngine/LlamaGeneration+Saving.swift` (copying out
  and putting back)
- Modify: `LlamaGeneration.swift` (prefix reuse and checkpoints), `Drafter.swift`, `MTPDrafter.swift`, `DFlashDrafter.swift`, `EngineServer.swift`
- Test: `Tests/BismuthEngineTests/ChatSaverTests.swift`, `LiveSavedChatTests.swift`

**Interfaces:**
- Consumes: `SeqState`, `SavedChatStore`, `PieceHash`, `SaveKey`, the messages of Task 2.
- Produces: `Drafter.copyState(upTo position: Int) -> Data?` and `Drafter.restore(_ data: Data, position: Int, mark: DraftMark?) -> Bool`.
- `ChatSaver` takes its clock, memory check and store from outside, so its rules are tested without a model.

**Which point a chat keeps:**

| Last turn | Point |
| --- | --- |
| No tools | sequence 1, the checkpoint of its only prompt |
| Tools, read-ahead finished | sequence 1, the read-ahead's checkpoint |
| Tools, no finished read-ahead | the checkpoint of the turn's first prompt |
| Model without checkpoints | `cachedItems`, all of it |

A prompt is a turn's first when its last message is the user's. Before the turn's second prompt replaces sequence 1, its fixed part is
copied to memory (`PARTIAL_ONLY`), with the drafter's mark. The splittable rows are cut later from the live state, but only if the
current items still begin with the point's items; otherwise the copy is dropped. DFlash 2's window has moved on by then, so its
cache is copied when a checkpoint is taken for a chat that can be saved.

- [ ] `ChatSaver` tests with a fake clock and store:
  - `savesTwentySecondsAfterTheTurn`, `aNewRequestRestartsTheWait`, `aToolCallAloneStartsNoWait` (no `turnEnded`, no save).
  - `anotherChatSavesFirst`, `unloadSavesFirst`, `flushAnswersWhenWritten`, `readAheadResetsTheWait`.
  - `anUnchangedPointIsNotWrittenAgain`, `aSecondSaveWaitsForTheFirst`.
  - `aForgottenChatIsNeverWritten`: forget during the wait, and during the write.
  - `noSaveWithoutAChatID`, `noSaveWhenMemoryIsShort` (pressure level above normal, or free memory under twice the copy).
  - The table above, one test a row, plus a cancelled and a failed reply.
- [ ] Implement `ChatSaver` and the copying. Copy on the generation queue; cut, hash and write on a background queue. Free the copy
  after the write.
- [ ] The start: in `EngineServer`, render the prompt again with the first user message replaced, and take the common tokens less
  `cardHeaderMargin`. When it has 1,000 tokens or more, no start is saved for it and the read begins before it, split the read there once and
  copy its fixed part. It is written with the chat's next save.
- [ ] Restore in `runGeneration`, after memory's own prefix is known and before `alignDrafter`: ask the store, join, set sequence 0, copy it to
  sequence 1 as the checkpoint, restore the drafter. A failure at any step clears both sequences and reads normally. A layout that
  is refused turns saving off until the next load, with one line in the log.
- [ ] Live tests on Qwen3.5 4B, then the 27B: chat A, chat B, back to A; the same after a helper restart; a new chat C with the same
  instructions; A after a turn with tools, with and without read-ahead; A with another context length; A with a picture. In every
  case the reply at temperature 0 equals a normal read's, `restoredTokens` is as expected, and guesses are drafted.
- [ ] Run `swift test --filter "ChatSaver|SeqState|Checkpoint|Draft|PromptItem"`, then commit.

### Task 4: The app

**Files:**
- Create: `Sources/BismuthKit/App/AppModel+SavedChats.swift`
- Modify: `SettingsStore.swift`, `ModelsSettingsView.swift`, `AppModel.swift`, `ChatSession.swift`, `ReadAhead.swift`, `EngineClient.swift`,
  `Sources/BismuthFakeEngine/main.swift`
- Test: `Tests/BismuthKitTests/SavedChatsAppTests.swift`

**Interfaces:** consumes the messages and `SavedChatStore` of Task 2. Produces `SettingsStore.keepReadChats: Bool` (true when unset),
`AppModel.setKeepReadChats(_:)`, `clearSavedChats()`, `savedChatsBytes`, `EngineClient.stop(savingFor: Duration = .seconds(5))`.

- [ ] Tests against the fake engine, which records what it is sent:
  - `chatRepliesCarryTheirChatID`: also the read-ahead's; summaries and the model server send none.
  - `turnEndedComesOnceAfterTheLastToolStep`: a reply with two tool calls sends one; a stopped reply sends one as well.
  - `stopSavesFirst`: `chats.flush` comes before the helper ends. `aHungHelperIsStoppedAfterFiveSeconds`. An MLX helper gets no flush.
  - `deletingAChatForgetsThenDeletes`: `chat.forget`, then the files; without a running helper, only the files.
  - `turningItOffDeletesEverySave`: `chats.saving` off comes first, without a reload, and the next load has no `savedChats`.
  - `clearKeepsTheSwitchOn`.
- [ ] Implement. The quit path in `runShutdown` keeps its order; its last `engine.stop()` does the saving. The helper dies on SIGTERM at
  once today, so the flush has to come before the signal.
- [ ] Settings, Models tab, under its own header, with these texts: "Keep read chats on disk"; "Going back to a chat starts faster. Uses
  up to 5 GB."; "Using 2.3 GB"; button "Clear". Read the size when the tab opens and after Clear, off the main actor.
- [ ] Run `swift test --filter "SavedChatsApp|ReadAhead|Settings"`, then commit.

### Task 5: Measure, check, document

- [ ] Whole test suite, holding the shared lock. All green.
- [ ] Timed, in holds of a few minutes, on the 27B with MTP and with DFlash 2; two runs each, saving on against off: first word after
  switching chats, after a restart and in a new chat, at about 4,000 and 8,000 tokens; first word on return right after a turn
  with tools; reply speed after a restore; how long a save delays the next request; extra memory during a save; megabytes written per turn.
- [ ] Goals: return to a 4,000-token chat with the model loaded in under 1.5 s to the first word (about 21 s today); reply speed after
  a restore within 5 % of normal; a request during a save delayed by under 0.3 s. A miss is a finding for the lead, not a silent change.
- [ ] In a test copy of the app with its own data folder: switch between two chats, quit and reopen, delete a chat, Clear, and the
  switch off and on. Look in the folder after each. Delete the test copy afterwards.
- [ ] Update `docs/future-features.md`: the entry becomes what was built, with the measured numbers and what is left (MLX).
- [ ] Whole-branch review on the most capable model, then ask the user about merging. Nothing is published.
