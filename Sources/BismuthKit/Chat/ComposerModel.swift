// Adapted from Alloy ComposerModel.swift at ff5563e
// Attachments adapted from Alloy ComposerModel.swift at 2e1647e
import AppKit
import BismuthCore
import Foundation
import MetalUI
import Observation

/// Why a picture or a video could not become an attachment.
public enum AttachmentIntakeError: Error, Equatable, Sendable {
    case image(ImageIntakeError)
    case video(VideoError)
    /// The intake was stopped (the chip was removed); nothing to show.
    case cancelled

    /// The line the composer shows.
    public var userMessage: String {
        switch self {
        case .image(let error): error.userMessage
        case .video(let error): error.userMessage
        case .cancelled: ""
        }
    }
}

/// A picture or video whose intake is still running: the composer shows a waiting chip for it.
public struct PendingAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The file's name when there is one.
    public let name: String?
    public let isVideo: Bool
}

/// Holds back the round button's clicks that are only the rest of a double click: its action changes under the pointer.
@MainActor struct RoundClicks {
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    var within: Duration = .seconds(NSEvent.doubleClickInterval)
    private var last: (sends: Bool, at: ContinuousClock.Instant)?

    /// Whether this click counts. Right after another one, a Stop never does, and a Send only after a Send. A click held
    /// back starts the time again.
    mutating func allows(sends: Bool) -> Bool {
        let time = now()
        if let last, time - last.at < within, last.sends != sends || !sends {
            self.last = (last.sends, time)
            return false
        }
        last = (sends, time)
        return true
    }
}

/// The model behind the composer: the draft and its keys. Return sends, ⇧Return adds a line, Esc stops a running reply, or with none closes the task card.
@MainActor @Observable
public final class ComposerModel {
    public var draft = "" {
        didSet { if draft != oldValue { slashSelection = 0; slashDismissed = false; noteContent() } }
    }
    /// Whether there is anything to send. Written only when it changes, so the round button re-runs only then.
    public private(set) var hasContent = false
    private func noteContent() {
        let now = !attachments.isEmpty || !pendingAttachments.isEmpty || draft.contains { !$0.isWhitespace }
        guard now != hasContent else { return }
        hasContent = now
        if !now { tellFiles() }
    }
    /// Set while an intake lands: it leaves the waiting list before its picture joins the others, and nobody outside may
    /// see the box empty in between.
    @ObservationIgnored private var landing = false
    private func tellFiles() {
        if !landing { filesChanged?() }
    }
    /// Told when pictures or videos come or go, and when there is nothing left to send.
    @ObservationIgnored var filesChanged: (@MainActor () -> Void)?
    /// Guards the round button, whose action changes under the pointer.
    @ObservationIgnored var roundClicks = RoundClicks()
    /// The editor's selection as `Character` offsets into ``draft`` (`TextField(selectedOffsets:)`); empty is the
    /// caret and `nil` is unknown (the end of the draft is used).
    public var caret: Range<Int>?
    /// Whether the message field holds the keyboard focus, kept by the view.
    @ObservationIgnored var hasFocus = false
    /// Raised to put the keyboard back in the message field, as when Escape closes the task card from one of its fields.
    private(set) var focusRequests = 0
    func requestFocus() { focusRequests += 1 }
    /// The chat this composer sends to; set by the column. Weak: the host owns the UI state that owns this model.
    @ObservationIgnored weak var host: (any ChatHost)?

