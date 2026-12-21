# Videos for models that can see — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Drop a video into a chat, or let the model open one, and a model that can see follows what happens from frames labelled with their times.

**Architecture:** Bismuth pulls the frames itself with AVFoundation and keeps them as picture files, so nothing depends on ffmpeg. A video is one `ImageAttachment` whose `file` is its first frame and whose new `clip` holds the chosen moments; everything that treats attachments as pictures (count, queue, thumbnails, phone) keeps working. Each moment is two frames half a second apart. Engines with a Qwen vision model merge the pair into one video chunk at the price of one frame; other vision models get the first frame as a picture. A `watch_video` tool lets the model look closer at part of a video.

**Tech stack:** Swift 6.1, AVFoundation, llama.cpp mtmd (b13468), mlx-swift-lm 3.33, MetalUI, Swift Testing.

**Spec:** none; the user asked for this in chat on 2026-12-19 and chose to skip the design questions. This plan is the authority. It builds on `2026-12-19-mlx-pictures.md` (same branch).

## What was measured (2026-12-19)

- llama.cpp, Qwen3.5 9B: a frame costs 448 tokens at 896x504, 220 at 640x360 and 112 at 448x252. Two neighbouring frames marked as video cost as much as one. The 1,024-token minimum for pictures doesn't apply to video frames, but as separate pictures 8 frames cost 8.6k tokens with it.
- 8 frames (4 pairs) at 448x256 with `<X.X seconds>` before each pair: 512 prompt tokens, first token in 1.3 s, all four scenes named in the right order.
- MLX, Qwen3.5 4B: 8 frames of 640x360 as video cost 880 tokens against 1,760 as pictures. The library adds no times to the prompt.

## Global constraints

- No ffmpeg, no new dependencies, no network. Videos are read in place and never copied, changed or uploaded.
- Text added to the prompt is limited to what this plan spells out. Each piece goes on the `NoContentSteeringTests` allowlist on purpose.
- Old chats open unchanged; chats with videos open in an older phone app as chats with a picture. New Codable fields are optional.
- The same clip at the same context length always sends the same frames, so the engine's prompt cache keeps working.
- Frame work runs off the main actor and stops when cancelled. Adding a video never blocks typing.
- stderr lines contain no paths, prompts or replies.
- Sound is out of scope. So are videos sent from the phone and videos through the local server API.
- Plain, short user-facing text. No private paths or names in committed files.

## Review focus

1. A portrait phone video (rotation in its metadata) and an HDR one: frames upright, with normal colours. (Task 1)
2. A very short video (one frame, or 0.2 s), and a file with a video extension but only sound: one moment, or a clear error. (Task 1)
3. A two-hour video: frames chosen within seconds, with steady memory. (Task 1)
4. The original file moved or deleted after attaching: the chat still shows and sends its frames; `watch_video` says the file is gone. (Tasks 2, 5)
5. A video in an older message that no longer fits the context: goes as a short text line, and the reply still runs. (Task 2)

---

### Task 1: Pulling frames from a video

**Files:** create `Sources/BismuthCore/Video/VideoFrames.swift`, `Sources/BismuthCore/Video/MomentPicker.swift`; test `Tests/BismuthCoreTests/VideoFramesTests.swift`, `MomentPickerTests.swift`

**Interfaces — produces:**
```swift
public enum VideoError: Error, Equatable { case unreadable, noPicture, badRange
    public var userMessage: String { get } }
// "macOS can't open this video." / "This file has no video in it." / "That part is outside the video."
public struct VideoInfo: Sendable, Equatable { public var seconds: Double; public var width: Int; public var height: Int } // upright size
public struct PulledMoment: Sendable { public var seconds: Double; public var startsScene: Bool; public var frames: [Data] } // 1 or 2 JPEGs, quality 0.85
public enum VideoFrames {
    public static let extensions: Set<String>        // mp4, m4v, mov, qt, 3gp, avi, mpg, mpeg
    public static let longestSide = 896, maxMoments = 32, pairGap = 0.5
    public static func info(_ url: URL) async throws(VideoError) -> VideoInfo
    public static func pull(_ url: URL, range: ClosedRange<Double>?, moments: Int) async throws -> (info: VideoInfo, moments: [PulledMoment])
}
public enum MomentPicker {
    /// `differences[i]` is how much sample i+1 differs from sample i (0...1), samples at `times`.
    static func cuts(times: [Double], differences: [Double]) -> [Double]
    static func moments(start: Double, end: Double, cuts: [Double], count: Int) -> [(seconds: Double, startsScene: Bool)]
}
```
**Choosing moments:** look at up to 256 evenly spaced tiny frames (64 px, at most 4 a second) and score how different neighbours are (mean absolute RGB difference over an 8x8 grid). A cut is a difference of at least 0.08 that is also 3 times the median. Each scene gets a moment 0.3 s after it starts (or a quarter into a shorter one); when there are more scenes than moments, the longest win. Remaining moments go, one at a time, to the middle of the widest gap between chosen moments, counting both ends of the range. The result is sorted, with no two closer than 0.25 s; a range too short for `count` gives fewer. The second frame comes `pairGap` later, but stays before the next cut and the end; when that leaves less than 0.1 s there is only one frame.

