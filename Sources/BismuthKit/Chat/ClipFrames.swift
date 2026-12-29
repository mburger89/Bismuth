import BismuthCore
import Foundation
import MetalUI
import Observation

/// Which video a strip shows: a video sent with a message, or a `watch_video` step.
enum ClipKey: Hashable, Sendable {
    case attachment(UUID)
    case call(String)

    var text: String {
        switch self {
        case .attachment(let id): "a-\(id.uuidString)"
        case .call(let id): "c-\(id)"
        }
    }
}

/// One frame in a strip: its time in the video and the picture file.
struct StripFrame: Equatable, Sendable {
    var seconds: Double
    var url: URL
}

/// The frames a strip shows. `sent` is false when the video no longer goes to the model as frames, and the strip shows the stored
/// ones so the message keeps its pictures.
struct ClipStrip: Equatable, Sendable {
    var frames: [StripFrame]
    var sent: Bool
}

/// The frames of the videos in the transcript. A strip's frames are worked out when it appears and after each send (never while a view
/// renders); each frame is decoded off the main actor, only when it is on screen, and at most 48 stay in memory (the least recently
/// shown goes first). One moment is one frame: the first of its pair.
@MainActor @Observable
public final class ClipFrames {
    nonisolated static let capacity = 48
    /// A frame's longest side in points.
    nonisolated static let thumbnailSide: Float = 96
    /// The sheet's picture: its longest side in pixels.
    nonisolated static let fullPixels = 960

    private(set) var strips: [ClipKey: ClipStrip] = [:]
    private(set) var bitmaps: [String: ImageBitmap] = [:]
    private(set) var full: (path: String, bitmap: ImageBitmap)?
    /// How many frame decodes were started (tests count them).
    @ObservationIgnored private(set) var decodesStarted = 0
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Frames in view that are not decoded yet, and whether the pass that decodes them is waiting.
    @ObservationIgnored private var wanted: [String: (url: URL, scale: Double)] = [:]
    @ObservationIgnored private var pumping = false
    /// What a frame was last asked with, and the frames already retried once after a failed decode.
    @ObservationIgnored private var lastAsked: [String: (url: URL, scale: Double)] = [:]
    @ObservationIgnored private var retried: Set<String> = []
    /// How many cells show each frame's file now. Counted, not a set: MetalUI runs a pass's `onAppear`s before its `onDisappear`s, so a
    /// cell that replaces another of the same file (or a second strip showing it) appears first, and the old cell's disappearance
    /// must not take the file away from the one still on screen. Frames in view are never evicted.
    @ObservationIgnored private var shown: [String: Int] = [:]
    private func isVisible(_ path: String) -> Bool { (shown[path] ?? 0) > 0 }
    /// How long a frame must stay in view before it is decoded: a frame or two.
    nonisolated static let settle: Duration = .milliseconds(40)
    @ObservationIgnored private var resolving: Set<ClipKey> = []
    /// What each known strip falls back to when its video is not sent as frames.
    @ObservationIgnored private var stored: [ClipKey: ClipStrip] = [:]
    @ObservationIgnored private var store: AttachmentStore?
    @ObservationIgnored private var chatID: UUID?
    /// The frames the last send carried for a video (`ChatSession.shownMoments`); empty when none went, nil when no send has decided yet
    /// (the stored frames stay).
    @ObservationIgnored var resolver: (@MainActor (ClipKey) async -> [WireMoment]?)?

    init() {}

    func configure(store: AttachmentStore, chatID: UUID) {
        self.store = store
        self.chatID = chatID
    }

    /// True when no strip is waiting for its answer.
    var isSettled: Bool { resolving.isEmpty }

    // MARK: strips

    /// The stored frames of a clip, in time order, one per moment.
    func storedStrip(_ clip: VideoClip) -> ClipStrip {
        guard let store, let chatID else { return ClipStrip(frames: [], sent: false) }
        let frames = clip.moments.compactMap { moment in
            moment.files.first.map { StripFrame(seconds: moment.seconds, url: store.url(chatID: chatID, file: $0)) }
        }
        return ClipStrip(frames: frames, sent: false)
    }

    /// Works out a strip unless it is there or on its way. Call it from `onAppear`, not from a body.
    func show(_ key: ClipKey, clip: VideoClip) {
        guard strips[key] == nil, resolving.insert(key).inserted else { return }
        let fallback = storedStrip(clip)
        stored[key] = fallback
        // Until the answer lands the stored frames stand in, so the row never grows when it does.
        strips[key] = fallback
        resolve(key)
    }