    /// The images waiting to be sent with the next message, in the order they were added.
    public internal(set) var attachments: [ImageAttachment] = [] { didSet { noteContent(); tellFiles() } }
    /// Pictures and videos whose intake is still running, in the order they were added. The view shows an `attachment-pending`
    /// placeholder for each; `cancelPending` stops one.
    public internal(set) var pendingAttachments: [PendingAttachment] = [] {
        didSet { noteContent(); tellFiles() }
    }
    /// How many intakes are still running.
    public var pending: Int { pendingAttachments.count }
    @ObservationIgnored private var intakeTasks: [UUID: Task<Void, Never>] = [:]
    /// A line about the last refused image or send; clears itself.
    public internal(set) var error: String?
    /// Shown above the chips once per chat, when an image is attached while the current model can't see images.
    public internal(set) var imageNotice: String?
    @ObservationIgnored private var noticeShown = false
    /// Chip thumbnails by attachment id, decoded off the main actor.
    var thumbnails: [UUID: ImageBitmap] = [:]
    /// Text recognition runs still going.
    @ObservationIgnored private var recognizing = 0
    @ObservationIgnored private var sending = false
    /// Counts `cancelSend`, so a send that was waiting knows it is off.
    @ObservationIgnored private var sendGeneration = 0
    @ObservationIgnored private var errorTask: Task<Void, Never>?
    @ObservationIgnored var errorDuration: Duration = .seconds(5)
    /// How long Send waits for text recognition that is still running.
    @ObservationIgnored var recognitionWait: Duration = .seconds(3)
    /// Reads the text in a stored image; tests swap it.
    @ObservationIgnored var recognizer: @Sendable (URL) async -> String? = { await TextRecognizer.recognize($0) }
    /// Reads the text in a video's first frames (chosen moments); tests swap it.
    @ObservationIgnored var clipRecognizer: @Sendable (VideoClip, UUID, AttachmentStore) async -> String? = { clip, chatID, store in
        try? await VideoIntake.readText(clip, chatID: chatID, store: store)
    }
    /// The text reads of videos still going, by attachment id; removing the chip cancels its read.
    @ObservationIgnored private var clipReads: [UUID: Task<Void, Never>] = [:]
    /// The session a dropped link is fetched with; tests swap it.
    @ObservationIgnored var urlSession: URLSession = .shared
    nonisolated static var maxFileBytes: Int { ImageIntake.maxFileBytes }
    nonisolated static let maxRemoteBytes = 20 << 20
    static let imagesPerMessage = 8
    /// Vision's text models are loaded once, the first time any composer gets an image.
    @MainActor private static var warmedUp = false

    /// The commands the list offers and `send` runs; the skills stage swaps in a longer registry.
    @ObservationIgnored var commands = SlashCommandRegistry.standard
    /// The highlighted row of the command list.
    public internal(set) var slashSelection = 0
    /// Set by Esc; the list stays closed until the draft next changes.
    private var slashDismissed = false

    public init() {}

    private var commandHost: (any SlashCommandHost)? { host as? any SlashCommandHost }

    /// The commands the draft's prefix matches while the list is showing: the draft starts with a single `/`, has no
    /// whitespace yet, and the host takes commands. Empty otherwise.
    var slashMatches: [SlashCommand] {
        guard commandHost != nil, draft.hasPrefix("/"), !draft.hasPrefix("//"), !slashDismissed,
              !draft.contains(where: \.isWhitespace) else { return [] }
        return commands.matches(prefix: String(draft.dropFirst()))
    }

    var slashListShown: Bool { !slashMatches.isEmpty }

    /// Completes the draft to `/<name> ` so an argument can be typed.
    func complete(_ command: SlashCommand) { replaceDraft("/\(command.name) ", caret: command.name.count + 2) }

    /// Runs `command` as if its line had been sent, with no argument.
    func run(_ command: SlashCommand) {
        replaceDraft("/\(command.name)", caret: command.name.count + 1)
        send()
    }

    /// Intake or recognition is still running.
    var isBusy: Bool { pending > 0 || recognizing > 0 }

    /// Sets the draft and the caret together (an external change moves the editor's caret only when told to).
    func replaceDraft(_ text: String, caret offset: Int) {
        draft = text
        caret = offset..<offset
    }

