@testable import BismuthCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite struct ImageIntakeTests {
    // MARK: fixtures

    static func makeImage(_ w: Int, _ h: Int, shade: UInt8 = 120) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: CGFloat(shade) / 255, green: 0.3, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h / 2))
        return ctx.makeImage()!
    }

    static func encode(_ images: [CGImage], as type: UTType) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, images.count, nil)!
        for image in images { CGImageDestinationAddImage(dest, image, nil) }
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func withStore<T>(_ body: (AttachmentStore, UUID) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-intake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(AttachmentStore(root: root), UUID())
    }

    func size(of url: URL) -> (Int, Int) {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
        return ImageIntake.pixelSize(of: source)!
    }

    // MARK: ingest

    @Test func pngKeptAsIs() async throws {
        try await withStore { store, chat in
            let data = Self.encode([Self.makeImage(40, 20)], as: .png)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: "shot.png", chatID: chat, store: store)
            #expect(a.file.hasSuffix(".png"))
            #expect(a.name == "shot.png")
            #expect((a.pixelWidth, a.pixelHeight) == (40, 20))
            #expect(a.byteCount == data.count)
            #expect(try Data(contentsOf: store.url(chatID: chat, file: a.file)) == data)
        }
    }

    @Test func jpegKeptAsIs() async throws {
        try await withStore { store, chat in
            let data = Self.encode([Self.makeImage(30, 30)], as: .jpeg)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect(a.file.hasSuffix(".jpg"))
            #expect(try Data(contentsOf: store.url(chatID: chat, file: a.file)) == data)
        }
    }

    @Test func tiffBecomesPng() async throws {
        try await withStore { store, chat in
            let data = Self.encode([Self.makeImage(32, 16)], as: .tiff)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect(a.file.hasSuffix(".png"))
            let stored = try Data(contentsOf: store.url(chatID: chat, file: a.file))
            #expect(stored.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
            #expect(a.byteCount == stored.count)
            #expect((a.pixelWidth, a.pixelHeight) == (32, 16))
        }
    }

    @Test func gifFirstFrame() async throws {
        try await withStore { store, chat in
            let data = Self.encode([Self.makeImage(24, 12, shade: 10), Self.makeImage(24, 12, shade: 200)], as: .gif)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect(a.file.hasSuffix(".png"))
            let source = CGImageSourceCreateWithURL(store.url(chatID: chat, file: a.file) as CFURL, nil)!
            #expect(CGImageSourceGetCount(source) == 1)
            #expect((a.pixelWidth, a.pixelHeight) == (24, 12))
        }
    }

    @Test func garbageIsUnreadable() async throws {
        try await withStore { store, chat in
            await #expect(throws: ImageIntakeError.unreadable) {
                try await ImageIntake.ingest(Data("not an image".utf8), typeHint: "image/png", name: nil,
                                             chatID: chat, store: store)
            }
        }
    }

    @Test func namesAreNumberedWithinTheChat() async throws {
        try await withStore { store, chat in
            let data = Self.encode([Self.makeImage(8, 8)], as: .png)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            let b = try await ImageIntake.ingest(data, typeHint: nil, name: "  ", chatID: chat, store: store)
            let c = try await ImageIntake.ingest(data, typeHint: nil, name: "cat.png", chatID: chat, store: store)
            let d = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            let other = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: UUID(), store: store)
            #expect([a.name, b.name, c.name, d.name] == ["Image 1", "Image 2", "cat.png", "Image 4"])
            #expect(other.name == "Image 1")
        }
    }

    @Test func userTexts() {
        #expect(ImageIntakeError.unreadable.userMessage == "Couldn't read that image.")
        #expect(ImageIntakeError.tooMany.userMessage == "Up to 8 pictures or videos per message.")
        #expect(ImageIntakeError.tooMany.localizedDescription == "Up to 8 pictures or videos per message.")
    }

    // MARK: store

    @Test func deleteAllRemovesFolder() async throws {
        try await withStore { store, chat in
            let file = try store.save(Data([1, 2, 3]), ext: "png", chatID: chat)
            let dir = store.url(chatID: chat, file: file).deletingLastPathComponent()
            #expect(FileManager.default.fileExists(atPath: dir.path))
            try store.deleteAll(chatID: chat)
            #expect(!FileManager.default.fileExists(atPath: dir.path))
            try store.deleteAll(chatID: chat)  // missing folder is fine
        }
    }

    // MARK: scaling

    @Test func scaledCopyFitsLongestSide() async throws {
        try await withStore { store, chat in
            let file = try store.save(Self.encode([Self.makeImage(5120, 2880)], as: .png), ext: "png", chatID: chat)
            let url = store.url(chatID: chat, file: file)
            let copy = try await ImageScaling.modelCopy(of: url)
            #expect(copy.lastPathComponent == file + ".model.png")
            let (w, h) = size(of: copy)
            #expect(w == 1344)
            #expect(h == 756)
            let stamp = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date
            let again = try await ImageScaling.modelCopy(of: url)
            #expect(again == copy)
            #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date == stamp)
        }
    }

    @Test func nonDefaultSideGetsItsOwnName() async throws {
        try await withStore { store, chat in
            let file = try store.save(Self.encode([Self.makeImage(2000, 1000)], as: .png), ext: "png", chatID: chat)
            let url = store.url(chatID: chat, file: file)
            let big = try await ImageScaling.modelCopy(of: url)
            let small = try await ImageScaling.modelCopy(of: url, longestSide: 512)
            #expect(big.lastPathComponent == file + ".model.png")
            #expect(small.lastPathComponent == file + ".model-512.png")
            #expect(size(of: big) == (1344, 672))
            #expect(size(of: small) == (512, 256))
        }
    }

    @Test func smallImageNotScaled() async throws {
        try await withStore { store, chat in
            let file = try store.save(Self.encode([Self.makeImage(800, 600)], as: .png), ext: "png", chatID: chat)
            let url = store.url(chatID: chat, file: file)
            #expect(try await ImageScaling.modelCopy(of: url) == url)
            #expect(!FileManager.default.fileExists(atPath: url.path + ".model.png"))
        }
    }

    // MARK: threading

    @MainActor
    @Test func ingestRunsOffMainActor() async throws {
        let data = Self.encode([Self.makeImage(5120, 2880)], as: .tiff)  // forces a decode and PNG encode
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-intake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root)
        // Same measure as BrowseMainThreadPerfTests: a 120 Hz ticker on the main actor; a tick later than 8.3 ms past
        // its deadline is a lost frame, meaning the main thread was busy.
        let clock = ContinuousClock()
        let period = Duration.nanoseconds(8_333_333)
        func ms(_ d: Duration) -> Double { Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000 }
        // Ticks are attributed by their deadline, so a tick delayed past `end` by a blocked main thread still counts.
        var ticks: [(due: ContinuousClock.Instant, late: Double)] = []
        let ticker = Task { @MainActor in
            var due = clock.now + period
            while !Task.isCancelled {
                try? await clock.sleep(until: due)
                let now = clock.now
                ticks.append((due, ms(now - due)))
                due = max(due + period, now)
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        let start = clock.now
        _ = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: UUID(), store: store)
        let end = clock.now
        try await Task.sleep(for: .milliseconds(30))
        ticker.cancel()
        let inside = ticks.filter { $0.due >= start && $0.due <= end }
        let worst = inside.map(\.late).max() ?? 0
        print("ingestRunsOffMainActor ingest \(ms(end - start)) ms, \(inside.count) ticks, max late tick \(worst) ms")
        #expect(inside.count >= Int(ms(end - start) / 8.4) / 2 && inside.count >= 3, "too few ticks landed in the window")
        #expect(worst <= 8.3)
    }

    // MARK: orientation and concurrency

    static func oriented(_ image: CGImage, as type: UTType, orientation: Int) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test func tiffWithOrientationBecomesUprightPng() async throws {
        try await withStore { store, chat in
            let data = Self.oriented(Self.makeImage(60, 30), as: .tiff, orientation: 6)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect((a.pixelWidth, a.pixelHeight) == (30, 60))
            let stored = CGImageSourceCreateWithURL(store.url(chatID: chat, file: a.file) as CFURL, nil)!
            #expect(ImageIntake.pixelSize(of: stored)! == (30, 60))
            #expect(ImageIntake.orientation(of: stored) == 1)
        }
    }

    @Test func jpegWithOrientationReportsUprightSize() async throws {
        try await withStore { store, chat in
            let data = Self.oriented(Self.makeImage(60, 30), as: .jpeg, orientation: 6)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect(a.file.hasSuffix(".jpg"))
            #expect((a.pixelWidth, a.pixelHeight) == (30, 60))
            // The model copy agrees with the reported size.
            let big = Self.oriented(Self.makeImage(2000, 1000), as: .jpeg, orientation: 6)
            let b = try await ImageIntake.ingest(big, typeHint: nil, name: nil, chatID: chat, store: store)
            #expect((b.pixelWidth, b.pixelHeight) == (1000, 2000))
            let copy = try await ImageScaling.modelCopy(of: store.url(chatID: chat, file: b.file))
            #expect(size(of: copy) == (672, 1344))
        }
    }

    /// The colour at (x, y) of `url` as displayed, y from the top, after the orientation tag is applied.
    static func displayedPixel(of url: URL, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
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

    /// A phone photo is stored sideways with a tag saying how to turn it. The copy the engine gets must be upright with no
    /// tag, even when the picture is small enough to need no scaling: neither engine reads the tag.
    @Test func smallTaggedJpegGetsAnUprightCopy() async throws {
        try await withStore { store, chat in
            // Stored 60 x 30; the white block is at the bottom-left of the stored pixels. Tag 6: turn clockwise to display,
            // so it shows 30 x 60 with the white block at the top-left.
            let data = Self.oriented(Self.makeImage(60, 30), as: .jpeg, orientation: 6)
            let a = try await ImageIntake.ingest(data, typeHint: nil, name: nil, chatID: chat, store: store)
            let original = store.url(chatID: chat, file: a.file)
            let copy = try await ImageScaling.modelCopy(of: original)
            #expect(copy != original, "a tagged picture is never sent as it is")
            #expect(size(of: copy) == (30, 60))
            let source = CGImageSourceCreateWithURL(copy as CFURL, nil)!
            #expect(ImageIntake.orientation(of: source) == 1)
            let top = Self.displayedPixel(of: copy, x: 3, y: 3)
            let bottom = Self.displayedPixel(of: copy, x: 26, y: 56)
            #expect(top.r > 240 && top.g > 240 && top.b > 240, "white block at the top-left once upright")
            #expect(bottom.g < 100, "the other corner is the coloured background")
        }
    }

    @Test func untaggedSmallJpegIsStillSentAsItIs() async throws {
        try await withStore { store, chat in
            let a = try await ImageIntake.ingest(Self.encode([Self.makeImage(60, 30)], as: .jpeg), typeHint: nil, name: nil,
                                                 chatID: chat, store: store)
            let original = store.url(chatID: chat, file: a.file)
            #expect(try await ImageScaling.modelCopy(of: original) == original)
        }
    }

    @Test func concurrentModelCopiesDoNotThrow() async throws {
        try await withStore { store, chat in
            let file = try store.save(Self.encode([Self.makeImage(3000, 2000)], as: .png), ext: "png", chatID: chat)
            let url = store.url(chatID: chat, file: file)
            let results = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<6 { group.addTask { try await ImageScaling.modelCopy(of: url) } }
                var all: [URL] = []
                for try await r in group { all.append(r) }
                return all
            }
            #expect(Set(results).count == 1)
            #expect(size(of: results[0]) == (1344, 896))
        }
    }
}