    private func resolve(_ key: ClipKey) {
        guard let resolver else { resolving.remove(key); return }
        Task { [weak self] in
            let sent = await resolver(key)
            self?.landed(key, sent)
        }
    }

    private func landed(_ key: ClipKey, _ answer: [WireMoment]?) {
        resolving.remove(key)
        guard let fallback = stored[key], let moments = answer else { return }
        let frames = moments.compactMap { m in m.paths.first.map { StripFrame(seconds: m.seconds, url: URL(fileURLWithPath: $0)) } }
        let strip = frames.isEmpty ? fallback : ClipStrip(frames: frames, sent: true)
        // Written only when it differs, so a send that changes nothing redraws nothing.
        if strips[key] != strip { strips[key] = strip }
    }

    /// After a send: asks again for the strips that are known. Videos never shown are not looked at.
    func refresh() {
        for key in stored.keys where resolving.insert(key).inserted { resolve(key) }
    }

    /// Lets go of a strip (its step was hidden). A frame still being decoded lands in the cache as usual.
    func drop(_ key: ClipKey) {
        strips[key] = nil
        stored[key] = nil
        resolving.remove(key)
    }

    // MARK: frames

    /// A frame came into view: it is decoded unless it is there or on its way, once the view has settled (a frame that is gone again by
    /// then, as a lazy row first lays out more than it keeps, is never decoded). Call it from `onAppear`, not from a body.
    func loadFrame(_ frame: StripFrame, scale: Double) {
        let path = frame.url.path
        shown[path, default: 0] += 1
        if bitmaps[path] != nil {
            order.removeAll { $0 == path }
            order.append(path)
            return
        }
        wanted[path] = (frame.url, scale)
        lastAsked[path] = (frame.url, scale)
        schedulePump(after: Self.settle)
    }

    /// A frame left the view before it was decoded.
    func unloadFrame(_ frame: StripFrame) {
        let path = frame.url.path
        let left = (shown[path] ?? 0) - 1
        if left > 0 {
            shown[path] = left
            // Still in view: whatever the order of the callbacks, it keeps (or gets back) its request.
            if bitmaps[path] == nil, !inFlight.contains(path), wanted[path] == nil, let asked = lastAsked[path] {
                wanted[path] = asked
                schedulePump(after: Self.settle)
            }
        } else {
            shown[path] = nil
            wanted[path] = nil
            trim()
        }
    }

    private func schedulePump(after delay: Duration) {
        guard !pumping else { return }
        pumping = true
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.pump()
        }
    }

    private func pump() {
        pumping = false
        let batch = wanted
        wanted = [:]
        for (path, want) in batch where bitmaps[path] == nil && inFlight.insert(path).inserted {
            decodesStarted += 1
            let url = want.url
            let pixels = Int((Double(Self.thumbnailSide) * max(1, want.scale)).rounded())
            Task { [weak self] in
                let bitmap = await Task.detached(priority: .utility) { SnapshotThumbnails.decode(url, maxPixels: pixels) }.value
                self?.landed(path, bitmap)
            }
        }
    }

    private func landed(_ path: String, _ bitmap: ImageBitmap?) {
        inFlight.remove(path)
        guard let bitmap else {
            // A failed first try (the file not there yet, a busy disk): a frame still in view is asked for once more.
            if isVisible(path), let url = lastAsked[path], retried.insert(path).inserted {
                wanted[path] = url
                schedulePump(after: Self.settle * 5)
            }
            return
        }
        retried.remove(path)
        bitmaps[path] = bitmap
        order.removeAll { $0 == path }
        order.append(path)
        trim()
    }

    /// The least recently shown goes first. A frame in view never goes, so a chat with many videos may hold more than `capacity` until
    /// they leave the view: nothing would ask for it again.
    private func trim() {
        while order.count > Self.capacity, let i = order.firstIndex(where: { !isVisible($0) }) {
            bitmaps[order.remove(at: i)] = nil
        }
    }

    /// Starts decoding the frame the sheet shows.
    func loadFull(_ frame: StripFrame) {
        let path = frame.url.path
        if full?.path == path { return }
        let url = frame.url
        Task { [weak self] in
            let bitmap = await Task.detached(priority: .userInitiated) { SnapshotThumbnails.decode(url, maxPixels: Self.fullPixels) }.value
            if let bitmap { self?.full = (path, bitmap) }
        }
    }

    func dropFull() { full = nil }
}

/// The sheet's item: the frame that is open, by position in its strip. `id` stays the video's, so moving to another frame keeps the sheet.
struct ClipSheetItem: Identifiable, Equatable {
    var key: ClipKey
    var name: String
    var index: Int
    var id: String { key.text }
}

