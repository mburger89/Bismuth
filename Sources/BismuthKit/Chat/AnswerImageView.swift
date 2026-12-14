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
                BlockChrome(kind: .notice, title: heading, summary: host, id: "answer-image-\(url)") {
                    Button(Self.loadButton) { model.load(url, chatID: chatID) }
                        .accessibilityIdentifier("answer-image-load")
                }
            case .loading:
                BlockChrome(kind: .notice, title: heading, summary: host, chip: "Loading", id: "answer-image-\(url)") {
                    EmptyGroup()
                }
            case .failed(let error):
                BlockChrome(kind: .error, title: heading, summary: host, id: "answer-image-\(url)") {
                    VStack(alignment: .leading, spacing: Pixels(6)) {
                        Text(verbatim: error.message).font(size: 12).foregroundColor(.errorInk)
                            .accessibilityIdentifier("answer-image-error")
                        if Self.canRetry(error) {
                            Button(Self.retryButton) { model.load(url, chatID: chatID) }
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
