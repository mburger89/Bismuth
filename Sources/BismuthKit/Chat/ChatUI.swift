import BismuthCore
import AppKit
import BismuthWire
import Foundation
import Observation

/// What a chat screen needs from its owner: the log, the generating flag, the UI state, and the actions.
@MainActor
public protocol ChatHost: AnyObject, Observable {
    var log: ChatLog { get }
    var isGenerating: Bool { get }
    /// The API client this chat waits behind for the engine; nil when it is not waiting on one.
    var waitingFor: String? { get }
    /// Whether the model thinks before answering; the composer's Thinking toggle reads and writes it.
    var thinking: Bool { get set }
    /// True from Stop until the reply has settled; the composer shows "Stopping…".
    var isStopping: Bool { get }
    var ui: ChatUIState { get }
    func send(_ text: String)
    /// Sends `text` with `images`. Returns the line to show when the send is refused (nothing was sent), nil when sent.
    func send(_ text: String, images: [ImageAttachment]) -> String?
    /// The messages waiting behind the running reply.
    var queue: MessageQueue { get }
    /// Sends the message, or queues it while a reply runs. With a queue waiting and no reply, the queue goes first, in one message.
    func submit(_ text: String, images: [ImageAttachment]) -> SubmitOutcome
    /// Sends the queued messages now as one message. Returns the refusal line, nil when sent or nothing was waiting.
    func sendQueue() -> String?
    /// Steers the running reply with a queued message; with no reply running, sends the queue.
    func steerQueued(_ id: String) -> SteerOutcome
    /// Removes a queued message and discards its images.
    func deleteQueued(_ id: String)
    /// Removes a queued message and hands it (and its images) to the caller, to edit.
    func takeQueued(_ id: String) -> QueuedMessage?
    /// Where this chat keeps attached images and what intake needs; nil when the host takes no images.
    var attachmentTarget: AttachmentTarget? { get }
    /// The line to show when an image is attached and the current model can't see it; nil when it can (or none is chosen).
    func imageNotice() -> String?
    func stop()
    func rerunLast()
    func edit(_ userBlockID: String, newText: String)
    /// Lets a tool call that asked first run; `always` also remembers the choice.
    func approve(_ blockID: String, always: Bool)
    /// Refuses a tool call that asked first.
    func deny(_ blockID: String)
    /// Hides or shows a tool block's picture. Display only; a host with no pictures does nothing.
    func setPictureHidden(_ blockID: String, hidden: Bool)
    /// The chat's task card and the snapshots that roll it back.
    var cardState: TaskCardState { get }
    /// The card panel's fact rows, newest first. Kept by the host and changed only when a tool block settles or the log is cut back,
    /// so the panel never reads the log while a reply streams.
    var cardFacts: [CardFactRow] { get }
    /// A user edit of the card: the fields `change` alters are marked as the user's and anchored after the last block.
    func updateCard(_ change: (inout TaskCard) -> Void)
    /// Empties the card; `undoClearTask` brings it back for the rest of the session.
    func clearTask()
    func undoClearTask()
    var canUndoClearTask: Bool { get }
    /// True while a compaction runs.
    var isCompacting: Bool { get }
    /// How far the compaction is, 0 to 1; nil when none runs.
    var compactionProgress: Double? { get }
    /// Compacts the chat now (`/compact`). Returns the line to show when nothing was done, nil when it ran.
    func compact(hint: String?) -> String?
    /// The status line under the prompt box: the chosen model, the window's fill and the reply speed.
    var status: ChatStatus { get }
    /// Opens the model picker (the status line's model item).
    func openModelPicker()
    /// The notice block of the loop pause the reply is held in ("The model is repeating itself."); nil while it is not paused.
    var pausedNoticeID: String? { get }
    /// Resumes a paused reply. Does nothing when it is not paused.
    func continueReply()
}

/// What the composer needs to turn an image into an attachment of this chat.
@MainActor
public struct AttachmentTarget {
    public let chatID: UUID
    public let store: AttachmentStore
    /// Whether a dropped image URL may be fetched (the network scope).
    public let networkAllowed: @MainActor () async -> Bool

    public init(chatID: UUID, store: AttachmentStore, networkAllowed: @escaping @MainActor () async -> Bool) {
        self.chatID = chatID
        self.store = store
        self.networkAllowed = networkAllowed
    }
}