/// A strip of frames with their times, in one row that scrolls sideways. Rebuilt only when its video or the UI state changes: a
/// streamed token elsewhere in the transcript never reaches it. The row is lazy, so only the frames in view are decoded.
struct VideoStrip: Component, @MainActor Equatable {
    let key: ClipKey
    let name: String
    let clip: VideoClip
    let ui: ChatUIState
    var width: Float = VideoStrip.frameWidth
    var spacing: Float = VideoStrip.gap
    /// Only as wide as its frames, so the bubble around it is too.
    var fits = false
    @Environment(\.displayScale) var displayScale

    /// Counts `content` runs, so tests can see that a finished strip is not rebuilt.
    @MainActor static var buildCount = 0
    @MainActor private static func noteBuild() { buildCount += 1 }

    static func == (l: VideoStrip, r: VideoStrip) -> Bool {
        l.key == r.key && l.name == r.name && l.clip == r.clip && l.ui === r.ui && l.width == r.width && l.spacing == r.spacing && l.fits == r.fits
    }

    /// A step's frames: eight fit in a bubble that has text margins, or with narrow ones.
    static let stepFrame: Float = 60
    static let widestStepFrame: Float = 62
    static let frameWidth: Float = 84
    static let gap: Float = 6
    /// The tallest a frame may be (a tall, narrow video), so a strip stays a strip.
    static let maxFrameHeight: Float = 150
    /// The time text under a frame: its 2 pt gap and one line of 11 pt text.
    static let captionHeight: Float = 2 + 16

    /// The height a frame is drawn at: the video's own shape at the frame width, never taller than `maxFrameHeight`.
    static func frameHeight(for clip: VideoClip, width: Float = VideoStrip.frameWidth) -> Float {
        guard let w = clip.pixelWidth, let h = clip.pixelHeight, w > 0, h > 0 else { return (width * 9 / 16).rounded() }
        return min(maxFrameHeight, (width * Float(h) / Float(w)).rounded())
    }

    /// The strip's cells: each frame with its place, identified by place and file.
    static func cells(_ frames: [StripFrame]) -> [(id: String, index: Int, frame: StripFrame)] {
        frames.enumerated().map { ("\($0.offset)|\($0.element.url.path)", $0.offset, $0.element) }
    }

    var content: some ElementGroup {
        let _ = Self.noteBuild()
        let key = key, name = name, ui = ui, clip = clip, scale = displayScale
        let strip = ui.clips.strips[key]
        let frames = strip?.frames ?? []
        let id = key.text
        let width = width, spacing = spacing
        let height = Self.frameHeight(for: clip, width: width) + Self.captionHeight
        // The stored moments say how many there will be before the frames are worked out; a send may carry fewer.
        let count = Float(frames.isEmpty ? clip.moments.count : frames.count)
        // Never wider than a bubble with its 8 pt margins: past that the strip scrolls inside.
        let wide: Pixels = fits ? Pixels(min(count * width + max(0, count - 1) * spacing, BlockStyle.bubbleWidth - 16)) : .infinity
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: Pixels(spacing)) {
                // A cell is its place and its picture: when the sent frames replace the stored ones, the cells are new and
                // ask for their pictures (a kept cell's `onAppear` would never run again).
                ForEach(Self.cells(frames), id: \.id) { cell in
                    VideoStripFrame(key: key, name: name, index: cell.index, frame: cell.frame, ui: ui, scale: scale,
                                    height: Self.frameHeight(for: clip, width: width), width: width).equatable()
                }
            }
        }
        .frame(maxWidth: wide)
        .frame(height: Pixels(height))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(name), \(frames.count) frames of a video, \(ClipPolicy.timeText(clip.seconds))")
        .accessibilityIdentifier("clip-strip-\(id)")
        .onAppear { ui.clips.show(key, clip: clip) }
    }
}

/// One frame of a strip: the picture, its time under it. A click opens the sheet.
struct VideoStripFrame: Component, @MainActor Equatable {
    let key: ClipKey
    let name: String
    let index: Int
    let frame: StripFrame
    let ui: ChatUIState
    let scale: Double
    let height: Float
    let width: Float

    static func == (l: VideoStripFrame, r: VideoStripFrame) -> Bool {
        l.key == r.key && l.index == r.index && l.frame == r.frame && l.name == r.name && l.ui === r.ui && l.scale == r.scale && l.height == r.height && l.width == r.width
    }

