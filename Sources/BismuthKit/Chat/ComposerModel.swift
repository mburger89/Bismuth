// Adapted from Alloy ComposerModel.swift at ff5563e
// Attachments adapted from Alloy ComposerModel.swift at 2e1647e
import BismuthCore
import Foundation
import MetalUI
import Observation

/// The model behind the composer: the draft and its keys. Return sends, ⇧Return adds a line, Esc stops a running reply.
@MainActor @Observable
public final class ComposerModel {
    public var draft = "" {
        didSet { if draft != oldValue { slashSelection = 0; slashDismissed = false } }
    }
    /// The editor's selection as `Character` offsets into ``draft`` (`TextField(selectedOffsets:)`); empty is the
    /// caret and `nil` is unknown (the end of the draft is used).
    public var caret: Range<Int>?
    /// Whether the message field holds the keyboard focus, kept by the view.
    @ObservationIgnored var hasFocus = false
    /// The chat this composer sends to; set by the column. Weak: the host owns the UI state that owns this model.
    @ObservationIgnored weak var host: (any ChatHost)?

    /// The images waiting to be sent with the next message, in the order they were added.
    public internal(set) var attachments: [ImageAttachment] = []
    /// Images whose intake is still running; the view shows an `attachment-pending` placeholder while it is above 0.
    public internal(set) var pending = 0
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
    @ObservationIgnored private var errorTask: Task<Void, Never>?
    @ObservationIgnored var errorDuration: Duration = .seconds(5)
    /// How long Send waits for text recognition that is still running.
    @ObservationIgnored var recognitionWait: Duration = .seconds(3)
    /// Reads the text in a stored image; tests swap it.
    @ObservationIgnored var recognizer: @Sendable (URL) async -> String = { await TextRecognizer.recognize($0) }
    /// The session a dropped link is fetched with; tests swap it.
    @ObservationIgnored var urlSession: URLSession = .shared
    /// The most image bytes a file or fetched URL may hold.
    nonisolated static let maxFileBytes = 50 << 20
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
            guard let host, host.isGenerating else { return .ignored }
            host.stop()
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
        Task { [weak self] in
            guard let self else { return }
            while self.pending > 0 { try? await Task.sleep(for: .milliseconds(10)) }
            let deadline = ContinuousClock.now + self.recognitionWait
            while self.recognizing > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            self.sending = false
            self.dispatch()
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

    /// Adds pasted or dropped image bytes as a chip; a refused image shows its error instead. Intake runs off the main
    /// actor, and so does reading the text in the image.
    func attach(data: Data, typeHint: String?, name: String?) {
        guard let target = reserve() else { return }
        pending += 1
        Task { [weak self] in await self?.ingest(target, read: { data }, typeHint: typeHint, name: name) }
    }

    /// Adds image files (a drop or the file picker); other files are ignored.
    func attach(files: [URL]) {
        for url in files where Self.isImageFile(url) {
            guard let target = reserve() else { return }
            pending += 1
            Task { [weak self] in
                let result = await Self.intake(file: url, target: target)
                await self?.finishIngest(result, target: target)
            }
        }
    }

    /// Whether `url` is a file URL with an image extension (the only files the composer and the terminal take in).
    static func isImageFile(_ url: URL) -> Bool {
        url.isFileURL && ImageIntake.imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Fetches an image a browser dropped as a link, only when the network scope is on.
    func attach(remote url: URL) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        guard let target = reserve() else { return }
        pending += 1
        Task { [weak self] in
            guard await target.networkAllowed() else {
                self?.pending -= 1
                self?.showError(Self.networkOff)
                return
            }
            let name = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? nil : url.lastPathComponent
            guard let self else { return }
            let session = self.urlSession
            await self.ingest(target, read: { await Self.fetch(url, session: session) }, typeHint: url.pathExtension, name: name)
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

    /// Reads an image file (symlinks resolved, 50 MB at most, off the main actor) and stores it as an attachment of the
    /// target chat. The composer's file picker and the terminal's `send` both come through here.
    static func intake(file url: URL, target: AttachmentTarget) async -> Result<ImageAttachment, ImageIntakeError> {
        let file = url.resolvingSymlinksInPath()
        let data = await Task.detached(priority: .userInitiated) { read(file) }.value
        return await intake(data, typeHint: file.pathExtension, name: file.lastPathComponent, target: target)
    }

    /// Deletes an attachment's stored file and its scaled copies (off the main actor).
    static func discard(_ attachment: ImageAttachment, target: AttachmentTarget) {
        let url = target.store.url(chatID: target.chatID, file: attachment.file)
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            for copy in (try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
            where copy.hasPrefix(url.lastPathComponent + ".model") {
                try? fm.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(copy))
            }
        }
    }

    private func ingest(_ target: AttachmentTarget, read: @escaping @Sendable () async -> Data?, typeHint: String?,
                        name: String?) async {
        await finishIngest(await Self.intake(await read(), typeHint: typeHint, name: name, target: target), target: target)
    }

    private func finishIngest(_ result: Result<ImageAttachment, ImageIntakeError>, target: AttachmentTarget) async {
        pending -= 1
        switch result {
        case .failure(let failure): showError(failure.userMessage)
        case .success(let attachment):
            attachments.append(attachment)
            if !noticeShown, let notice = host?.imageNotice() {
                noticeShown = true
                imageNotice = notice
            }
            recognize(attachment.id, target.store.url(chatID: target.chatID, file: attachment.file))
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
            if let index = self.attachments.firstIndex(where: { $0.id == id }) { self.attachments[index].recognizedText = text }
        }
    }

    func remove(_ id: UUID) {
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
