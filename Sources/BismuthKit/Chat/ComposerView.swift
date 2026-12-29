// Adapted from Alloy ComposerView.swift at ff5563e
// Attachment chips, paste and drop adapted from Alloy ComposerView.swift at 2e1647e
import BismuthCore
import BismuthWire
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

/// The message box: a plus for files, the field with the context ring, and one round button. Return sends, ⇧Return adds a
/// line, Esc stops.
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
        let draft = Binding<String>(get: { model.draft }, set: { model.draft = $0 })
        let caret = Binding<Range<Int>?>(get: { model.caret }, set: { if model.caret != $0 { model.caret = $0 } })
        let clipboard = clipboard, scale = displayScale
        let compacting = host.isCompacting
        let progress = compacting ? host.compactionProgress ?? 0 : 0
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if let client = host.waitingFor {
                ComposerNote(text: "Waiting for \(client)\u{2026}", ink: .mutedInk, id: "waiting-for-client")
            }
            if let notice = model.imageNotice {
                ComposerNote(text: notice, ink: .mutedInk, id: "image-notice")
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
                .frame(height: Pixels(AttachmentChip.side + 8))
                .accessibilityIdentifier("attachment-row")
            }
            if compacting {
                CompactingBar(progress: progress).equatable()
            }
            HStack(alignment: .bottom, spacing: Pixels(8)) {
                AttachButton(model: model).equatable()
                HStack(alignment: .bottom, spacing: Pixels(8)) {
                    TextField("Message", text: draft, selectedOffsets: caret, prompt: Text("Message").foregroundColor(.mutedInk), axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .lineLimit(1...8)
                        .accessibilityIdentifier("composer")
                        .focused($fieldFocused)
                        .onChange(of: fieldFocused) { _, new in model.hasFocus = new }
                        .onAppear { fieldFocused = true }
                        .onChange(of: model.focusRequests) { _, _ in fieldFocused = true }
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
                        .padding(Edges(top: Pixels(11.5), right: Pixels(0), bottom: Pixels(11.5), left: Pixels(15)))
                    RingSlot(host: host).equatable()
                    RoundButton(host: host, model: model, generating: host.isGenerating, stopping: host.isStopping).equatable()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("composer-box")
                .suggestionOverlay(isPresented: Binding<Bool>(get: { model.slashListShown }, set: { _ in }), edge: .top) {
                    SlashList(model: model, style: style)
                }
                .background(alignment: .center) { FieldBackdrop().equatable() }
            }
            if let message = model.error {
                ComposerNote(text: message, ink: .errorInk, id: "composer-error")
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
        .padding(inset(12, 6))
    }
}

/// The ring, where there are figures. It reads them itself, so a keystroke, which re-runs the box, leaves them alone.
struct RingSlot<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host

    var content: some ElementGroup {
        let host = host
        if let ring = host.ring {
            ContextRing(values: ring, passed: { host.refreshTimes() }).equatable()
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.host === b.host }
}

/// The field's fill and edge, a capsule at one line. A background of its own, so a keystroke skips it.
struct FieldBackdrop: Component, Equatable {
    var content: some ElementGroup {
        let shape = RoundedRectangle(cornerRadius: Pixels(20))
        let rim = Color.glassRim
        shape.fill(Color.islandFill).overlay { shape.stroke(rim) }
    }
}

/// A line about the box (an error, a notice), on its own fill: it may stand over the transcript or on glass.
struct ComposerNote: Component {
    let text: String
    let ink: Color
    let id: String

    var content: some ElementGroup {
        let text = text, ink = ink, id = id
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: text).font(size: 12).foregroundColor(ink).lineSpacing(TextSpacing.small)
                .accessibilityIdentifier(id)
        }
        .padding(inset(12, 6))
        .background(alignment: .center) { RoundedRectangle(cornerRadius: Pixels(12)).fill(Color.bubbleFill) }
    }
}

/// The plus and its file importer. Its own skippable component: it reads nothing the draft changes, so a keystroke
/// leaves it alone.
struct AttachButton: Component, @MainActor Equatable {
    let model: ComposerModel
    @State var importing = false

    var content: some ElementGroup {
        let model = model
        let importing = $importing
        VStack(spacing: 0) {
            IconButton(.addFile, id: "attach-image", size: 32, ink: Color(.textPrimary), fill: .controlFill,
                       cornerRadius: 16) { importing.wrappedValue = true }
        }
        .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(4), left: Pixels(0)))
        .fileImporter(isPresented: importing, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { model.attach(files: urls) }
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.model === b.model }
}