    var content: some ElementGroup {
        let key = key, name = name, index = index, frame = frame, ui = ui, scale = scale, height = height
        let bitmap = ui.clips.bitmaps[frame.url.path]
        let time = ClipPolicy.timeText(frame.seconds)
        let width = width
        VStack(alignment: .leading, spacing: Pixels(2)) {
            Button { ui.clipSheet = ClipSheetItem(key: key, name: name, index: index) } label: {
                if let bitmap {
                    let factor = Float(bitmap.width) / width
                    Image(bitmap, scale: factor, label: Text(verbatim: "\(name) at \(time)"))
                        .frame(width: Pixels(width), height: Pixels(height))
                        .clipped()
                } else {
                    Color.markdownCodeFill.frame(width: Pixels(width), height: Pixels(height))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name) at \(time)")
            .accessibilityIdentifier("clip-frame-\(key.text)-\(index)")
            .onAppear { ui.clips.loadFrame(frame, scale: scale) }
            .onDisappear { ui.clips.unloadFrame(frame) }
            Text(verbatim: time).font(size: 11).foregroundColor(.mutedInk)
        }
    }
}

/// The sheet over the chat: one frame of a video at up to 960 px, its name and time in the title, Previous, Next and Close.
/// The arrow keys move between frames.
struct ClipSheet: Component {
    let item: ClipSheetItem
    let ui: ChatUIState
    @FocusState var focused: Bool

    static let width: Float = 480

    var content: some ElementGroup {
        // The open item moves with the arrows, so it is read from the UI state (observed); the sheet's own copy is the first one.
        let item = ui.clipSheet ?? item, ui = ui
        let frames = ui.clips.strips[item.key]?.frames ?? []
        let index = min(max(item.index, 0), max(frames.count - 1, 0))
        let frame = frames.indices.contains(index) ? frames[index] : nil
        let full = frame.flatMap { ui.clips.full?.path == $0.url.path ? ui.clips.full?.bitmap : nil }
        let time = frame.map { ClipPolicy.timeText($0.seconds) } ?? ""
        let move = { (by: Int) in
            let next = index + by
            guard frames.indices.contains(next) else { return }
            ui.clipSheet?.index = next
            ui.clips.loadFull(frames[next])
        }
        VStack(alignment: .leading, spacing: Pixels(10)) {
            Text(verbatim: "\(item.name) \u{00B7} \(time)").font(size: 13).lineLimit(1)
                .accessibilityIdentifier("clip-title-\(item.key.text)")
            if let full {
                Image(full, scale: Float(max(full.width, full.height)) / Self.width, label: Text(verbatim: "\(item.name) at \(time)"))
                    .accessibilityIdentifier("clip-full-\(item.key.text)")
            } else {
                Color.markdownCodeFill.frame(width: Pixels(Self.width), height: Pixels(270))
            }
            HStack(spacing: Pixels(8)) {
                IconButton(.previous, id: "clip-previous", isDisabled: index == 0) { move(-1) }
                IconButton(.next, id: "clip-next", isDisabled: index >= frames.count - 1) { move(1) }
                Text(verbatim: "\(index + 1) of \(frames.count)").font(size: 12).foregroundColor(.mutedInk)
                Spacer()
                IconButton(.close, id: "clip-sheet-close") { ui.clipSheet = nil }
            }
            .frame(width: Pixels(Self.width))
        }
        .padding(inset(16, 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("clip-sheet")
        .focusable()
        .focused($focused)
        .onKeyPress(.leftArrow) { move(-1); return .handled }
        .onKeyPress(.rightArrow) { move(1); return .handled }
        .onAppear {
            // After the sheet has seated its own focus.
            Task { @MainActor in focused = true }
            if let frame { ui.clips.loadFull(frame) }
        }
        .onDisappear { ui.clips.dropFull() }
    }
}

/// A video in a user message: its strip, then its name, length and the seen / text only badge.
struct VideoAttachmentView: Component, @MainActor Equatable {
    let attachment: ImageAttachment
    let clip: VideoClip
    let ui: ChatUIState

    static func == (l: VideoAttachmentView, r: VideoAttachmentView) -> Bool { l.attachment == r.attachment && l.ui === r.ui }

    var content: some ElementGroup {
        let attachment = attachment, clip = clip, ui = ui
        let key = attachment.id.uuidString
        VStack(alignment: .leading, spacing: Pixels(4)) {
            VideoStrip(key: .attachment(attachment.id), name: attachment.shownName, clip: clip, ui: ui).equatable()
            HStack(spacing: Pixels(6)) {
                Text(verbatim: "\u{25B6} \(attachment.shownName) \u{00B7} \(ClipPolicy.timeText(clip.seconds))")
                    .font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("video-name-\(key)")
                if let sent = attachment.sentAsImage {
                    Text(verbatim: sent ? "seen" : "text only").font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("image-badge-\(key)")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("video-\(key)")
    }
}
