@testable import BismuthCore
@testable import BismuthKit
import BismuthBrowse
import CoreGraphics
import Foundation
import ImageIO
import ImageIO
import Testing

/// Which pictures a send resolves: the ones the wire will send, with compacted steps not using up the budget.
@MainActor
@Suite struct ResolveImagesTests {
    @Test func compactedPicturesDoNotUseUpTheBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ri-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let attachments = AttachmentStore(root: root.appendingPathComponent("a"))
        let snapshots = SnapshotStore(root: root.appendingPathComponent("s"))
        let png = ComposerImageTests.png(width: 600, height: 600)
        let file = try attachments.save(png, ext: "png", chatID: chat)
        let image = ImageAttachment(name: "p", file: file, pixelWidth: 600, pixelHeight: 600, byteCount: png.count)
        var blocks: [ChatBlock] = [.user(id: "u1", text: "see this", images: [image])]
        for id in ["k1", "k2", "k3", "k4", "k5"] {
            let name = try snapshots.save(png, chatID: chat, blockID: id)
            blocks.append(.tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "c\(id)", name: "web_look", arguments: [:]),
                                                                status: .done, result: "Page: P", url: "https://a.test/",
                                                                snapshotFile: name)))
        }
        // Each picture costs the minimum, 1,024, against half of 8,192. k2 to k5 were compacted away: the wire skips them.
        let costs = ImageCosts(minimum: 1_024)
        let covered: Set<String> = ["k2", "k3", "k4", "k5"]
        let (paths, looks, _, _) = await ChatSession.resolveImages(blocks: blocks, length: 8_192, chatID: chat, costs: costs,
                                                                covered: covered, attachments: attachments, snapshots: snapshots)
        #expect(paths[image.id] != nil, "the request's own picture fits and goes as a picture")
        #expect(looks.keys.sorted() == ["k1.jpg"])
        // Counting the compacted pictures too, the request's picture would not fit.
        let (blind, _, _, _) = await ChatSession.resolveImages(blocks: blocks, length: 8_192, chatID: chat, costs: costs,
                                                            attachments: attachments, snapshots: snapshots)
        #expect(blind[image.id] == nil)
    }

    /// A portrait phone photo (sideways pixels, tag 6) attached through the app's intake: what a send resolves is upright.
    @Test func aSidewaysPhotoIsSentUpright() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ri-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = UUID()
        let attachments = AttachmentStore(root: root.appendingPathComponent("a"))
        let data = Self.sidewaysPhoto(width: 640, height: 360)
        let image = try await ImageIntake.ingest(data, typeHint: "image/jpeg", name: "phone.jpg", chatID: chat, store: attachments)
        #expect(image.pixelWidth == 360 && image.pixelHeight == 640)
        let blocks: [ChatBlock] = [.user(id: "u1", text: "what is this", images: [image])]
        let (paths, _, _, _) = await ChatSession.resolveImages(blocks: blocks, length: 16_384, chatID: chat, costs: ImageCosts(minimum: 1_024),
                                                              attachments: attachments, snapshots: nil)
        let sent = URL(fileURLWithPath: try #require(paths[image.id]))
        let source = try #require(CGImageSourceCreateWithURL(sent as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width: Int = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height: Int = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let tag: Int = props?[kCGImagePropertyOrientation] as? Int ?? 1
        #expect(width == 360 && height == 640 && tag == 1, "stored upright, no tag; got \(width)x\(height) tag \(tag)")
        // The white block was at the bottom-left of the stored pixels; turned clockwise it is at the top-left.
        let corner = Self.pixel(of: source, x: 3, y: 3)
        #expect(corner.0 > 240 && corner.1 > 240 && corner.2 > 240, "white corner at the top-left of the upright picture")
    }

    /// A JPEG stored `width` x `height` (white block at the bottom-left) with orientation tag 6.
    static func sidewaysPhoto(width: Int, height: Int) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.5, green: 0.3, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    /// The colour at (x, y) from the top-left of the image as displayed (tag applied).
    static func pixel(of source: CGImageSource, x: Int, y: Int) -> (Int, Int, Int) {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 10_000]
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)!
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let i = (y * image.width + x) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }
}