/// The one round button: Stop while a reply runs and the box is empty, else Send (which queues during a reply). While
/// stopping it is dimmed. Only during a reply does it read whether the box holds anything.
struct RoundButton<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host
    let model: ComposerModel
    let generating: Bool
    let stopping: Bool

    var content: some ElementGroup {
        VStack(spacing: 0) { current }
            .padding(Edges(top: Pixels(0), right: Pixels(5), bottom: Pixels(5), left: Pixels(0)))
    }

    /// While no reply runs it is always Send, and does not ask what the box holds: drawing it pale in an empty box, as the
    /// drawings do, would take the first character from 47 element requests to 53.
    @ElementBuilder private var current: some ElementGroup {
        let host = host, model = model
        if generating, !model.hasContent {
            if stopping {
                button(.stop, id: "stopping", words: "Stopping\u{2026}", dimmed: true, sends: false) {}
            } else {
                button(.stop, id: "stop", sends: false) { host.stop() }
            }
        } else {
            button(.send, id: "send", sends: true) { model.send() }
        }
    }

    /// Clicks go through `RoundClicks`, so a double click can't send and then stop, or stop twice. VoiceOver's press is
    /// one act, so it is not held back.
    private func button(_ icon: HelpIcon, id: String, words: String? = nil, dimmed: Bool = false, sends: Bool,
                        action: @escaping @MainActor () -> Void) -> some ElementGroup {
        let fill: Color = dimmed ? Color.accentFill.opacity(0.4) : .accentFill
        return IconButton(icon, help: words, id: id, size: 30, ink: .onAccent, isDisabled: dimmed, fill: fill,
                          hoverFill: Color.accentFill.opacity(0.85), cornerRadius: 15, press: action,
                          action: { [model] in if model.roundClicks.allows(sends: sends) { action() } })
    }

    static func == (a: Self, b: Self) -> Bool {
        a.host === b.host && a.model === b.model && a.generating == b.generating && a.stopping == b.stopping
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
        let name = attachment.shownName
        let length = attachment.clip.map { ClipPolicy.timeText($0.seconds) }
        HStack(spacing: Pixels(4)) {
            ZStack {
                if let bitmap {
                    // A video's picture keeps its shape, so the play mark sits at its middle.
                    let height = length == nil ? Self.side : Self.side * Float(bitmap.height) / Float(max(bitmap.width, bitmap.height))
                    Image(bitmap, scale: Float(max(bitmap.width, bitmap.height)) / Self.side, label: Text(name))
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
            .frame(width: Pixels(Self.side), height: Pixels((length == nil ? nil : bitmap)
                   .map { Self.side * Float($0.height) / Float(max($0.width, $0.height)) } ?? Self.side))
            // The name gives way (down to a few letters, up to a sensible length); the length never does.
            Text(name).foregroundColor(.mutedInk).lineLimit(1)
                .frame(minWidth: Pixels(48), maxWidth: Pixels(Self.nameMaxWidth), alignment: .leading)
            if let length {
                Text(verbatim: length).font(size: 11).foregroundColor(.mutedInk).lineLimit(1).fixedSize()
                    .accessibilityIdentifier("attachment-length-\(attachment.id.uuidString)")
            }
            IconButton(.close, help: "Remove \(name)", id: "attachment-remove-\(attachment.id.uuidString)",
                       size: 20) { remove() }
        }
        .padding(Edges(top: Pixels(2), right: Pixels(4), bottom: Pixels(2), left: Pixels(2)))
        .background(alignment: .center) { RoundedRectangle(cornerRadius: Pixels(10)).fill(Color.bubbleFill) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(length.map { "Video, \(name), \($0) long" } ?? name)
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
        let text = item.name.map { "Adding \(VisibleText.label($0))\u{2026}" } ?? "Adding \(what)\u{2026}"
        HStack(spacing: Pixels(4)) {
            Text(verbatim: text).foregroundColor(.mutedInk).lineLimit(1)
                .frame(minWidth: Pixels(48), maxWidth: Pixels(AttachmentChip.nameMaxWidth + 40), alignment: .leading)
                .accessibilityIdentifier("attachment-pending")
            IconButton(.close, help: "Stop adding \(item.name ?? what)",
                       id: "attachment-pending-remove-\(item.id.uuidString)", size: 20) { cancel() }
        }
        .padding(Edges(top: Pixels(2), right: Pixels(4), bottom: Pixels(2), left: Pixels(8)))
        .background(alignment: .center) { RoundedRectangle(cornerRadius: Pixels(10)).fill(Color.bubbleFill) }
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