- [ ] **Step 1: Failing `MomentPicker` tests.** Four 3 s scenes and count 8 → a moment in every scene, 8 in total. No cuts → evenly spread. 40 scenes and count 8 → the 8 longest. A 0.2 s range → one moment. Same input twice → same output. NaN, empty and one-sample input → no trap.
- [ ] **Step 2: Implement, run green.**
- [ ] **Step 3: Failing `VideoFrames` tests** on clips the tests write with `AVAssetWriter` into a temp dir: four coloured scenes → frames of the right colours in order; a 90°-rotated track → upright; longest side 896 and never enlarged; `range: 3...6` → only that part; one-frame clip → one moment; sound-only m4a renamed .mp4 → `.noPicture`; text file renamed .mp4 → `.unreadable`; a range past the end → `.badRange`; cancelling the task throws `CancellationError` quickly.
- [ ] **Step 4: Implement with `AVAssetImageGenerator`** (`appliesPreferredTrackTransform`, SDR output). Loose time tolerance for the tiny frames; at most 0.1 s for the chosen ones. Never hold more than one full-size frame beyond the JPEGs.
- [ ] **Step 5: Time it** on a generated 2-hour 1080p clip (long keyframe gaps, low bitrate; delete it after) and put seconds and peak memory in the report. Aim: under 10 s and 300 MB.
- [ ] **Step 6: Commit.** `feat: pull labelled frames out of videos`

### Task 2: A video in a chat, and what the model is sent

**Files:** modify `Packages/BismuthWire/Sources/BismuthWire/ImageAttachment.swift`, `ChatBlock.swift` (tool record), `Sources/BismuthCore/Engine/EngineWire.swift`, `Chat/ChatLog.swift`, `Images/ImagePolicy.swift`, `Tools/ToolTypes.swift`, `Compaction/PromptEstimate.swift`; create `Sources/BismuthCore/Video/ClipPolicy.swift`, `VideoIntake.swift`; tests beside the existing ones

**Interfaces — produces:**
```swift
// BismuthWire
public struct VideoMoment: Codable, Sendable, Equatable { public var seconds: Double; public var files: [String]; public var startsScene: Bool }
public struct VideoClip: Codable, Sendable, Equatable {
    public var seconds: Double; public var start: Double; public var end: Double   // the whole length; the part shown
    public var sourcePath: String?; public var moments: [VideoMoment] }
// ImageAttachment.clip: VideoClip?      ToolBlockRecord.clip: VideoClip?       (both optional, encoded only when set)
// Engine wire
public struct WireMoment: Codable, Sendable, Equatable { public var seconds: Double; public var paths: [String] }
// WireMessage.clips: [[WireMoment]]?    GenerateResult.momentTokens: [Int]?    LoadResult.mergesVideoFrames: Bool?
public enum ClipPolicy {
    /// Which moments go, and at what longest side. Deterministic.
    static func plan(_ clip: VideoClip, width: Int, height: Int, contextLength: Int, costs: ImageCosts) -> (moments: [Int], longestSide: Int)
}
public enum VideoIntake { public static func ingest(_ url: URL, name: String, chatID: UUID, store: AttachmentStore) async throws -> ImageAttachment }
// ToolOutput.clipForModel: (files already saved) VideoClip?
```
**Budget:** a clip may use a quarter of the context, each moment costing one frame plus 10 tokens for its time. Try longest sides 896, 640, 448 in that order and take the first where at least `min(8, moments.count)` moments fit; if none, 448 with as many as fit, at least one. When some must go, keep scene starts first (longest scenes first), then fill the widest gaps.

**Exact text** (names are data): a video that goes as frames puts `[Video "<name>", <length>, <n> frames from <start> to <end>.]` in the message, with times as m:ss or h:mm:ss; one that doesn't: `[Earlier video "<name>", <length>, not shown.]`; for a model that can't see: `[Video "<name>", <length>. This model can't see it.]`. Text read from the frames follows under the same heading pictures use, unique lines only, within the same limits.

- [ ] **Step 1: Failing tests** for coding (old JSON decodes; a clip round-trips; no clip encodes to exactly the old bytes), the budget (8,192 context and 640x360: 8 moments at 640; 32,768: more moments at a larger size; 2,048: at least one), the same plan on repeated calls, `blockCost` for a clip, `wireMessages` (newest video as clips, older one over half the context as the text line, frames gone from disk → text line, text-only model → its line), compaction and the prompt estimate counting a clip's cost.
- [ ] **Step 2: Implement.** Scaled copies are made where pictures' are today (`resolveImages`), named per file and side. Every frame of a clip counts as one attachment.
- [ ] **Step 3: Allowlist** the three lines in `NoContentSteeringTests`, with a scenario that reaches each.
- [ ] **Step 4: Run green, commit.** `feat: chats can hold videos`

