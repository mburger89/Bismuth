import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Adapted from Alloy Sources/AlloyCore/Chat/ImageEncoding.swift at 2e1647e

/// Why an image could not become an attachment.
public enum ImageIntakeError: Error, Equatable, Sendable, LocalizedError {
    case unreadable
    /// Over 8 images in one message. The composer enforces it; `ingest` does not count.
    case tooMany

    /// The line the composer shows.
    public var userMessage: String {
        switch self {
        case .unreadable: "Couldn't read that image."
        case .tooMany: "Up to 8 pictures or videos per message."
        }
    }

    public var errorDescription: String? { userMessage }
}

/// Turns pasted, dropped or read image bytes into an ``ImageAttachment`` stored in the chat's folder.
public enum ImageIntake {
    /// PNG and JPEG are kept as they are; any other decodable format becomes PNG (first frame only).
    /// `typeHint` is a MIME type or UTI, used only when the bytes do not say. Runs off the caller's actor.
    public static func ingest(_ data: Data, typeHint: String?, name: String?, chatID: UUID,
                              store: AttachmentStore) async throws(ImageIntakeError) -> ImageAttachment {
        let result: Result<ImageAttachment, ImageIntakeError> = await Task.detached(priority: .userInitiated) {
            do throws(ImageIntakeError) {
                return .success(try ingestSync(data, typeHint: typeHint, name: name, chatID: chatID, store: store))
            } catch {
                return .failure(error)
            }
        }.value
        return try result.get()
    }

    private static func ingestSync(_ data: Data, typeHint: String?, name: String?, chatID: UUID,
                                   store: AttachmentStore) throws(ImageIntakeError) -> ImageAttachment {
        guard let ready = modelReady(data, typeHint: typeHint) else { throw .unreadable }
        let file: String
        do {
            file = try store.save(ready.data, ext: ready.ext, chatID: chatID)
        } catch {
            throw .unreadable
        }
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName = given.isEmpty ? "Image \(store.imageCount(chatID: chatID))" : given
        return ImageAttachment(name: displayName, file: file, pixelWidth: ready.width, pixelHeight: ready.height,
                               byteCount: ready.data.count)
    }

    /// The most image bytes a file or fetched URL may hold.
    public static let maxFileBytes = 50 << 20

    /// PNG and JPEG unchanged; any other decodable format as PNG (first frame, orientation applied). nil when it does
    /// not decode.
    public static func modelReady(_ data: Data, typeHint: String?) -> (data: Data, ext: String, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let sourceType = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
            ?? typeHint.flatMap { UTType($0) ?? UTType(mimeType: $0) }
        var bytes = data
        var ext = "png"
        var converted: (Int, Int)?
        if sourceType == .jpeg {
            ext = "jpg"
        } else if sourceType != .png {
            // The thumbnail path applies the EXIF orientation, so the PNG is upright and needs no tag.
            guard let raw = pixelSize(of: source) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(raw.0, raw.1),
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            bytes = out as Data
            converted = (image.width, image.height)
        }
        guard let (rawW, rawH) = pixelSize(of: source) else { return nil }
        // Report the upright size: a kept file may carry an orientation tag; a converted PNG is already upright.
        let (w, h) = converted ?? (orientation(of: source) >= 5 ? (rawH, rawW) : (rawW, rawH))
        return (bytes, ext, w, h)
    }

    static func orientation(of source: CGImageSource) -> Int {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return props?[kCGImagePropertyOrientation] as? Int ?? 1
    }

    static func pixelSize(of source: CGImageSource) -> (Int, Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    /// File extensions a dropped file is read as an image for.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tif", "tiff", "heic", "heif", "bmp"]
}

/// Makes the copy of an image that is sent to a model.
public enum ImageScaling {
    /// Writes a scaled PNG next to the original and returns the path to send; the original itself when it
    /// already fits and carries no orientation tag (a tagged picture always gets an upright PNG copy). The copy is `<file>.model.png` for the default side and `<file>.model-<side>.png` for any
    /// other, is made once, and is reused.
    public static func modelCopy(of url: URL, longestSide: Int = 1344) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try modelCopySync(of: url, longestSide: longestSide)
        }.value
    }

    /// The size of an image as it is shown (orientation applied), read from its header; nil when it cannot be read.
    public static func displayedPixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let (w, h) = ImageIntake.pixelSize(of: source)
        else { return nil }
        return ImageIntake.orientation(of: source) >= 5 ? (h, w) : (w, h)
    }

    private static func modelCopySync(of url: URL, longestSide: Int) throws -> URL {
        let suffix = longestSide == 1344 ? ".model.png" : ".model-\(longestSide).png"
        let copy = URL(fileURLWithPath: url.path + suffix)
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let (w, h) = ImageIntake.pixelSize(of: source)
        else { throw ImageIntakeError.unreadable }
        let tag = ImageIntake.orientation(of: source)
        let upright = tag >= 5 ? (h, w) : (w, h)
        // A picture that fits and has no orientation tag goes as it is. One with a tag always gets an upright copy: neither
        // engine reads the tag, so the original would reach the model sideways.
        guard max(upright.0, upright.1) > longestSide || tag > 1 else { return url }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(longestSide, max(upright.0, upright.1)),
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageIntakeError.unreadable
        }
        let tmp = copy.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageIntakeError.unreadable
        }
        CGImageDestinationAddImage(dest, scaled, nil)
        guard CGImageDestinationFinalize(dest) else { throw ImageIntakeError.unreadable }
        do {
            try FileManager.default.moveItem(at: tmp, to: copy)
        } catch {
            // A concurrent call for the same file finished first; its copy is identical.
            if !FileManager.default.fileExists(atPath: copy.path) { throw error }
        }
        return copy
    }
}
