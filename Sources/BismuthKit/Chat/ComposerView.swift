// Adapted from Alloy ComposerView.swift at ff5563e
// Attachment chips, paste and drop adapted from Alloy ComposerView.swift at 2e1647e
import BismuthCore
import Foundation
import MetalUI

// Adapted from Alloy ComposerView.swift at 2e1647e
/// What the composer accepts by drop: image bytes of a format MetalUI names, a file URL, or a web link.
private enum ComposerDrop: Transferable {
    case image(Data)
    case file(URL)
    case remote(URL)

    func exportedContentTypes() -> [ContentType] { [] }
    // Image bytes first: a browser that offers both the picture and its address is read without the network.
    static func importedContentTypes() -> [ContentType] { [.fileURL, .png, .tiff, .jpeg, .url] }
    func exported(as contentType: ContentType) -> Data? { nil }
    init?(importing data: Data, contentType: ContentType) {
        if contentType == .fileURL || contentType == .url {
            guard let url = URL(string: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            self = url.isFileURL ? .file(url) : .remote(url)
        } else {
            guard !data.isEmpty else { return nil }
            self = .image(data)
        }
    }
}

/// The Thinking toggle and Send / Stop button above the message field. Return sends, ⇧Return adds a line, Esc stops.
struct ComposerView<Host: ChatHost>: Component {
    let host: Host
    /// Owned by the host's ``ChatUIState``, so the draft survives the column being rebuilt.
    let model: ComposerModel
    let style: AppearanceStyle
    @FocusState var fieldFocused: Bool
    /// The window's clipboard, read by the paste validator to let a text paste through to the field.
    @Environment(\.clipboard) var clipboard
    @Environment(\.displayScale) var displayScale