### Task 3: The GGUF engine reads clips

**Files:** `Sources/BismuthEngine/{VisionSupport,LlamaGeneration,EngineServer,PromptBuilder}.swift`, `Sources/BismuthEngineCommon/{PromptRenderer,EngineHost}.swift`; tests beside them. Reference: `../spike-video` (approach only).

- [ ] **Step 1: Failing tests.** Marker insertion: pictures first, then each clip's moments as `<3.5 seconds>` directly followed by its markers (one decimal, as Qwen3-VL writes it); the count and order of media match the paths; marker text typed by the user stays harmless.
- [ ] **Step 2: Implement.** For the Qwen-VL projectors a moment's two frames are one marker each, with `is_video` and `mergeable` set, and become one chunk; a one-frame moment sends its frame twice. Other projectors get one marker and the first frame as a picture. `mergesVideoFrames` reports which. Bitmap ids stay the hash of the file bytes, so cached prompts are reused. `momentTokens` reports each moment's cost; `imageTokens` keeps its meaning.
- [ ] **Step 3: Live test** (gated, local 9B Qwen3.5 with its projector): a generated four-scene clip through the real intake; the answer names the scenes in order; a follow-up question reuses the cached prompt.
- [ ] **Step 4: Commit.** `feat: GGUF vision models follow videos`

### Task 4: The MLX engine reads clips

**Files:** `Sources/BismuthEngineMLX/{MLXPictures,MLXGeneration,MLXEngineServer}.swift`, `MLXVisionFamily.swift`; tests beside them

- [ ] **Step 1: Failing tests**, then implement. Qwen families: each moment is its own two-frame `UserInput.Video.frames` behind `<|vision_start|><|video_pad|><|vision_end|>`, with the same `<3.5 seconds>` text before it. Prove with the real processor that several short videos, and videos together with pictures, expand in the right order. If the library can't do that, send each moment's first frame as a picture without the 1,024 minimum, set `mergesVideoFrames` false, and say so in the report. Other families: the first frame as a picture.
- [ ] **Step 2: Live test** (gated, Qwen3.5 4B): the same clip and question as Task 3.
- [ ] **Step 3: Commit.** `feat: MLX vision models follow videos`

### Task 5: Adding and seeing videos in the app

**Files:** `Sources/BismuthKit/Chat/{ComposerModel,ComposerView,ImageThumbnails,ChatBlockViews}.swift`, `App/ChatSession.swift`, `App/AppModel.swift`, `Tools/{ToolRegistry,ToolTurn}.swift`, `Remote/ControlServer.swift`; create `Sources/BismuthCore/Tools/Builtin/WatchVideoTool.swift`; tests beside them

- [ ] **Step 1: `watch_video`**, offered only when the loaded model can see, like `web_look`. Read-only, files group, same path rules as `read_file`. Description: "Look at part of a video. Returns frames with their times." Arguments: `path` ("File path, or the name of a video in this chat"), `start` and `end` (seconds, optional). An attached video's name resolves to its own file only. 16 moments at most. Errors: the `VideoError` messages, `No such file: <path>`, and for a moved attachment `The original file of "<name>" is gone.` `read_file` on a video answers `Video, <length>, <w>x<h>. Use watch_video to see it.`, or without the second sentence for a model that can't see. Allowlist these texts.
- [ ] **Step 2: Composer.** Videos can be dropped, pasted as files, and picked with the same button as pictures. The chip shows the first frame, a play mark and the length; while frames are being pulled it shows the same waiting state as a picture, and removing it stops the work. A video counts as one of the 8 attachments. A send waits for it as it does for pictures.
- [ ] **Step 3: Transcript.** A sent video and a `watch_video` step show a strip of the frames that were sent, with their times, in the same slot pictures use; a click opens a frame full size; Hide works as for tool pictures. A long strip scrolls sideways. If MetalUI lacks something for this, stop and report it.
- [ ] **Step 4: Terminal.** Attaching a video by path from the terminal client works like a picture.
- [ ] **Step 5: Costs.** `momentTokens` feeds the same measured costs pictures use. The loop guard treats a `watch_video` whose frames are no longer sent as it does a picture.
- [ ] **Step 6: Run green, commit.** `feat: videos in chats`

### Task 6: Live check, docs, full suite

- [ ] Through the real app session with the 9B GGUF and the 4B MLX model: attach a generated clip and ask what happens; ask for a detail that needs `watch_video` on a part; both models answer from the right frames.
- [ ] README and user docs: what works (formats macOS can open), what doesn't (sound, WebM and MKV, from the phone), and that only frames are looked at.
- [ ] Full suite; perf check that a chat without videos sends the same prompt bytes and costs no extra time per send. Commit.
