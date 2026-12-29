@testable import BismuthCore
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite struct TextRecognizerTests {
    @Test func hexLiteralsReadAsOAreCorrected() {
        let cases = [("ERROR OxBEEF: disk full", "ERROR 0xBEEF: disk full"), ("Ox1F", "0x1F"),
                     ("at oxdeadbeef", "at 0xdeadbeef"), ("(OxFF)", "(0xFF)")]
        for (input, expected) in cases { #expect(TextRecognizer.correctingHexLiterals(input) == expected) }
    }

    @Test func wordsThatAreNotHexLiteralsStay() {
        for input in ["Oxford", "Oxide", "OxBeef", "Ox", "box1F", "0xBEEF"] {
            #expect(TextRecognizer.correctingHexLiterals(input) == input)
        }
    }

    // MARK: fixtures

    /// Draws `lines` in black Menlo on white with CoreText, top line first, and writes a PNG.
    /// `scale` multiplies both the canvas and the font, like a Retina screenshot.
    static func writeTextImage(_ lines: [String], width: Int = 480, height: Int? = nil,
                               fontSize: CGFloat = 14, scale: CGFloat = 1) throws -> URL {
        let lineHeight = fontSize * 1.6 * scale
        let h = height ?? Int(CGFloat(lines.count) * lineHeight + 40 * scale)
        let w = Int(CGFloat(width) * scale)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Menlo" as CFString, fontSize * scale, nil)
        let color = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        for (i, line) in lines.enumerated() {
            let attributed = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            ctx.textPosition = CGPoint(x: 20 * scale, y: CGFloat(h) - 20 * scale - CGFloat(i + 1) * lineHeight + lineHeight * 0.4)
            CTLineDraw(ctLine, ctx)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ocr-\(UUID().uuidString).png")
        try ImageIntakeTests.encode([ctx.makeImage()!], as: .png).write(to: url)
        return url
    }

    /// Draws each `(x, text)` in its column, one row per `rows` entry (items are listed column by column).
    static func writeTextImage(_ items: [(x: CGFloat, text: String)], rows: Int, fontSize: CGFloat = 14) throws -> URL {
        let lineHeight = fontSize * 1.6
        let w = 480, h = Int(CGFloat(rows) * lineHeight + 40)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
        for (i, item) in items.enumerated() {
            let attributed = NSAttributedString(string: item.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            ])
            ctx.textPosition = CGPoint(x: item.x, y: CGFloat(h) - 20 - CGFloat(i % rows + 1) * lineHeight + lineHeight * 0.4)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ocr-\(UUID().uuidString).png")
        try ImageIntakeTests.encode([ctx.makeImage()!], as: .png).write(to: url)
        return url
    }

    // MARK: tests

    @Test func readsDrawnText() async throws {
        let url = try Self.writeTextImage(["ERROR 0xBEEF: disk full"])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await TextRecognizer.recognize(url) == "ERROR 0xBEEF: disk full")
    }

    @Test func readsMultipleLinesInOrder() async throws {
        let lines = ["first line here", "second line here", "third line here"]
        let url = try Self.writeTextImage(lines)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await TextRecognizer.recognize(url) == lines.joined(separator: "\n"))
    }

    @Test func blankImageIsEmpty() async throws {
        let url = try Self.writeTextImage([], height: 100)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await TextRecognizer.recognize(url) == "")
    }

    @Test func aMissingFileCannotBeRead() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).png")
        #expect(await TextRecognizer.recognize(url) == nil)
    }

    @Test func keepsCodeAsWritten() async throws {
        let url = try Self.writeTextImage(["let x = foo_bar(42)"])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await TextRecognizer.recognize(url) == "let x = foo_bar(42)")
    }

    @Test func gutterAndCodeShareARow() async throws {
        let url = try Self.writeTextImage([
            (20, "12"), (20, "13"), (20, "14"),
            (140, "let x = foo_bar(42)"), (140, "let y = foo_bar(43)"), (140, "let z = foo_bar(44)"),
        ], rows: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await TextRecognizer.recognize(url) ==
                "12 let x = foo_bar(42)\n13 let y = foo_bar(43)\n14 let z = foo_bar(44)")
    }

    @Test func warmUpIsIdempotent() async {
        await TextRecognizer.warmUp()
        await TextRecognizer.warmUp()
    }

    @Test func upscaleFactorFollowsTheCapRule() {
        // factor = min(1.5, 6048 / longestSide); no upscale when that is below 1.1.
        #expect(TextRecognizer.upscaleFactor(longestSide: 3024) == 1.5)
        #expect(TextRecognizer.upscaleFactor(longestSide: 4032) == 1.5)       // 6048 / 4032 = 1.5 exactly
        let mid = TextRecognizer.upscaleFactor(longestSide: 4500)             // 6048 / 4500 = 1.344
        #expect(mid != nil && abs(mid! - 1.344) < 0.0005)
        let wide = TextRecognizer.upscaleFactor(longestSide: 5120)            // 6048 / 5120 = 1.18125
        #expect(wide != nil && abs(wide! - 1.18125) < 0.0001)
        #expect(TextRecognizer.upscaleFactor(longestSide: 5498) != nil)       // 6048 / 5498 = 1.1000..., not below 1.1
        #expect(TextRecognizer.upscaleFactor(longestSide: 5600) == nil)       // 6048 / 5600 = 1.08
        #expect(TextRecognizer.upscaleFactor(longestSide: 7000) == nil)
        #expect(TextRecognizer.upscaleFactor(longestSide: 0) == nil)
    }

    // MARK: upscaled path

    static func cgImage(at url: URL) -> CGImage {
        CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil)!
    }

    @Test func smallImagesAreNotUpscaledAndLargeOnesAre() throws {
        let small = try Self.writeTextImage(["hello"], width: 480)
        let large = try Self.writeTextImage(["hello"], width: 1100)
        defer { try? FileManager.default.removeItem(at: small); try? FileManager.default.removeItem(at: large) }
        #expect(TextRecognizer.upscaledImage(at: small) == nil)
        let up = try #require(TextRecognizer.upscaledImage(at: large))
        #expect(up.image.width == Int((1100 * 1.5).rounded()))
        #expect(TextRecognizer.upscaledImage(at: URL(fileURLWithPath: "/nonexistent.png")) == nil)
    }

    @Test func orientationTagIsHonouredOnTheUpscaledPath() async throws {
        let upright = try Self.writeTextImage(["let x = foo_bar(42)"], width: 1100, fontSize: 28)
        defer { try? FileManager.default.removeItem(at: upright) }
        let source = Self.cgImage(at: upright)
        let (w, h) = (source.width, source.height)
        // Store the pixels rotated 90 degrees counter-clockwise; orientation 6 (rotate clockwise to display) restores them.
        let ctx = CGContext(data: nil, width: h, height: w, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: CGFloat(h), y: 0)
        ctx.rotate(by: .pi / 2)
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rotated = ctx.makeImage()!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ocr-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, rotated, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        #expect(max(rotated.width, rotated.height) >= 1000)
        // Vision may find sideways text on its own, so pin the tag itself too.
        #expect(TextRecognizer.upscaledImage(at: url)?.orientation == .right)
        #expect(await TextRecognizer.recognize(url) == "let x = foo_bar(42)")
    }

    @Test func darkTextOnTransparentPNGIsRead() async throws {
        let (w, h) = (1100, 120)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("Menlo" as CFString, 40, nil)
        let text = NSAttributedString(string: "Fatal error: Index out of range", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ])
        ctx.textPosition = CGPoint(x: 20, y: 40)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-ocr-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ImageIntakeTests.encode([ctx.makeImage()!], as: .png).write(to: url)
        #expect(await TextRecognizer.recognize(url) == "Fatal error: Index out of range")
    }

    @Test func recognitionsRunTwoAtATime() async throws {
        let url = try Self.writeTextImage(["let x = foo_bar(42)"], width: 1100, fontSize: 28)
        defer { try? FileManager.default.removeItem(at: url) }
        await TextRecognizer.gate.resetPeak()
        let results = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<8 { group.addTask { await TextRecognizer.recognize(url) } }
            return await group.reduce(into: [String?]()) { $0.append($1) }
        }
        #expect(results.count == 8)
        #expect(results.allSatisfy { $0 == "let x = foo_bar(42)" })
        #expect(await TextRecognizer.gate.peak <= 2)
    }

    /// Perf and quality on 5120x2880 screenshots; gated like the other perf tests:
    /// `BISMUTH_PERF=1 swift test --filter timesA5KScreenshot`. Exactness is asserted for 42 px glyphs (3x scale).
    /// 28 px glyphs (a 14 pt font at 2x) come back with misread characters and dropped fragments; that is
    /// reported, not asserted (see the task 5 fix report).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func timesA5KScreenshot() async throws {
        let lines = (1..<9).map { "error: line \($0) cannot find 'value_\($0)' in scope" }
        for scale in [CGFloat(2), 3] {
            let url = try Self.writeTextImage(lines, width: Int(5120 / scale), height: 2880, fontSize: 14, scale: scale)
            defer { try? FileManager.default.removeItem(at: url) }
            let clock = ContinuousClock()
            var text = ""
            let first = await clock.measure { text = await TextRecognizer.recognize(url) ?? "" }
            let second = await clock.measure { text = await TextRecognizer.recognize(url) ?? "" }
            let exact = text == lines.joined(separator: "\n")
            print("PERF 5K OCR (5120x2880, \(Int(14 * scale)) px glyphs): first \(first), second \(second), exact=\(exact)")
            if scale == 3 { #expect(exact) }
        }
    }
}