    var content: some ElementGroup {
        let host = host, model = model
        let generating = host.isGenerating
        let draft = Binding<String>(get: { model.draft }, set: { model.draft = $0 })
        let caret = Binding<Range<Int>?>(get: { model.caret }, set: { if model.caret != $0 { model.caret = $0 } })
        let thinking = Binding<Bool>(get: { host.thinking }, set: { host.thinking = $0 })
        let clipboard = clipboard, scale = displayScale
        // Read once, so a queue change (and only that) re-runs the composer; the draft is not read here.
        let queued = host.queue.items
        // Read once, like the queue: the status changes only when a shown figure does, never per streamed token.
        let status = host.status
        let compacting = host.isCompacting
        let progress = compacting ? host.compactionProgress ?? 0 : 0
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if !queued.isEmpty {
                QueueList(items: queued, generating: generating, host: host, model: model, style: style).equatable()
            }
            if let notice = model.imageNotice {
                Text(notice).font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("image-notice")
            }
            if !model.attachments.isEmpty || model.pending > 0 {
                // One row that scrolls sideways when it is full, so every chip keeps its size and its remove button.
                ScrollView(.horizontal) {
                    HStack(spacing: Pixels(8)) {
                        ForEach(model.pendingAttachments) { item in
                            PendingChip(item: item) { model.cancelPending(item.id) }
                        }
                        ForEach(model.attachments) { attachment in
                            AttachmentChip(attachment: attachment, bitmap: model.thumbnails[attachment.id]) { model.remove(attachment.id) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: Pixels(AttachmentChip.side + 4))
                .accessibilityIdentifier("attachment-row")
            }
            if compacting {
                CompactingBar(progress: progress).equatable()
            }
            HStack(alignment: .bottom, spacing: Pixels(8)) {
                TextField("Message", text: draft, selectedOffsets: caret, prompt: Text("Message").foregroundColor(.mutedInk), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .accessibilityIdentifier("composer")
                    .focused($fieldFocused)
                    .onChange(of: fieldFocused) { _, new in model.hasFocus = new }
                    .onAppear { fieldFocused = true }
                    .onDisappear { model.hasFocus = false }
                    .onKeyPress(phases: [.down, .repeat]) { press in model.handleKey(press) }
                    // ⌘V is offered here before the field. Files copied in Finder (at least one picture or video) attach and type
                    // nothing; a text paste, any other file, and a spreadsheet's text plus image still reach the field: text wins.
                    .pasteDestination(for: ComposerPaste.self, action: { items in
                        var files: [URL] = []
                        for item in items {
                            switch item {
                            case .file(let url): files.append(url)
                            case .image(let image): model.attach(data: image.data, typeHint: image.contentType.identifier, name: nil)
                            }
                        }
                        model.attach(files: files)
                    }, validator: { ComposerPaste.accepted($0, clipboardHasText: clipboard.hasContent(of: .text)) })
                    // The field grows from one line to eight (wrapped lines count), then scrolls inside.
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(inset(8, 6))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("composer-box")
                    .background(Color.cardFill)
                    .cornerRadius(Pixels(Float(style.cornerRadius)))
                    .suggestionOverlay(isPresented: Binding<Bool>(get: { model.slashListShown }, set: { _ in }), edge: .top) {
                        SlashList(model: model, style: style)
                    }
                AttachButton(model: model, style: style).equatable()
                if let client = host.waitingFor {
                    Text(verbatim: "Waiting for \(client)\u{2026}").foregroundColor(.mutedInk)
                        .accessibilityIdentifier("waiting-for-client")
                }
                SendButton(host: host, model: model, style: style, generating: generating, stopping: host.isStopping).equatable()
            }
            StatusLine(host: host, status: status, style: style).equatable()
            Toggle("Thinking", isOn: thinking)
                .accessibilityIdentifier("thinking-toggle")
            if let message = model.error {
                Text(message).foregroundColor(.errorInk).accessibilityIdentifier("composer-error")
            }
        }
        .dropDestination(for: ComposerDrop.self) { drops, _ in
            var files: [URL] = []
            for drop in drops {
                switch drop {
                case .image(let data): model.attach(data: data, typeHint: nil, name: nil)
                case .file(let url): files.append(url)
                case .remote(let url): model.attach(remote: url)
                }
            }
            model.attach(files: files)
            return true
        }
        .padding(inset(12, 10))
    }
}

/// The Attach button and its file importer. Its own skippable component: it reads nothing the draft changes, so a keystroke leaves it (and its
/// pill style) alone.
struct AttachButton: Component, @MainActor Equatable {
    let model: ComposerModel
    let style: AppearanceStyle
    @State var importing = false

    var content: some ElementGroup {
        let model = model
        let importing = $importing
        Button("Attach") { importing.wrappedValue = true }
            .buttonStyle(PillButtonStyle(style: style))
            .accessibilityIdentifier("attach-image")
            .fileImporter(isPresented: importing, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { model.attach(files: urls) }
            }
    }

    static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.style == b.style }
}

/// Send, Stop or the disabled Stopping button; the state it shows comes in as values, so it re-runs only when it changes.
struct SendButton<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host
    let model: ComposerModel
    let style: AppearanceStyle
    let generating: Bool
    let stopping: Bool

    var content: some ElementGroup {
        let host = host, model = model
        if generating {
            HStack(spacing: Pixels(8)) {
                // Send queues the message; with nothing in the box it does nothing, as when idle.
                Button("Send") { model.send() }
                    .buttonStyle(PillButtonStyle(style: style))
                    .accessibilityIdentifier("send")
                if stopping {
                    Button("Stopping\u{2026}") {}
                        .buttonStyle(PillButtonStyle(style: style))
                        .disabled(true)
                        .accessibilityIdentifier("stopping")
                } else {
                    Button("Stop") { host.stop() }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("stop")
                }
            }
        } else {
            Button("Send") { model.send() }
                .buttonStyle(PillButtonStyle(style: style))
                .accessibilityIdentifier("send")
        }
    }

    static func == (a: Self, b: Self) -> Bool {
        a.host === b.host && a.model === b.model && a.style == b.style && a.generating == b.generating && a.stopping == b.stopping
    }
}

// Adapted from Alloy ComposerView.swift at 2e1647e
/// One attachment: its thumbnail, its name and a remove button.
struct AttachmentChip: Component {
    let attachment: ImageAttachment
    let bitmap: ImageBitmap?
    let remove: @MainActor () -> Void
    static let side: Float = 40
    static let nameMaxWidth: Float = 160

