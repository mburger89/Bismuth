import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns an MCP call result into what a chat tool returns.
public enum MCPResultMapping {
    static func cutNote(_ removed: Int) -> String { "[... cut \(removed) characters from the end of the result ...]" }
    public static let imageOmitted = "[image omitted: the model can't see images]"

    /// Text items joined by blank lines; `structured` (pretty-printed) only when there is no text. The first image is
    /// saved through `saveImage` (data, file extension) and handed to the model; further images are only counted. Other
    /// content is named, not shown. The text is cut to `budgetTokens * 4` characters. Without `canSeeImages` nothing is
    /// saved and the text says the image was left out.
    public static func output(_ r: MCPCallResult, budgetTokens: Int, canSeeImages: Bool = true,
                              saveImage: (Data, String) throws -> URL) -> ToolOutput {
        var texts: [String] = []
        var images: [Data] = []
        var imageCount = 0
        var others: [String: Int] = [:]
        var otherOrder: [String] = []
        for item in r.content {
            switch item {
            case .text(let text): texts.append(text)
            case .image(let data, _):
                imageCount += 1
                if images.isEmpty { images = [data] }
            case .other(let raw):
                let type = otherType(raw)
                if others[type] == nil { otherOrder.append(type) }
                others[type, default: 0] += 1
            }
        }
        if texts.isEmpty, let structured = r.structured { texts.append(pretty(structured)) }
        var notes: [String] = []
        var imageURL: URL?
        if let first = images.first {
            if !canSeeImages {
                notes.append(imageOmitted)
            } else if let ready = engineReadyImage(first) {
                if let saved = try? saveImage(ready.data, ready.ext) { imageURL = saved } else { notes.append("[image couldn't be saved]") }
            } else {
                notes.append(unsupportedImage)
            }
        }
        if imageCount > 1 { notes.append("[\(imageCount - 1) more image\(imageCount == 2 ? "" : "s")]") }
        // At most five named types; the rest are counted together, so the notes stay short whatever the server sends.
        var rest = 0
        for (index, type) in otherOrder.enumerated() {
            let n = others[type] ?? 0
            if index < maxNamedTypes { notes.append("[\(n) \(type) item\(n == 1 ? "" : "s") omitted]") } else { rest += n }
        }
        if rest > 0 { notes.append("[\(rest) other item\(rest == 1 ? "" : "s") omitted]") }
        let noteText = notes.joined(separator: "\n\n")
        // The notes count against the budget; the cut note is the small fixed allowance on top.
        let limit = max(0, max(0, budgetTokens) * 4 - (noteText.isEmpty ? 0 : noteText.count + 2))
        var text = texts.joined(separator: "\n\n")
        if text.utf8.count > limit {
            let total = text.count
            if total > limit { text = String(text.prefix(limit)) + "\n" + cutNote(total - limit) }
        }
        text = [text, noteText].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return ToolOutput(text: text, isError: r.isError, imageForModel: imageURL)
    }

    static let maxNamedTypes = 5
    public static let unsupportedImage = "[image omitted: not a supported image]"

    /// The image as the engine can read it (its decoder knows only PNG, JPEG and GIF): those pass through unchanged,
    /// WebP and HEIC are re-encoded as PNG. nil when it is not a supported image or the conversion fails.
    static func engineReadyImage(_ data: Data) -> (data: Data, ext: String)? {
        guard let ext = imageExtension(data) else { return nil }
        guard ext == "webp" || ext == "heic" else { return (data, ext) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data, "png")
    }

    /// The file extension for raster data ImageIO reads as PNG, JPEG, GIF, WebP or HEIC; nil for anything else.
    static func imageExtension(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil, let type = CGImageSourceGetType(source) as String? else {
            return nil
        }
        switch type {
        case "public.png": return "png"
        case "public.jpeg": return "jpg"
        case "com.compuserve.gif": return "gif"
        case "org.webmproject.webp": return "webp"
        case "public.heic": return "heic"
        default: return nil
        }
    }

    /// The `type` of an `.other` item's JSON, cleaned to `[A-Za-z0-9_-]` and 40 characters; `other` without one.
    private static func otherType(_ raw: String) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              let type = object["type"] as? String else { return "other" }
        let cleaned = String(type.unicodeScalars.prefix(40).map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-") ? Character(scalar) : "_"
        })
        return cleaned.isEmpty ? "other" : cleaned
    }

    private static func pretty(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
