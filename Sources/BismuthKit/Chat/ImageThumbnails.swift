import BismuthCore
import Foundation
import MetalUI
import Observation

/// The decoded images the transcript shows on user messages: a 120 pt thumbnail each, at most 40 at a time (the least
/// recently shown goes first), and the one image the sheet shows at up to 960 px. Everything is decoded off the main
/// actor, never while a view renders; until a decode lands the view shows a placeholder.
@MainActor @Observable
public final class ImageThumbnails {
    nonisolated static let capacity = 40
    /// A thumbnail's longest side in points.
    nonisolated static let thumbnailSide: Float = 120
    /// The sheet's image: its longest side in pixels.
    nonisolated static let fullPixels = 960

    private(set) var bitmaps: [UUID: ImageBitmap] = [:]
    private(set) var full: (id: UUID, bitmap: ImageBitmap)?
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var inFlight: Set<UUID> = []
    @ObservationIgnored private var store: AttachmentStore?
    @ObservationIgnored private var chatID: UUID?

    init() {}

    func configure(store: AttachmentStore, chatID: UUID) {
        self.store = store
        self.chatID = chatID
    }

    private func url(for attachment: ImageAttachment) -> URL? {
        guard let store, let chatID else { return nil }
        return store.url(chatID: chatID, file: attachment.file)
    }

    /// `SnapshotThumbnails.decode` bounds the width; the longest side is what a thumbnail is measured by.
    nonisolated static func width(forLongest side: Int, of attachment: ImageAttachment) -> Int {
        let w = max(1, attachment.pixelWidth), h = max(1, attachment.pixelHeight)
        return w >= h ? side : max(1, Int((Double(side) * Double(w) / Double(h)).rounded()))
    }

    /// Starts decoding a thumbnail unless it is there or on its way. Call it from `onAppear`, not from a body.
    func loadThumbnail(_ attachment: ImageAttachment, scale: Double) {
        let id = attachment.id
        if bitmaps[id] != nil {
            order.removeAll { $0 == id }
            order.append(id)
            return
        }
        guard let url = url(for: attachment), inFlight.insert(id).inserted else { return }
        let side = Int((Double(Self.thumbnailSide) * max(1, scale)).rounded())
        let width = Self.width(forLongest: side, of: attachment)
        Task { [weak self] in
            let bitmap = await Task.detached(priority: .utility) { SnapshotThumbnails.decode(url, maxPixels: width) }.value
            self?.landed(id, bitmap)
        }
    }

    /// Starts decoding the image the sheet shows.
    func loadFull(_ attachment: ImageAttachment) {
        if full?.id == attachment.id { return }
        guard let url = url(for: attachment) else { return }
        let width = Self.width(forLongest: Self.fullPixels, of: attachment)
        Task { [weak self] in
            let bitmap = await Task.detached(priority: .userInitiated) { SnapshotThumbnails.decode(url, maxPixels: width) }.value
            if let bitmap { self?.full = (attachment.id, bitmap) }
        }
    }

    func dropFull() { full = nil }

    private func landed(_ id: UUID, _ bitmap: ImageBitmap?) {
        inFlight.remove(id)
        guard let bitmap else { return }
        bitmaps[id] = bitmap
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > Self.capacity { bitmaps[order.removeFirst()] = nil }
    }
}

/// The sheet's item: the image that is open.
struct ImageSheetItem: Identifiable, Equatable {
    let attachment: ImageAttachment
    var id: UUID { attachment.id }
}

/// A user message's images: each a 120 pt thumbnail with its badge. A click opens the sheet; the tooltip is the text read
/// from the image.
struct ImageThumbnail: Component {
    let attachment: ImageAttachment
    let ui: ChatUIState
    @Environment(\.displayScale) var displayScale
    private func thumbnail(_ bitmap: ImageBitmap?) -> some ElementGroup {
        let attachment = attachment, ui = ui
        let read = Self.help(attachment)
        return Button { ui.imageSheet = ImageSheetItem(attachment: attachment) } label: {
            if let bitmap {
                let factor = Float(max(bitmap.width, bitmap.height)) / ImageThumbnails.thumbnailSide
                Image(bitmap, scale: factor, label: Text(attachment.shownName))
                    .frame(width: Pixels(Float(bitmap.width) / factor), height: Pixels(Float(bitmap.height) / factor))
                    .clipped()
            } else {
                Color.markdownCodeFill
                    .frame(width: Pixels(ImageThumbnails.thumbnailSide), height: Pixels(ImageThumbnails.thumbnailSide))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attachment.shownName)
        .accessibilityIdentifier("image-thumb-\(attachment.id.uuidString)")
        .help(read)
    }

    /// The text read from the picture, or that it couldn't be read.
    static func help(_ attachment: ImageAttachment) -> String {
        attachment.textUnreadable == true ? "The text in this picture couldn't be read." : attachment.recognizedText ?? ""
    }

    var content: some ElementGroup {
        let attachment = attachment, ui = ui, scale = displayScale
        let key = attachment.id.uuidString
        let bitmap = ui.images.bitmaps[attachment.id]
        VStack(alignment: .leading, spacing: Pixels(2)) {
            thumbnail(bitmap)
                .onAppear { ui.images.loadThumbnail(attachment, scale: scale) }
            if let sent = attachment.sentAsImage {
                Text(verbatim: sent ? "seen" : "text only").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("image-badge-\(key)")
            }
        }
    }
}

/// The sheet over the chat: the image at up to 960 px, its name and Close.
struct ImageSheet: Component {
    let attachment: ImageAttachment
    let ui: ChatUIState

    static let width: Float = 480

    var content: some ElementGroup {
        let attachment = attachment, ui = ui
        let full = ui.images.full?.id == attachment.id ? ui.images.full?.bitmap : nil
        VStack(alignment: .leading, spacing: Pixels(10)) {
            if let full {
                // 960 px at 480 points: sharp on a 2x display.
                let factor = Float(max(full.width, full.height)) / Self.width
                Image(full, scale: factor, label: Text(attachment.shownName))
                    .accessibilityIdentifier("image-full-\(attachment.id.uuidString)")
            } else {
                Color.markdownCodeFill.frame(width: Pixels(Self.width), height: Pixels(300))
            }
            HStack(spacing: Pixels(8)) {
                Text(verbatim: attachment.shownName).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                Spacer()
                // Escape closes the sheet by itself, which does the same.
                IconButton(.close, id: "image-sheet-close") { ui.imageSheet = nil }
            }
            .frame(width: Pixels(Self.width))
        }
        .padding(inset(16, 16))
        .onAppear { ui.images.loadFull(attachment) }
        .onDisappear { ui.images.dropFull() }
    }
}