extension ChatHost {
    public func setPictureHidden(_ blockID: String, hidden: Bool) {}
    public func send(_ text: String, images: [ImageAttachment]) -> String? {
        send(text)
        return nil
    }
    public var queue: MessageQueue { MessageQueue() }
    public func submit(_ text: String, images: [ImageAttachment]) -> SubmitOutcome {
        if let refusal = send(text, images: images) { return .refused(refusal) }
        return .sent
    }
    public func sendQueue() -> String? { nil }
    public func steerQueued(_ id: String) -> SteerOutcome { .gone }
    public func deleteQueued(_ id: String) {}
    public func takeQueued(_ id: String) -> QueuedMessage? { nil }
    public var attachmentTarget: AttachmentTarget? { nil }
    public func imageNotice() -> String? { nil }
    public func approve(_ blockID: String, always: Bool) {}
    public func deny(_ blockID: String) {}
    public var isStopping: Bool { false }
    public var waitingFor: String? { nil }
    public var cardState: TaskCardState { TaskCardState() }
    public var cardFacts: [CardFactRow] { [] }
    public func updateCard(_ change: (inout TaskCard) -> Void) {}
    public func clearTask() {}
    public func undoClearTask() {}
    public var canUndoClearTask: Bool { false }
    public var isCompacting: Bool { false }
    public var compactionProgress: Double? { nil }
    public func compact(hint: String?) -> String? { "Nothing to compact yet." }
    public var status: ChatStatus { ChatStatus() }
    public func openModelPicker() {}
    public var pausedNoticeID: String? { nil }
    public func continueReply() {}
}

/// UI state that must outlive the lazy rows: collapse overrides and the inline editor are held here, not in `@State`
/// (a row's own state is dropped after it stays off screen), beside the parsed Markdown and the composer.
@MainActor @Observable
public final class ChatUIState {
    /// A block's collapse, by block id, where the user has toggled it.
    public var overrides: [String: Bool] = [:]
    /// The user block being edited, and its editor's text.
    public var editingID: String?
    public var editDraft = ""
    /// Whether the task card panel is open.
    public var cardExpanded = false
    /// The compaction blocks whose summary the user opened, by block id.
    public var summariesShown: Set<String> = []
    /// The N of each compaction divider, by block id: made once, on first sight, since a compaction's coverage never changes.
    @ObservationIgnored private var compactionStepCounts: [String: Int] = [:]
    /// How many dividers had their count worked out (not served from the cache).
    @ObservationIgnored private(set) var compactionStepsComputed = 0
    /// Tool blocks whose result the user expanded past the first 4,000 characters.
    public var fullResults: Set<String> = []
    /// The pretty-printed arguments of each tool block, by id; made once per block, on first expand.
    @ObservationIgnored var prettyArguments: [String: String] = [:]
    /// The decoded page snapshots of this chat.
    let snapshots = SnapshotThumbnails()
    /// The block whose snapshot the sheet shows.
    var snapshotSheet: SnapshotSheetItem?
    /// The decoded images on this chat's user messages.
    let images = ImageThumbnails()
    /// The frames of the videos in this chat's transcript.
    let clips = ClipFrames()
    /// The video frame whose sheet is open.
    var clipSheet: ClipSheetItem?
    /// The pictures in this chat's answers (cards, loading and loaded ones).
    public let answerImages = AnswerImages()
    /// Draws those pictures inside the answers' Markdown: one instance, compared by identity by MetalUI.
    @ObservationIgnored private(set) lazy var answerImageProvider = AnswerImageProvider(ui: self)
    /// The image whose sheet is open.
    var imageSheet: ImageSheetItem?
    /// Opens a page in the user's default browser (`Open in Safari`); tests replace it.
    @ObservationIgnored var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Steps the compaction block `id` newly covers, worked out once per block.
    func compactionSteps(for id: String, in blocks: [ChatBlock]) -> Int {
        if let cached = compactionStepCounts[id] { return cached }
        let steps = CompactionPlanner.newSteps(ofCompaction: id, in: blocks)
        compactionStepCounts[id] = steps
        compactionStepsComputed += 1
        return steps
    }
    public let markdownCache: MarkdownCache
    public let composer: ComposerModel

    public init() {
        markdownCache = MarkdownCache()
        composer = ComposerModel()
    }
}
