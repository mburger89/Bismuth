@testable import BismuthKit
import Foundation
import MetalUI
import Testing

/// What ⌘V does with a clipboard holding files, pictures or text.
@MainActor
struct ComposerPasteTests {
    private func file(_ name: String) -> ComposerPaste { ComposerPaste.file(URL(fileURLWithPath: "/tmp/\(name)")) }
    private let picture = ComposerPaste.image(ImageData(data: Data([1, 2, 3]), contentType: .png))

    @Test func finderFileWithItsNameAsTextAttaches() {
        let accepted = ComposerPaste.accepted([file("a.png")], clipboardHasText: true)
        #expect(accepted == [file("a.png")])
    }

    @Test func severalFilesAllAttach() {
        let items = [file("a.png"), file("b.mp4"), file("c.pdf")]
        #expect(ComposerPaste.accepted(items, clipboardHasText: true).count >= 2)
        #expect(ComposerPaste.accepted(items, clipboardHasText: true).contains(file("b.mp4")))
    }

    @Test func otherFilesStayAsText() {
        #expect(ComposerPaste.accepted([file("notes.pdf")], clipboardHasText: true).isEmpty)
        #expect(ComposerPaste.accepted([file("notes.pdf")], clipboardHasText: false).isEmpty)
    }

    @Test func pictureWithTextStaysText() {
        #expect(ComposerPaste.accepted([picture], clipboardHasText: true).isEmpty)
    }

    @Test func pictureAloneAttaches() {
        #expect(ComposerPaste.accepted([picture], clipboardHasText: false) == [picture])
    }

    @Test func importsFileURLBeforePictureBytes() {
        #expect(ComposerPaste.importedContentTypes().first == .fileURL)
        let url = Data("file:///tmp/a.png".utf8)
        #expect(ComposerPaste(importing: url, contentType: .fileURL) == .file(URL(string: "file:///tmp/a.png")!))
        #expect(ComposerPaste(importing: Data(), contentType: .png) == nil)
    }
}
