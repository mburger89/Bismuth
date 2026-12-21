import BismuthBrowse
import CoreGraphics
import Foundation
import ImageIO
import MetalUI
import Observation

/// The decoded page snapshots the transcript shows, at most 20 at a time (the least recently shown goes first). A
/// snapshot is decoded off the main actor, never while a view renders; until it lands the view shows a placeholder.
@MainActor @Observable
public final class SnapshotThumbnails {
    /// The most thumbnails kept.
    nonisolated static let capacity = 20
    /// The thumbnail's width in points.
    static let thumbnailWidth: Float = 240
    /// The tallest a thumbnail shows, in points; a taller page is cut at the bottom.
    static let maxThumbnailHeight: Float = 180
    /// The sheet shows the snapshot 480 points wide, decoded at twice that.
    nonisolated static let fullPixels = 960

    /// Decoded thumbnails by block id.
    private(set) var bitmaps: [String: ImageBitmap] = [:]
    /// The one full-size snapshot the sheet shows.
    private(set) var full: (blockID: String, bitmap: ImageBitmap)?
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Bumped by `drop`, so a decode started before it is told apart when it lands.
    @ObservationIgnored private var generations: [String: Int] = [:]
    @ObservationIgnored private var store: SnapshotStore?
    @ObservationIgnored private var chatID: UUID?

    init() {}

    /// Tells the cache where this chat's snapshots live.
    func configure(store: SnapshotStore, chatID: UUID) {
        self.store = store
        self.chatID = chatID
    }

    /// Where a block's snapshot file is, nil when the cache has no store.
    func url(for file: String) -> URL? {
        guard let store, let chatID else { return nil }
        return store.url(chatID: chatID, file: file)
    }

    /// Starts decoding a block's thumbnail unless it is there or on its way. Call it from `onAppear`, not from a body.
    func loadThumbnail(blockID: String, file: String, scale: Double) {
        if bitmaps[blockID] != nil {
            order.removeAll { $0 == blockID }
            order.append(blockID)
            return
        }
        guard let url = url(for: file), inFlight.insert(blockID).inserted else { return }
        let generation = generations[blockID, default: 0]
        Task { [weak self] in
            let pixels = Int((Double(Self.thumbnailWidth) * max(1, scale)).rounded())
            let bitmap = await Task.detached(priority: .utility) { Self.decode(url, maxPixels: pixels) }.value
            self?.landed(blockID, bitmap, generation: generation)
        }
    }

    /// Lets go of a block's thumbnail (its picture was hidden). A decode still on its way is discarded when it lands.
    func drop(blockID: String) {
        generations[blockID, default: 0] += 1
        inFlight.remove(blockID)
        order.removeAll { $0 == blockID }
        if bitmaps[blockID] != nil { bitmaps[blockID] = nil }
    }

    /// Starts decoding the snapshot the sheet shows, at its full size.
    func loadFull(blockID: String, file: String) {
        if full?.blockID == blockID { return }
        guard let url = url(for: file) else { return }
        Task { [weak self] in
            let bitmap = await Task.detached(priority: .userInitiated) { Self.decode(url, maxPixels: Self.fullPixels) }.value
            if let bitmap { self?.full = (blockID, bitmap) }
        }
    }

    /// Lets go of the sheet's full-size snapshot.
    func dropFull() { full = nil }

    private func landed(_ blockID: String, _ bitmap: ImageBitmap?, generation: Int) {
        // A drop since the decode started: it is not wanted, and `inFlight` belongs to a newer load.
        guard generations[blockID, default: 0] == generation else { return }
        inFlight.remove(blockID)
        guard let bitmap else { return }
        bitmaps[blockID] = bitmap
        order.removeAll { $0 == blockID }
        order.append(blockID)
        while order.count > Self.capacity { bitmaps[order.removeFirst()] = nil }
    }

    /// Decodes an image file with ImageIO into RGBA, `maxPixels` wide, and never larger than the file. Runs off the main actor.
    nonisolated static func decode(_ url: URL, maxPixels: Int) -> ImageBitmap? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Never above the stored size: ImageIO would scale a small image up.
        var longest = maxPixels
        if let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int {
            // `maxPixels` is a width here; ImageIO bounds the longer side, so a tall page keeps its width.
            longest = w > maxPixels ? Int((Double(maxPixels) * Double(max(w, h)) / Double(w)).rounded()) : max(w, h)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? ImageBitmap(width: width, height: height, rgba: rgba) : nil
    }
}

/// The sheet's item: the block whose snapshot is open.
struct SnapshotSheetItem: Identifiable, Equatable {
    let id: String
}
