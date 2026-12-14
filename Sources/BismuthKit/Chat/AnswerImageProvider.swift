import Foundation
import MetalUI
import MetalUIMarkdown

/// Draws the pictures in assistant answers: MetalUI's Markdown view asks it for every paragraph that is exactly one
/// image. One instance per chat, held by `ChatUIState` (MetalUI compares providers by identity, so a new one per render
/// would defeat the equatable fast path). `chatID` is set once the chat is known; `ui` is weak because the state owns this.
@MainActor
final class AnswerImageProvider: MarkdownImageProvider {
    var chatID: UUID
    private weak var ui: ChatUIState?

    init(chatID: UUID = UUID(), ui: ChatUIState) {
        self.chatID = chatID
        self.ui = ui
    }

    func view(for image: MarkdownImage) -> AnyElement {
        guard let ui else { return AnyElement(VStack(alignment: .leading, spacing: Pixels(0)) { Text(verbatim: image.alt) }) }
        let chatID = chatID
        return AnyElement(VStack(alignment: .leading, spacing: Pixels(0)) {
            AnswerImageView(url: image.url, alt: image.alt, title: image.title ?? "", chatID: chatID, ui: ui)
        })
    }
}