    func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.phase.contains(.down) || press.phase.contains(.repeat) else { return .ignored }
        return handleKey(press.key, modifiers: press.modifiers)
    }

    /// The key table. Separate from `KeyPress` because MetalUI builds those only from real events.
    func handleKey(_ key: KeyEquivalent, modifiers: EventModifiers) -> KeyPress.Result {
        if slashListShown, let handled = handleListKey(key, modifiers: modifiers) { return handled }
        switch key {
        case .return:
            // The vertical field would take Return as a newline, so both cases are decided here, before the field.
            if modifiers.contains(.shift) { insertNewline(); return .handled }
            send()
            return .handled
        case .escape:
            guard let host else { return .ignored }
            // The open card comes first, on screen or scrolled out of sight: a second press stops the reply.
            if host.taskCardShown {
                host.ui.cardExpanded = false
            } else if host.isGenerating {
                host.stop()
            } else {
                return .ignored
            }
            return .handled
        default:
            return .ignored
        }
    }

    /// The keys the command list takes while it shows; nil leaves the key to the normal table (and the field).
    private func handleListKey(_ key: KeyEquivalent, modifiers: EventModifiers) -> KeyPress.Result? {
        let matches = slashMatches
        let index = min(slashSelection, matches.count - 1)
        switch key {
        case .upArrow: slashSelection = max(index - 1, 0)
        case .downArrow: slashSelection = min(index + 1, matches.count - 1)
        case .tab: complete(matches[index])
        case .return:
            if modifiers.contains(.shift) { return nil }
            run(matches[index])
        case .escape: slashDismissed = true
        default: return nil
        }
        return .handled
    }

    /// Replaces the selection (or inserts at the caret; the end when unknown) with a line break and puts the caret after it.
    func insertNewline() {
        let count = draft.count
        let range = caret.map { min($0.lowerBound, count)..<min($0.upperBound, count) } ?? count..<count
        var updated = draft
        let lower = updated.index(updated.startIndex, offsetBy: range.lowerBound)
        let upper = updated.index(updated.startIndex, offsetBy: range.upperBound)
        updated.replaceSubrange(lower..<upper, with: "\n")
        replaceDraft(updated, caret: range.lowerBound + 1)
    }

    /// Sends the trimmed draft and the attachments, then clears them; while a reply streams the message goes to the
    /// queue instead. Nothing to send does nothing (the draft stays). Intake still running is waited for, and text
    /// recognition for at most 3 s (an image that is not read by then goes with no text).
    func send() {
        guard let host, !sending else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A command runs in the app, at any time, and is never sent to the model.
        if let commandHost, case .command(let name, let argument) = SlashParse.parse(text, registry: commands),
           let command = commands.command(named: name) {
            replaceDraft("", caret: 0)
            if let line = command.run(argument, commandHost) { showError(line) }
            return
        }
        guard !text.isEmpty || !attachments.isEmpty || pending > 0 else { return }
        guard isBusy else { dispatch(); return }
        sending = true
        Task { [weak self, generation = sendGeneration] in
            guard let self else { return }
            while self.pending > 0 { try? await Task.sleep(for: .milliseconds(10)) }
            let deadline = ContinuousClock.now + self.recognitionWait
            while self.recognizing > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            guard generation == self.sendGeneration else { return }
            self.sending = false
            self.dispatch()
        }
    }

    /// Drops a send that is still waiting for pictures; the draft and the chips stay.
    func cancelSend() {
        sendGeneration += 1
        sending = false
    }

    /// The composer now sends to another chat than `old`: the chips' files move to that chat's folder.
    func moveFiles(from old: UUID) {
        guard let target = host?.attachmentTarget, target.chatID != old else { return }
        attachments = attachments.filter { move($0, from: old, to: target) }
    }

    private func move(_ attachment: ImageAttachment, from old: UUID, to target: AttachmentTarget) -> Bool {
        do {
            try target.store.move(attachment.allFiles, from: old, to: target.chatID)
            return true
        } catch {
            // The chip goes, so nothing would own what is left of it, in either folder.
            target.store.delete(attachment, chatID: old)
            target.store.delete(attachment, chatID: target.chatID)
            showError(ImageIntakeError.unreadable.userMessage)
            return false
        }
    }

    private func dispatch() {
        guard let host else { return }
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // `//` at the start sends a literal `/`.
        if commandHost != nil, case .message(let message) = SlashParse.parse(text, registry: commands) { text = message }
        let images = attachments
        guard !text.isEmpty || !images.isEmpty else { return }
        // A refused send keeps the draft and the chips. A queued message's images now belong to the queue, so the chips
        // clear without discarding their files.
        if case .refused(let line) = host.submit(text, images: images) {
            showError(line)
            return
        }
        host.ui.sendReveal += 1
        replaceDraft("", caret: 0)
        attachments = []
        thumbnails = [:]
        imageNotice = nil
    }

    // MARK: Queue

    /// Takes a queued message back into the box: its text after a line break when the box has text, its images as chips.
    /// Over 8 images the message stays queued and a line says why.
    func pullBack(_ id: String) {
        guard let host, let item = host.queue.items.first(where: { $0.id == id }) else { return }
        guard attachments.count + pending + item.images.count <= Self.imagesPerMessage else {
            showError(ImageIntakeError.tooMany.userMessage)
            return
        }
        guard let taken = host.takeQueued(id) else { return }
        requestFocus()
        if !taken.text.isEmpty {
            let text = draft.isEmpty ? taken.text : draft + "\n" + taken.text
            replaceDraft(text, caret: text.count)
        }
        guard !taken.images.isEmpty else { return }
        attachments.append(contentsOf: taken.images)
        if let target = host.attachmentTarget { for image in taken.images { loadThumbnail(image, target: target) } }
    }

    // MARK: Images

    /// Shows `text` for a few seconds.
    func showError(_ text: String) {
        error = text
        errorTask?.cancel()
        let duration = errorDuration
        errorTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.error = nil
        }
    }

    /// Takes a place for one more image, or shows why not (8 images a message).
    private func reserve() -> AttachmentTarget? {
        guard let target = host?.attachmentTarget else { showError(ImageIntakeError.unreadable.userMessage); return nil }
        guard attachments.count + pending < Self.imagesPerMessage else {
            showError(ImageIntakeError.tooMany.userMessage)
            return nil
        }
        if !Self.warmedUp {
            Self.warmedUp = true
            Task.detached(priority: .utility) { await TextRecognizer.warmUp() }
        }
        return target
    }

    /// Takes a place in `pendingAttachments`.
    private func beginPending(name: String?, isVideo: Bool) -> UUID {
        let item = PendingAttachment(id: UUID(), name: name, isVideo: isVideo)
        pendingAttachments.append(item)
        return item.id
    }

    /// Stops an intake that is still running (the chip's remove button): a video's frames are never kept, and the result of a
    /// picture that lands after this is thrown away.
    public func cancelPending(_ id: UUID) {
        guard pendingAttachments.contains(where: { $0.id == id }) else { return }
        pendingAttachments.removeAll { $0.id == id }
        intakeTasks.removeValue(forKey: id)?.cancel()
    }

    /// Stops every intake that is still running and waits until each has finished, so nothing they make is saved after the chat's
    /// files are removed (the chat is being deleted).
    func cancelAllPending() async {
        let tasks = Array(intakeTasks.values)
        pendingAttachments.removeAll()
        intakeTasks.removeAll()
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    /// Adds pasted or dropped image bytes as a chip; a refused image shows its error instead. Intake runs off the main
    /// actor, and so does reading the text in the image.
    func attach(data: Data, typeHint: String?, name: String?) {
        guard let target = reserve() else { return }
        let id = beginPending(name: name, isVideo: false)
        intakeTasks[id] = Task { [weak self] in await self?.ingest(id, target, read: { data }, typeHint: typeHint, name: name) }
    }

    /// Adds picture and video files (a drop or the file picker); other files are ignored. A video's frames are pulled off the
    /// main actor; the chip shows the same waiting state as a picture until they are ready.
    func attach(files: [URL]) {
        for url in files where Self.isAttachableFile(url) {
            guard let target = reserve() else { return }
            let id = beginPending(name: url.lastPathComponent, isVideo: Self.isVideoFile(url))
            intakeTasks[id] = Task { [weak self] in
                let result = await Self.intake(file: url, target: target, readsText: false)
                await self?.finishIngest(id, result, target: target)
            }
        }
    }

    /// Whether `url` is a file URL with an image extension.
    static func isImageFile(_ url: URL) -> Bool {
        url.isFileURL && ImageIntake.imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Whether `url` is a file URL with a video extension (`VideoFrames.extensions`).
    static func isVideoFile(_ url: URL) -> Bool {
        url.isFileURL && VideoFrames.extensions.contains(url.pathExtension.lowercased())
    }

    /// The files the composer and the terminal take in: pictures and videos.
    static func isAttachableFile(_ url: URL) -> Bool { isImageFile(url) || isVideoFile(url) }

    /// Fetches an image a browser dropped as a link, only when the network scope is on.
    func attach(remote url: URL) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        guard let target = reserve() else { return }
        let name = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? nil : url.lastPathComponent
        let id = beginPending(name: name, isVideo: false)
        intakeTasks[id] = Task { [weak self] in
            guard await target.networkAllowed() else {
                self?.endPending(id)
                self?.showError(Self.networkOff)
                return
            }
            guard let self else { return }
            let session = self.urlSession
            await self.ingest(id, target, read: { await Self.fetch(url, session: session) }, typeHint: url.pathExtension, name: name)
        }
    }

    static let networkOff = "Network access is off, so Bismuth can't fetch that image."

    /// Turns image bytes (nil when they could not be read) into a stored attachment of the target chat.
    static func intake(_ data: Data?, typeHint: String?, name: String?,
                       target: AttachmentTarget) async -> Result<ImageAttachment, ImageIntakeError> {
        guard let data else { return .failure(.unreadable) }
        do throws(ImageIntakeError) {
            return .success(try await ImageIntake.ingest(data, typeHint: typeHint, name: name, chatID: target.chatID,
                                                        store: target.store))
        } catch {
            return .failure(error)
        }
    }

    /// Reads a picture or a video file and stores it as an attachment of the target chat: the one intake path for the
    /// composer's drop, paste and file picker and for the terminal's `send`. A picture (symlinks resolved, 50 MB at most) is
    /// read off the main actor. A video is read in place, never copied: its frames are pulled off the main actor and kept as
    /// attachment files, and the work stops when the calling task is cancelled, leaving no files. Anything else is refused.
    static func intake(file url: URL, target: AttachmentTarget, readsText: Bool = true) async -> Result<ImageAttachment, AttachmentIntakeError> {
        let file = url.resolvingSymlinksInPath()
        if isVideoFile(file) {
            // Only a regular file (not a FIFO, a device or a link to one), so a read can't block or never end.
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true else {
                return .failure(.video(.unreadable))
            }
            do {
                return .success(try await VideoIntake.ingest(file, name: file.lastPathComponent, chatID: target.chatID, store: target.store,
                                                                  readsText: readsText))
            } catch is CancellationError {
                return .failure(.cancelled)
            } catch let error as VideoError {
                return .failure(.video(error))
            } catch {
                return .failure(.video(.unreadable))
            }
        }
        let data = await Task.detached(priority: .userInitiated) { read(file) }.value
        switch await intake(data, typeHint: file.pathExtension, name: file.lastPathComponent, target: target) {
        case .success(let image): return .success(image)
        case .failure(let error): return .failure(.image(error))
        }
    }

    /// Deletes an attachment's stored files (a video's frames too) and their scaled copies (off the main actor).
    static func discard(_ attachment: ImageAttachment, target: AttachmentTarget) {
        let store = target.store, chatID = target.chatID
        Task.detached(priority: .utility) { store.delete(attachment, chatID: chatID) }
    }

    private func ingest(_ id: UUID, _ target: AttachmentTarget, read: @escaping @Sendable () async -> Data?, typeHint: String?,
                        name: String?) async {
        let result = await Self.intake(await read(), typeHint: typeHint, name: name, target: target)
        await finishIngest(id, result.mapError { .image($0) }, target: target)
    }

    private func endPending(_ id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
        intakeTasks[id] = nil
    }

    private func finishIngest(_ id: UUID, _ result: Result<ImageAttachment, AttachmentIntakeError>, target: AttachmentTarget) async {
        // Removed while it ran: whatever it made is thrown away.
        guard pendingAttachments.contains(where: { $0.id == id }) else {
            if case .success(let attachment) = result { Self.discard(attachment, target: target) }
            return
        }
        landing = true
        // Told once, however this ends.
        defer {
            landing = false
            filesChanged?()
        }
        endPending(id)
        var target = target
        // The draft went to another chat while this was taken in: the files follow.
        if case .success(let attachment) = result, let now = host?.attachmentTarget, now.chatID != target.chatID {
            guard move(attachment, from: target.chatID, to: now) else { return }
            target = now
        }
        switch result {
        case .failure(.cancelled): break
        case .failure(let failure): showError(failure.userMessage)
        case .success(let attachment):
            attachments.append(attachment)
            if !noticeShown, let notice = host?.imageNotice() {
                noticeShown = true
                imageNotice = notice
            }
            // A picture's text is read now; a video's too, from its frames, once the chip is there.
            if let clip = attachment.clip {
                recognizeClip(attachment.id, clip, target: target)
            } else {
                recognize(attachment.id, target.store.url(chatID: target.chatID, file: attachment.file))
            }
            loadThumbnail(attachment, target: target)
        }
    }

    /// Decodes a chip's thumbnail off the main actor, if the attachment is still a chip when it is ready.
    private func loadThumbnail(_ attachment: ImageAttachment, target: AttachmentTarget) {
        let url = target.store.url(chatID: target.chatID, file: attachment.file)
        Task { [weak self] in
            let bitmap = await Task.detached(priority: .utility) { SnapshotThumbnails.decode(url, maxPixels: 96) }.value
            if let bitmap, self?.attachments.contains(where: { $0.id == attachment.id }) == true {
                self?.thumbnails[attachment.id] = bitmap
            }
        }
    }

    /// Reads the text in a stored image (off the main actor) and keeps it on the attachment, if it is still there.
    private func recognize(_ id: UUID, _ url: URL) {
        recognizing += 1
        Task { [weak self, recognizer] in
            let text = await recognizer(url)
            guard let self else { return }
            self.recognizing -= 1
            // Moved to another chat's folder while it was being read: read it there.
            if text?.isEmpty ?? true, let now = self.host?.attachmentTarget {
                let moved = now.store.url(chatID: now.chatID, file: url.lastPathComponent)
                if moved != url, !FileManager.default.fileExists(atPath: url.path) { return self.recognize(id, moved) }
            }
            if let index = self.attachments.firstIndex(where: { $0.id == id }) { self.attachments[index].keepText(text) }
        }
    }

    /// Reads the text in a video's frames (off the main actor) and keeps it on the attachment, if it is still there.
    private func recognizeClip(_ id: UUID, _ clip: VideoClip, target: AttachmentTarget) {
        recognizing += 1
        let chatID = target.chatID, store = target.store
        clipReads[id] = Task { [weak self, clipRecognizer] in
            let text = await clipRecognizer(clip, chatID, store)
            guard let self else { return }
            self.clipReads[id] = nil
            self.recognizing -= 1
            // The frames moved to another chat's folder while they were read: read them there.
            if text?.isEmpty ?? true, !Task.isCancelled, let now = self.host?.attachmentTarget, now.chatID != chatID {
                return self.recognizeClip(id, clip, target: now)
            }
            if !Task.isCancelled, let index = self.attachments.firstIndex(where: { $0.id == id }) {
                self.attachments[index].keepText(text)
            }
        }
    }

    func remove(_ id: UUID) {
        clipReads[id]?.cancel()
        guard let index = attachments.firstIndex(where: { $0.id == id }), let target = host?.attachmentTarget else { return }
        let removed = attachments.remove(at: index)
        thumbnails[id] = nil
        if attachments.isEmpty { imageNotice = nil }
        // The file was only for this draft; it and its scaled copies go.
        Self.discard(removed, target: target)
    }

    private nonisolated static func read(_ url: URL) -> Data? {
        // Only a regular file (not a FIFO, a device or a link to one), so a read can't block or never end.
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= maxFileBytes else { return nil }
        return try? Data(contentsOf: url)
    }

    /// The body of `url`, nil on any failure or past 20 MB.
    private nonisolated static func fetch(_ url: URL, session: URLSession) async -> Data? {
        do {
            let (bytes, response) = try await session.bytes(from: url)
            if response.expectedContentLength > maxRemoteBytes { return nil }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxRemoteBytes { return nil }
            }
            return data
        } catch {
            return nil
        }
    }
}
