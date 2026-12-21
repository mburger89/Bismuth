import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Made-up pictures for the live tests: a short word on a coloured background.
enum TestPictures {
    struct Card { let word: String; let colour: String; let rgb: (CGFloat, CGFloat, CGFloat) }

    static let cards: [Card] = [
        Card(word: "FOX", colour: "red", rgb: (0.8, 0.1, 0.1)),
        Card(word: "LAMP", colour: "green", rgb: (0.1, 0.6, 0.2)),
        Card(word: "BOAT", colour: "blue", rgb: (0.1, 0.2, 0.8)),
        Card(word: "STAR", colour: "yellow", rgb: (0.95, 0.85, 0.1)),
        Card(word: "MOON", colour: "purple", rgb: (0.5, 0.15, 0.6)),
        Card(word: "TREE", colour: "orange", rgb: (0.95, 0.5, 0.05)),
    ]

    @discardableResult
    static func write(_ card: Card, to folder: URL, width: Int = 448, height: Int = 252) throws -> String {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [card.rgb.0, card.rgb.1, card.rgb.2, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let dark = card.colour == "yellow"
        let ink = CGColor(gray: dark ? 0 : 1, alpha: 1)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(height) * 0.4, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: card.word, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, [])
        context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2, y: (CGFloat(height) - bounds.height) / 2)
        CTLineDraw(line, context)
        let url = folder.appendingPathComponent("\(card.word.lowercased()).png")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return url.path
    }
}
