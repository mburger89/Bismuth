import Foundation
import MetalUI

/// What ⌘V can bring into the composer besides text: a file copied in Finder, or picture bytes.
enum ComposerPaste: Transferable, Equatable {
    case file(URL)
    case image(ImageData)

    func exportedContentTypes() -> [ContentType] { [] }
    // The file address first: Finder also offers the name as text, and a picture's icon bytes.
    static func importedContentTypes() -> [ContentType] { [.fileURL, .png, .tiff, .jpeg] }
    func exported(as contentType: ContentType) -> Data? { nil }
    init?(importing data: Data, contentType: ContentType) {
        if contentType == .fileURL {
            guard let url = URL(string: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.isFileURL else { return nil }
            self = .file(url)
        } else {
            guard !data.isEmpty, let image = ImageData(importing: data, contentType: contentType) else { return nil }
            self = .image(image)
        }
    }

    /// The paste validator. Files: when at least one is a picture or video, those attach and nothing is typed; any other
    /// file declines, so its name is typed as before. Picture bytes: declined when the clipboard also holds text (a
    /// spreadsheet's cells), so text wins.
    @MainActor static func accepted(_ items: [ComposerPaste], clipboardHasText: Bool) -> [ComposerPaste] {
        let files = items.compactMap { item -> URL? in if case .file(let url) = item { url } else { nil } }
        if !files.isEmpty {
            let attachable = files.filter(ComposerModel.isAttachableFile)
            return attachable.map { .file($0) }
        }
        return clipboardHasText ? [] : items
    }
}