    var content: some ElementGroup {
        let attachment = attachment, bitmap = bitmap, remove = remove
        let length = attachment.clip.map { ClipPolicy.timeText($0.seconds) }
        HStack(spacing: Pixels(4)) {
            ZStack {
                if let bitmap {
                    // A video's picture keeps its shape, so the play mark sits at its middle.
                    let height = length == nil ? Self.side : Self.side * Float(bitmap.height) / Float(max(bitmap.width, bitmap.height))
                    Image(bitmap, scale: Float(max(bitmap.width, bitmap.height)) / Self.side, label: Text(attachment.name))
                        .frame(width: Pixels(Self.side), height: Pixels(height))
                        .clipped()
                } else {
                    Color.markdownCodeFill.frame(width: Pixels(Self.side), height: Pixels(Self.side))
                }
                if length != nil {
                    // The play mark: a video is not a picture.
                    Text(verbatim: "\u{25B6}").font(size: 14).foregroundColor(.white)
                        .padding(inset(5, 3)).background(Color.black.opacity(0.55)).cornerRadius(Pixels(8))
                        .accessibilityIdentifier("attachment-play-\(attachment.id.uuidString)")
                }
            }
            .frame(width: Pixels(Self.side), height: Pixels(length == nil || bitmap == nil ? Self.side
                   : Self.side * Float(bitmap!.height) / Float(max(bitmap!.width, bitmap!.height))))
            // The name gives way (down to a few letters, up to a sensible length); the length never does.
            Text(attachment.name).foregroundColor(.mutedInk).lineLimit(1)
                .frame(minWidth: Pixels(48), maxWidth: Pixels(Self.nameMaxWidth), alignment: .leading)
            if let length {
                Text(verbatim: length).font(size: 11).foregroundColor(.mutedInk).lineLimit(1).fixedSize()
                    .accessibilityIdentifier("attachment-length-\(attachment.id.uuidString)")
            }
            Button("\u{00D7}") { remove() }
                .accessibilityLabel("Remove \(attachment.name)")
                .accessibilityIdentifier("attachment-remove-\(attachment.id.uuidString)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(length.map { "Video, \(attachment.name), \($0) long" } ?? attachment.name)
        .accessibilityIdentifier("attachment-chip-\(attachment.id.uuidString)")
    }
}

/// A picture or video that is still being taken in: its name (or "image") and a remove button that stops the work.
struct PendingChip: Component, @MainActor Equatable {
    let item: PendingAttachment
    let cancel: @MainActor () -> Void

    static func == (l: PendingChip, r: PendingChip) -> Bool { l.item == r.item }

    var content: some ElementGroup {
        let item = item, cancel = cancel
        let what = item.isVideo ? "video" : "image"
        let text = item.name.map { "Adding \($0)\u{2026}" } ?? "Adding \(what)\u{2026}"
        HStack(spacing: Pixels(4)) {
            Text(verbatim: text).foregroundColor(.mutedInk).lineLimit(1)
                .frame(minWidth: Pixels(48), maxWidth: Pixels(AttachmentChip.nameMaxWidth + 40), alignment: .leading)
                .accessibilityIdentifier("attachment-pending")
            Button("\u{00D7}") { cancel() }
                .accessibilityLabel("Stop adding \(item.name ?? what)")
                .accessibilityIdentifier("attachment-pending-remove-\(item.id.uuidString)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attachment-pending-\(item.id.uuidString)")
    }
}

/// The command list above the field: a row per matching command, the selected one marked. Taps complete or run it.
struct SlashList: Component {
    let model: ComposerModel
    let style: AppearanceStyle

    var content: some ElementGroup {
        let model = model
        let matches = model.slashMatches
        let selected = min(model.slashSelection, max(matches.count - 1, 0))
        VStack(alignment: .leading, spacing: Pixels(2)) {
            ForEach(Array(matches.enumerated()), id: \.element.name) { index, command in
                Button {
                    if command.takesArgument { model.complete(command) } else { model.run(command) }
                } label: {
                    HStack(spacing: Pixels(8)) {
                        Text("/\(command.name)")
                        Text(command.help).foregroundColor(.mutedInk)
                    }
                    .padding(inset(8, 4))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(index == selected ? Color.controlFill : Color.clear)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("slash-row-\(command.name)")
            }
        }
        .padding(inset(4, 4))
        .background(Color.cardFill)
        .cornerRadius(Pixels(Float(style.cornerRadius)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("slash-list")
    }
}
