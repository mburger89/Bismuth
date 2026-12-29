import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A sent message's pictures: what they cost while typing, and how they are placed.
@MainActor
@Suite(.serialized) struct SentPicturesTests {
    /// The later keys' element requests in a chat with one message per entry of `counts`, holding that many pictures.
    private func keystrokes(_ counts: [Int], pictures: Bool, text: String? = nil) async throws -> [Int] {
        var later: [Int] = []
        try await withFixture(withModels: false) { f in
            let chatID = UUID()
            var blocks: [StoredBlock] = []
            var ids: [UUID] = []
            for (message, count) in counts.enumerated() {
                var images: [ImageAttachment] = []
                for n in 0..<(pictures ? count : 0) {
                    var image = try await ImageIntake.ingest(ComposerImageTests.png(width: 400, height: 300), typeHint: "image/png",
                                                             name: "p\(message)-\(n).png", chatID: chatID, store: f.app.attachmentStore)
                    image.recognizedText = text
                    images.append(image)
                    ids.append(image.id)
                }
                blocks.append(.user(id: "u\(message)", text: "message \(message)", images: images))
            }
            try await f.chats.save(ChatRecord(id: chatID, title: "Pictures", createdAt: Date(), updatedAt: Date(), blocks: blocks))
            await f.app.refreshChatList()
            await f.app.open(chatID)
            let session = try #require(f.app.current)
            let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(1600))) { rootView(app: f.app) }
            window.tick(); window.tick()
            try await window.runUntil { ids.allSatisfy { session.ui.images.bitmaps[$0] != nil } }
            for id in ids { _ = try window.element(identifier: "image-thumb-\(id.uuidString)") }
            for _ in 0..<12 { window.tick() }
            _ = try typeFourKeys(window)
            later = try typeFourKeys(window).later
        }
        return later
    }

    @Test(arguments: [[2], [5], [8], [2, 5, 8]])
    func typingDoesNotRebuildSentPictures(_ counts: [Int]) async throws {
        let without = try await keystrokes(counts, pictures: false)
        let with = try await keystrokes(counts, pictures: true)
        let withText = try await keystrokes(counts, pictures: true, text: "words read from it")
        print("PICTURES \(counts) without=\(without) with=\(with) with-help=\(withText)")
        for (a, b) in zip(with, without) { #expect(a <= b, "\(counts): \(with) against \(without)") }
        for (a, b) in zip(withText, without) { #expect(a <= b, "\(counts) with help: \(withText) against \(without)") }
    }

    /// Pictures per row, around the widths where it changes: 120 pt each, 6 pt apart.
    @Test(arguments: [(1, 0.0, 1), (2, 246.0, 2), (2, 245.0, 1), (5, 624.0, 5), (5, 623.0, 4), (5, 498.0, 4), (5, 497.0, 3),
                      (8, 372.0, 3), (8, 371.0, 2), (8, 246.0, 2), (8, 245.0, 1), (8, 0.0, 1), (4, 497.0, 3), (3, 371.0, 2)])
    func picturesPerRow(_ count: Int, _ width: Double, _ perRow: Int) {
        let origins = PictureRows.arrange(Array(repeating: SizeD(width: 120, height: 90), count: count), width: width).origins
        #expect(origins.filter { $0.y == 0 }.count == perRow)
    }

    @Test func noWidthIsOneRow() {
        let arranged = PictureRows.arrange(Array(repeating: SizeD(width: 120, height: 90), count: 8), width: nil)
        #expect(arranged.origins.allSatisfy { $0.y == 0 })
        #expect(arranged.size == SizeD(width: 1002, height: 90))
    }

    /// The same places as the `ViewThatFits` rows it replaces, with wide, tall, square and unsent-badge pictures, in one
    /// window resized across every change.
    @Test(arguments: [1, 2, 3, 4, 5, 8])
    func placesPicturesAsViewThatFitsDid(_ count: Int) async throws {
        try await withFixture(withModels: false) { f in
            let shapes = [(400, 300), (300, 900), (900, 200), (200, 200), (30, 400)]
            var pictures: [ImageAttachment] = []
            for n in 0..<count {
                let shape = shapes[n % shapes.count]
                var image = try await ImageIntake.ingest(ComposerImageTests.png(width: shape.0, height: shape.1), typeHint: "image/png",
                                                         name: "\(n).png", chatID: UUID(), store: f.app.attachmentStore)
                image.sentAsImage = n % 3 == 0 ? false : nil
                pictures.append(image)
            }
            let sent = pictures
            // Placeholders stand in for the thumbnails; the badges and the two sizes of picture still differ.
            let ui = ChatUIState(), reference = ChatUIState()
            @MainActor func window(_ old: Bool) throws -> TestWindow {
                let window = try TestWindow(size: Size(width: Pixels(1100), height: Pixels(1600))) {
                    VStack(alignment: .leading, spacing: 0) {
                        if old { FittingRows(pictures: sent, ui: reference) } else { SentPictures(pictures: sent, ui: ui) }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                window.tick()
                return window
            }
            let new = try window(false), old = try window(true)
            var layouts: Set<[Float]> = []
            for width in stride(from: 1100, through: 100, by: -7) + [1100, 1002, 1001, 624, 623, 498, 497, 372, 371, 246, 245] {
                for window in [new, old] {
                    window.resize(to: Size(width: Pixels(Float(width)), height: Pixels(1600)))
                    window.tick(); window.tick()
                }
                let places = try sent.map { try new.element(identifier: "image-thumb-\($0.id.uuidString)").frame }
                let wanted = try sent.map { try old.element(identifier: "image-thumb-\($0.id.uuidString)").frame }
                #expect(places == wanted, "width \(width)")
                layouts.insert(places.map(\.origin.y.value))
            }
            #expect(layouts.count >= min(count, 4), "the widths reached \(layouts.count) layouts")
        }
    }
}

/// How `SentPictures` was laid out before `PictureRows`.
private struct FittingRows: Component {
    let pictures: [ImageAttachment]
    let ui: ChatUIState

    var content: some ElementGroup {
        let count = pictures.count
        ViewThatFits(in: .horizontal) {
            rows(of: count)
            if count > 4 { rows(of: 4) }
            if count > 3 { rows(of: 3) }
            if count > 2 { rows(of: 2) }
            if count > 1 { rows(of: 1) }
        }
    }

    private struct Line: Identifiable {
        let pictures: [ImageAttachment]
        var id: UUID { pictures[0].id }
    }

    private func rows(of perRow: Int) -> some ProposalElementGroup {
        let pictures = pictures, ui = ui
        let lines = stride(from: 0, to: pictures.count, by: max(1, perRow)).map {
            Line(pictures: Array(pictures[$0..<min($0 + perRow, pictures.count)]))
        }
        return VStack(alignment: .leading, spacing: Pixels(6)) {
            ForEach(lines) { line in
                HStack(alignment: .top, spacing: Pixels(6)) {
                    ForEach(line.pictures) { image in ImageThumbnail(attachment: image, ui: ui) }
                }
            }
        }
    }
}
