import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Vision

/// Reads the text in an image with the Vision framework. This is what a text-only model gets instead of the
/// image, and what a model that can see gets alongside it, so code and error text are kept exactly as drawn.
public enum TextRecognizer {
    /// The recognised lines joined top to bottom with `\n`, empty when there is no text; nil when the picture
    /// couldn't be read.
    public static func recognize(_ url: URL) async -> String? {
        // At most two recognitions at once: each holds an upscaled bitmap of up to ~110 MB.
        guard await gate.acquire() else { return nil }
        // Vision's `perform` blocks until the request is done; keep it off the caller's actor.
        let text = await Task.detached(priority: .userInitiated) { () -> String? in
            let handler = upscaledImage(at: url).map { VNImageRequestHandler(cgImage: $0.image, orientation: $0.orientation, options: [:]) }
                ?? VNImageRequestHandler(url: url, options: [:])
            guard let observations = perform(handler) else { return nil }
            return join(observations)
        }.value
        await gate.release()
        return text
    }

    static let maxConcurrent = 2
    static let gate = Gate(limit: maxConcurrent)

    /// A FIFO counting gate. `acquire` returns false (without holding a slot) when the caller was cancelled
    /// while waiting. `peak` is the most slots ever held at once, for tests.
    actor Gate {
        private let limit: Int
        private(set) var held = 0
        private(set) var peak = 0
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

        init(limit: Int) { self.limit = limit }

        func resetPeak() { peak = held }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            if held < limit { take(); return true }
            let id = UUID()
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    waiters.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
            return granted
        }

        func release() {
            held -= 1
            if !waiters.isEmpty {
                take()
                waiters.removeFirst().continuation.resume(returning: true)
            }
        }

        private func take() {
            held += 1
            peak = max(peak, held)
        }

        private func cancelWaiter(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            waiters.remove(at: index).continuation.resume(returning: false)
        }
    }

    /// Loads Vision's text models by running a tiny request, so the first real image does not pay for it.
    /// Safe to call from anywhere, any number of times: only the first call does work, later calls wait for it.
    public static func warmUp() async {
        await warmUpTask.value
    }

    private static let warmUpTask = Task.detached(priority: .utility) {
        guard let image = warmUpImage() else { return }
        _ = perform(VNImageRequestHandler(cgImage: image, options: [:]))
    }

    private static func warmUpImage() -> CGImage? {
        let size = 96
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let font = CTFontCreateWithName("Menlo" as CFString, 24, nil)
        let text = NSAttributedString(string: "Aa 12", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ])
        ctx.textPosition = CGPoint(x: 6, y: 36)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        return ctx.makeImage()
    }

    /// Vision reads small glyphs more exactly when the image is larger: 1.5x, but never past 6048 px on the
    /// longest side, and not at all when that would be under 1.1x.
    static func upscaleFactor(longestSide: CGFloat) -> CGFloat? {
        guard longestSide > 0 else { return nil }
        let factor = min(1.5, 6048 / longestSide)
        return factor < 1.1 ? nil : factor
    }

    /// Images this small are not screenshots; upscaling a 480 px strip made Vision split `foo_bar(42)` into
    /// `foo_bar (42)`, and the measured gain was on 3024 px screenshots.
    private static let smallestUpscaledSide = 1000

    /// The image at `url` scaled up per `upscaleFactor`, or nil when no upscale applies or anything fails
    /// (the caller then reads the file as is).
    static func upscaledImage(at url: URL) -> (image: CGImage, orientation: CGImagePropertyOrientation)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              max(image.width, image.height) >= smallestUpscaledSide,
              let factor = upscaleFactor(longestSide: CGFloat(max(image.width, image.height))) else { return nil }
        let width = Int((CGFloat(image.width) * factor).rounded())
        let height = Int((CGFloat(image.height) * factor).rounded())
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Transparent regions would otherwise come out black; text is read on white.
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else { return nil }
        // The pixels are as stored; the file's orientation tag still applies to them.
        let orientation = CGImagePropertyOrientation(rawValue: UInt32(ImageIntake.orientation(of: source))) ?? .up
        return (scaled, orientation)
    }

    private static func perform(_ handler: VNImageRequestHandler) -> [VNRecognizedTextObservation]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        return request.results ?? []
    }

    /// Reading order: rows top to bottom, fragments within a row left to right, joined by one space. Two
    /// observations share a row when they overlap vertically by more than half of the smaller one's height
    /// (a line-number gutter beside code, code beside a trailing comment).
    static func join(_ observations: [VNRecognizedTextObservation]) -> String {
        let found = observations.compactMap { observation -> (text: String, box: CGRect)? in
            guard let top = observation.topCandidates(1).first, !top.string.isEmpty else { return nil }
            return (top.string, observation.boundingBox)
        }
        // Bounding boxes have their origin at the bottom left: higher maxY is higher on the page.
        var rows: [(anchor: CGRect, members: [(text: String, box: CGRect)])] = []
        for item in found.sorted(by: { $0.box.maxY > $1.box.maxY }) {
            if let index = rows.firstIndex(where: { sameRow($0.anchor, item.box) }) {
                rows[index].members.append(item)
            } else {
                rows.append((item.box, [item]))
            }
        }
        return rows
            .map { correctingHexLiterals($0.members.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ")) }
            .joined(separator: "\n")
    }

    private static let hexLiteral = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])[Oo]x([0-9A-Fa-f]{2,})(?![A-Za-z0-9_])"#)

    /// Vision reads the zero in `0x1F` as the letter O. A word that starts with `O` or `o`, then `x`, then two or more hex
    /// digits is a hex literal when those digits include a number or are all one case: `OxBEEF` becomes `0xBEEF`, while
    /// `Oxford`, `OxBeef` and `box1F` stay as read.
    static func correctingHexLiterals(_ line: String) -> String {
        var result = line
        let whole = NSRange(line.startIndex..., in: line)
        for match in (hexLiteral?.matches(in: line, range: whole) ?? []).reversed() {
            guard let digits = Range(match.range(at: 1), in: line), let start = Range(match.range, in: line) else { continue }
            let hex = line[digits]
            let hasNumber = hex.contains { $0.isNumber }
            let oneCase = hex == hex.uppercased() || hex == hex.lowercased()
            guard hasNumber || oneCase else { continue }
            let zero = result.index(result.startIndex, offsetBy: line.distance(from: line.startIndex, to: start.lowerBound))
            result.replaceSubrange(zero...zero, with: "0")
        }
        return result
    }

    private static func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap > 0.5 * min(a.height, b.height)
    }
}
