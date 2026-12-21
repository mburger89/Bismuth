// make-frames.swift <dir>: draws frame-1.png ... frame-6.png (1024 x 768) and writes script.txt into <dir>.
// Each frame's caption says what the picture really shows. The script is what each frame should show; frames 2 and 5
// differ from it (frame 2: the ball is purple, the script says green; frame 5: evening light, the script says morning).
// Run: swift make-frames.swift <dir>
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Place { case leftOf, rightOf, onTopOf }
enum Light { case morning, evening }

struct Scene {
    let ball: String
    let box: String
    let place: Place
    let light: Light
    let scriptBall: String   // what the script says (differs from `ball` only where the frame is wrong)
    let scriptLight: Light
    var caption: String { "\(article(ball)) \(ball) ball \(placeText(place)) \(article(box)) \(box) box, \(light)" }
    var script: String { "\(article(scriptBall)) \(scriptBall) ball \(placeText(place)) \(article(box)) \(box) box, \(scriptLight)" }
}

func article(_ word: String) -> String { "aeiou".contains(word.first!) ? "an" : "a" }
func placeText(_ p: Place) -> String {
    switch p { case .leftOf: "left of"; case .rightOf: "right of"; case .onTopOf: "on top of" }
}

let colors: [String: CGColor] = [
    "red": CGColor(red: 0.90, green: 0.10, blue: 0.10, alpha: 1),
    "blue": CGColor(red: 0.10, green: 0.25, blue: 0.95, alpha: 1),
    "green": CGColor(red: 0.10, green: 0.70, blue: 0.20, alpha: 1),
    "yellow": CGColor(red: 0.98, green: 0.88, blue: 0.10, alpha: 1),
    "purple": CGColor(red: 0.60, green: 0.15, blue: 0.80, alpha: 1),
    "orange": CGColor(red: 1.00, green: 0.55, blue: 0.05, alpha: 1),
]

let scenes: [Scene] = [
    Scene(ball: "red", box: "blue", place: .leftOf, light: .morning, scriptBall: "red", scriptLight: .morning),
    Scene(ball: "purple", box: "yellow", place: .onTopOf, light: .morning, scriptBall: "green", scriptLight: .morning),
    Scene(ball: "blue", box: "red", place: .rightOf, light: .morning, scriptBall: "blue", scriptLight: .morning),
    Scene(ball: "yellow", box: "purple", place: .onTopOf, light: .evening, scriptBall: "yellow", scriptLight: .evening),
    Scene(ball: "orange", box: "green", place: .leftOf, light: .evening, scriptBall: "orange", scriptLight: .morning),
    Scene(ball: "blue", box: "red", place: .onTopOf, light: .evening, scriptBall: "blue", scriptLight: .evening),
]

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift make-frames.swift <dir>\n".utf8))
    exit(2)
}
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

let width = 1024, height = 768
let captionBand: CGFloat = 90      // white strip at the bottom with the caption
let groundTop: CGFloat = 270       // CoreGraphics y runs upward: the ground is the strip from the band up to here
let size: CGFloat = 200            // ball diameter and box side
let space = CGColorSpaceCreateDeviceRGB()

func gradient(_ ctx: CGContext, top: [CGFloat], bottom: [CGFloat]) {
    let g = CGGradient(colorSpace: space, colorComponents: top + bottom, locations: [0, 1], count: 2)!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: groundTop), options: [])
}

func drawSun(_ ctx: CGContext) {
    let c = CGPoint(x: 900, y: 660)
    ctx.setStrokeColor(CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)); ctx.setLineWidth(8)
    for i in 0..<12 {
        let a = CGFloat(i) * .pi / 6
        ctx.move(to: CGPoint(x: c.x + cos(a) * 62, y: c.y + sin(a) * 62))
        ctx.addLine(to: CGPoint(x: c.x + cos(a) * 88, y: c.y + sin(a) * 88))
    }
    ctx.strokePath()
    ctx.setFillColor(CGColor(red: 1, green: 0.88, blue: 0.3, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: c.x - 48, y: c.y - 48, width: 96, height: 96))
}

func drawMoonAndStars(_ ctx: CGContext) {
    ctx.saveGState()   // a crescent: the moon disc with a second disc cut out of it
    ctx.addRect(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
    ctx.addEllipse(in: CGRect(x: 880, y: 630, width: 90, height: 90))
    ctx.clip(using: .evenOdd)
    ctx.setFillColor(CGColor(gray: 0.95, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 850, y: 610, width: 100, height: 100))
    ctx.restoreGState()
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    for p in [(120, 690), (260, 620), (400, 710), (740, 650), (700, 710), (80, 560), (880, 520), (130, 470), (330, 720)] {
        ctx.fillEllipse(in: CGRect(x: p.0, y: p.1, width: 8, height: 8))
    }
}

func positions(_ s: Scene) -> (ball: CGPoint, box: CGPoint) {   // centres
    switch s.place {
    case .leftOf: return (CGPoint(x: 270, y: groundTop + size / 2), CGPoint(x: 750, y: groundTop + size / 2))
    case .rightOf: return (CGPoint(x: 750, y: groundTop + size / 2), CGPoint(x: 270, y: groundTop + size / 2))
    case .onTopOf: return (CGPoint(x: 512, y: groundTop + size + size / 2), CGPoint(x: 512, y: groundTop + size / 2))
    }
}

func draw(_ s: Scene, index: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    switch s.light {
    case .morning:
        gradient(ctx, top: [0.55, 0.78, 1.0, 1], bottom: [0.90, 0.95, 1.0, 1])
        ctx.setFillColor(CGColor(red: 0.62, green: 0.82, blue: 0.55, alpha: 1))
    case .evening:
        gradient(ctx, top: [0.12, 0.08, 0.28, 1], bottom: [0.95, 0.45, 0.25, 1])
        ctx.setFillColor(CGColor(red: 0.10, green: 0.09, blue: 0.16, alpha: 1))
    }
    ctx.fill(CGRect(x: 0, y: captionBand, width: CGFloat(width), height: groundTop - captionBand))
    if s.light == .morning { drawSun(ctx) } else { drawMoonAndStars(ctx) }
    let p = positions(s)
    ctx.setFillColor(colors[s.box]!)
    ctx.fill(CGRect(x: p.box.x - size / 2, y: p.box.y - size / 2, width: size, height: size))
    ctx.setFillColor(colors[s.ball]!)
    ctx.fillEllipse(in: CGRect(x: p.ball.x - size / 2, y: p.ball.y - size / 2, width: size, height: size))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: captionBand))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 34, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Frame \(index): \(s.caption)", attributes: attrs))
    ctx.textPosition = CGPoint(x: 30, y: 32)
    CTLineDraw(line, ctx)
    return ctx.makeImage()!
}

for (i, s) in scenes.enumerated() {
    let url = dir.appendingPathComponent("frame-\(i + 1).png")
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(1) }
    CGImageDestinationAddImage(dest, draw(s, index: i + 1), nil)
    guard CGImageDestinationFinalize(dest) else { exit(1) }
}
let script = "Shot list. Each frame should show:\n"
    + scenes.enumerated().map { "Frame \($0.offset + 1): \($0.element.script)" }.joined(separator: "\n") + "\n"
try script.write(to: dir.appendingPathComponent("script.txt"), atomically: true, encoding: .utf8)
