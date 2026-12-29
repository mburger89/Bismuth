import AppKit
import BismuthCore
import Foundation
import MetalUI

/// A picture in a model's answer (`![alt](url "title")`). A web picture is a card with a "Load image" button until
/// the user clicks it (or the setting loads it by itself); local and inline pictures show at once. All state lives
/// in `ui.answerImages`, so a streaming answer that rebuilds this view keeps it.
///
/// The Markdown image hook calls `AnswerImageView(url:alt:title:chatID:ui:)`.
struct AnswerImageView: Component {
    /// The address as the answer wrote it.
    let url: String
    let alt: String
    let title: String
    let chatID: UUID
    let ui: ChatUIState
    @Environment(\.displayScale) var displayScale
    @Environment(\.fileDialogs) var dialogs

    static let maxHeight: Float = 480
    static let cardTitle = "Picture"
    static let loadButton = "Load image"
    static let retryButton = "Try again"

    /// The card's title: the alt text, or "Picture" when it is empty.
    static func heading(alt: String) -> String {
        let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? cardTitle : trimmed
    }

    /// The host shown under the title; empty for local and inline pictures.
    static func host(of address: String) -> String {
        if case .web(let url) = AnswerImageAddress.classify(address) { return url.host ?? "" }
        return ""
    }

    /// Errors for which "Try again" can help.
    static func canRetry(_ error: AnswerImageError) -> Bool {
        switch error {
        case .outsideFolders, .unsupported, .localNetwork, .notAPicture, .tooLarge: false
        case .timedOut, .failed: true
        }
    }

    var content: some ElementGroup {
        let url = url, chatID = chatID, ui = ui, scale = Float(max(1, displayScale)), dialogs = dialogs
        let model = ui.answerImages
        let heading = Self.heading(alt: alt)
        let host = Self.host(of: url)
        VStack(alignment: .leading, spacing: Pixels(0)) {
            switch model.phase(url) {
            case .card:
                PictureCard(heading: heading, host: host, chip: "", url: url) {
                    Button(Self.loadButton) { model.load(url, chatID: chatID) }
                        .buttonStyle(BubbleButtonStyle())
                        .cornerRadius(Pixels(8))
                        .accessibilityIdentifier("answer-image-load")
                }
            case .loading:
                PictureCard(heading: heading, host: host, chip: "Loading", url: url) {
                    EmptyGroup()
                }
            case .failed(let error):
                PictureCard(heading: heading, host: host, chip: "", url: url, failed: true) {
                    VStack(alignment: .leading, spacing: Pixels(6)) {
                        Text(verbatim: error.message).font(size: 12).foregroundColor(.errorInk)
                            .accessibilityIdentifier("answer-image-error")
                        if Self.canRetry(error) {
                            Button(Self.retryButton) { model.load(url, chatID: chatID) }
                                .buttonStyle(BubbleButtonStyle())
                                .cornerRadius(Pixels(8))
                                .accessibilityIdentifier("answer-image-retry")
                        }
                    }
                }
            case .loaded(let picture):
                let natural = Pixels(Float(picture.bitmap.width) / scale)
                Image(picture.bitmap, scale: 1, label: Text(heading))
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: natural, maxHeight: Pixels(Self.maxHeight))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contextMenu {
                        Button("Copy Image") { AnswerImageActions.copy(picture.file) }
                            .accessibilityIdentifier("answer-image-copy")
                        Button("Save Image\u{2026}") { Task { await AnswerImageActions.save(picture, dialogs: dialogs) } }
                            .accessibilityIdentifier("answer-image-save")
                        if let web = picture.webURL {
                            Button("Open in Browser") { ui.openURL(web) }
                                .accessibilityIdentifier("answer-image-open")
                        }
                    }
                    .accessibilityIdentifier("answer-image-loaded")
            }
        }
        .onAppear { model.appeared(url, chatID: chatID) }
    }
}

/// A picture that is not shown yet, inside the reply's bubble: what it is, where from, and what can be done.
private struct PictureCard<Actions: ElementGroup>: Component {
    let heading: String
    let host: String
    let chip: String
    let url: String
    var failed = false
    let actions: Actions

    init(heading: String, host: String, chip: String, url: String, failed: Bool = false,
         @ElementBuilder actions: () -> Actions) {
        self.heading = heading; self.host = host; self.chip = chip; self.url = url; self.failed = failed
        self.actions = actions()
    }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(8)) {
            HStack(spacing: Pixels(8)) {
                Image(systemName: failed ? "exclamationmark.triangle" : "photo").font(.system(size: 12))
                    .foregroundColor(failed ? Color.errorInk : Color.mutedInk).accessibilityHidden(true)
                Text(verbatim: heading).font(size: 13)
                if !host.isEmpty { Text(verbatim: host).font(size: 12).foregroundColor(.mutedInk) }
                if !chip.isEmpty {
                    Text(verbatim: chip).font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("block-chip-answer-image-\(url)")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("block-header-answer-image-\(url)")
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the right-click menu of a loaded picture does.
@MainActor
enum AnswerImageActions {
    /// Puts the picture on the pasteboard as an image.
    static func copy(_ file: URL, to pasteboard: NSPasteboard = .general) {
        guard let image = NSImage(contentsOf: file) else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    /// The name the save dialog starts with.
    static func suggestedName(_ picture: AnswerImages.Loaded) -> String {
        let ext = picture.file.pathExtension
        if let web = picture.webURL {
            let last = web.lastPathComponent
            if last.contains("."), last != "/" { return last }
            return "picture." + ext
        }
        return picture.file.lastPathComponent
    }

    /// Asks where to save, then copies the picture's file there.
    static func save(_ picture: AnswerImages.Loaded, dialogs: FileDialogs) async {
        guard let destination = try? await dialogs.saveFile(defaultFilename: suggestedName(picture)) else { return }
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.copyItem(at: picture.file, to: destination)
    }
}
