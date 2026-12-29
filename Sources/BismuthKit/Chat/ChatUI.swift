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
    /// What the reply is waiting for while it has nothing to show; nil when there is nothing to say.
    var working: WorkingState? { get }
    /// The agent this chat belongs to; nil for a local chat. An agent chat has no task card.
    var agentKind: AgentKind? { get }
    /// The API client this chat waits behind for the engine; nil when it is not waiting on one.
    var waitingFor: String? { get }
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
    /// Counts new days and changes of time zone or locale: the times in the chat are written again then.
    var day: Int { get }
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
    /// The chosen model, the window's fill and the reply speed.
    var status: ChatStatus { get }
    /// The model or agent that can answer right now, by name; nil while it can't.
    var readyName: String? { get }
    /// What the message box's ring shows; nil without a figure, which draws no ring.
    var ring: RingValues? { get }
    /// The notice that stands for a reached limit, drawn as a bubble with its time; nil without one.
    var limitNotice: LimitNotice? { get }
    /// A limit's reset has passed: the ring and the times are written again.
    func refreshTimes()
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
    public var day: Int { 0 }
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
    public var working: WorkingState? { nil }
    public var agentKind: AgentKind? { nil }
    /// Whether a queued message can be marked to steer the running reply.
    var offersSteer: Bool { agentKind?.offersSteer ?? true }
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
    public var ring: RingValues? { nil }
    public var readyName: String? { nil }
    public var limitNotice: LimitNotice? { nil }
    public func refreshTimes() {}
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
    /// The clock an approval's age is read from.
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    /// When each approval's buttons last appeared or moved.
    @ObservationIgnored var approvalSettled: [String: Date] = [:]
    /// The height of the chat that is not under the composer.
    var chatHeight: Double = 0
    /// The height of the transcript's view, the part under the composer included.
    var transcriptHeight: Double = 0
    /// Where that part of the chat starts, in the window.
    @ObservationIgnored var chatTop: Double = 0
    /// What is typed in a card field and not handed over yet, by field and row: one object each, so that a key redraws
    /// only its field. Kept here so that the card's row can leave the screen.
    @ObservationIgnored private var cardDrafts: [String: CardDraft] = [:]
    /// The fields that have a draft. Changes when one comes or goes, not as it is typed.
    private(set) var cardDraftKeys: Set<String> = []

    func cardDraft(_ key: String) -> String? { cardDrafts(key).text }
    /// The draft key of the field that has the keyboard. It stays when that field goes with its line, so that the
    /// adder knows to take the keyboard; a field that leaves any other way clears it.
    @ObservationIgnored var cardTyping: String?

    func setCardDraft(_ key: String, _ text: String?) {
        cardDrafts(key).text = text
        if text == nil {
            cardDrafts(key).lost = false
            if cardDraftKeys.contains(key) { cardDraftKeys.remove(key) }
        } else if !cardDraftKeys.contains(key) {
            cardDraftKeys.insert(key)
        }
    }

    func clearCardDrafts() {
        for key in cardDraftKeys { setCardDraft(key, nil) }
        cardAdding = []
        cardTyping = nil
    }

    /// Drafts for rows that are gone, their keys starting with `prefix` and not in `keys`: what was typed is offered in
    /// the list's adder, `field`.
    func offerLostDrafts(prefix: String, keys: Set<String>, field: String) {
        let lost = cardDraftKeys.filter { $0.hasPrefix(prefix) && !keys.contains($0) }.sorted()
        // The field with the keyboard went with its line, with a draft or without.
        let typing = cardTyping.map { $0.hasPrefix(prefix) && !keys.contains($0) } == true
        guard !lost.isEmpty || typing else { return }
        var words = lost.compactMap { cardDraft($0)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for key in lost { setCardDraft(key, nil) }
        // Whoever was typing goes on in the adder.
        if typing {
            cardTyping = nil
            cardDrafts(field).wantsKeyboard = true
        }
        if !words.isEmpty {
            if let there = cardDraft(field), !there.isEmpty { words.insert(there, at: 0) }
            setCardDraft(field, words.joined(separator: " "))
            cardDrafts(field).lost = true
        } else if !typing {
            return
        }
        cardAdding.insert(field)
    }

    func cardDrafts(_ key: String) -> CardDraft {
        if let draft = cardDrafts[key] { return draft }
        let draft = CardDraft()
        cardDrafts[key] = draft
        return draft
    }

    /// The card's adders that show a field.
    var cardAdding: Set<String> = []
    /// The card shows its empty fields, adders and lists too.
    var cardEditing = false
    /// Counts the times the card was asked for, so the transcript shows it.
    var cardReveal = 0
    /// Counts what the user sent from this window, so the transcript goes to its end.
    var sendReveal = 0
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
    /// The chips of several pages the user opened, by their first block's id.
    var openPageGroups: Set<String> = []
    /// The step whose header had the keyboard when a press opened or closed it: the header that takes its place gets it.
    @ObservationIgnored var refocusStep: String?

    /// Whether the header of step `id`, just appeared, is to take the keyboard.
    func takesKeyboard(_ id: String) -> Bool {
        guard refocusStep == id else { return false }
        refocusStep = nil
        return true
    }
    /// The pretty-printed arguments of each tool block, by id; made once per block, on first expand.
    @ObservationIgnored var prettyArguments: [String: (arguments: [String: JSONValue], text: String)] = [:]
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
    /// What a click on a link does, in this chat's Markdown and in `openURL`.
    @ObservationIgnored let linkOpener = LinkOpener()
    /// Opens a page in the user's default browser (`Open in Safari`); tests replace it.
    @ObservationIgnored lazy var openURL: @MainActor (URL) -> Void = { [linkOpener] in linkOpener.open($0) }
    /// Steps the compaction block `id` newly covers, worked out once per block.
    func compactionSteps(for id: String, in blocks: [ChatBlock]) -> Int {
        if let cached = compactionStepCounts[id] { return cached }
        let steps = CompactionPlanner.newSteps(ofCompaction: id, in: blocks)
        compactionStepCounts[id] = steps
        compactionStepsComputed += 1
        return steps
    }
    public let markdownCache: MarkdownCache
    public var composer: ComposerModel

    public init() {
        markdownCache = MarkdownCache()
        composer = ComposerModel()
    }
}

/// One card field's unsaved text.
@MainActor @Observable
final class CardDraft {
    var text: String?
    /// The field is to take the keyboard, when it shows or at once. It clears this as it does.
    var wantsKeyboard = false
    /// The draft holds text of a line that went away: only Return adds it, since it was written for that line.
    @ObservationIgnored var lost = false
}
