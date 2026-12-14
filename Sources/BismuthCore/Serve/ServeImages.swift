import Foundation

/// Writes inline `data:` images to a per-request folder. Only data URLs are accepted.
struct ServeImages {
    let root: URL
    private(set) var directory: URL?

    init(root: URL) { self.root = root }

    mutating func write(urlString: String) throws -> String {
        guard urlString.hasPrefix("data:"), let comma = urlString.firstIndex(of: ",") else {
            throw ServeError.imageNotInline()
        }
        let header = urlString[urlString.index(urlString.startIndex, offsetBy: 5)..<comma]
        let parts = header.split(separator: ";").map(String.init)
        guard parts.contains("base64") else { throw ServeError.invalidRequest("Bismuth only takes base64 data: images.") }
        let payload = String(urlString[urlString.index(after: comma)...])
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw ServeError.invalidRequest("An inline image is not valid base64.")
        }
        let mime = (parts.first ?? "").lowercased()
        let ext: String
        switch mime {
        case "image/png": ext = "png"
        case "image/jpeg", "image/jpg": ext = "jpg"
        case "image/gif": ext = "gif"
        case "image/webp": ext = "webp"
        case "image/heic": ext = "heic"
        default: ext = "img"
        }
        let dir = try ensureDirectory()
        let count = (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? 0
        let file = dir.appendingPathComponent("image-\(count + 1).\(ext)")
        do { try data.write(to: file) } catch {
            throw ServeError.engine("Bismuth could not store an inline image.")
        }
        return file.path
    }

    private mutating func ensureDirectory() throws -> URL {
        if let directory { return directory }
        let dir = root.appendingPathComponent("serve-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            throw ServeError.engine("Bismuth could not store an inline image.")
        }
        directory = dir
        return dir
    }

    func discard() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}
