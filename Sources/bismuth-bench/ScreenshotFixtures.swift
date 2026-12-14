import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// Generated screenshots for the image benchmarks. Nothing here is checked in as pixels: the images are drawn at run time.
/// A fixed-seed generator so a generated screenshot is the same every run.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum ScreenshotFixtures {
    /// A dense editor-like screenshot drawn with CoreGraphics: dark panes, a gutter, Menlo text in several colours.
    /// `pixelSize` 5120x2880 is a 5K display's native size.
    static func codeScreenshot(width: Int, height: Int, fontPixels: CGFloat) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Sidebar and toolbar.
        ctx.setFillColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width) * 0.14, height: CGFloat(height)))
        ctx.setFillColor(red: 0.2, green: 0.2, blue: 0.23, alpha: 1)
        ctx.fill(CGRect(x: 0, y: CGFloat(height) - fontPixels * 3, width: CGFloat(width), height: fontPixels * 3))
        let font = CTFontCreateWithName("Menlo" as CFString, fontPixels, nil)
        let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.85, 0.85, 0.88), (0.99, 0.37, 0.53), (0.42, 0.75, 0.98), (0.55, 0.86, 0.5), (0.98, 0.78, 0.4)]
        let words = ["func", "let", "var", "return", "guard", "await", "struct", "ChatSession", "composer", "attachments", "recognizedText",
                     "ImageIntake.ingest", "TextRecognizer", "store", "chatID", "pending", "thumbnails", "Task.detached", "{", "}", "(", ")", "->",
                     "Int", "String", "UUID", "nil", "true", "//", "self", "private", "static"]
        var rng = SplitMix64(seed: 42)
        let lineHeight = fontPixels * 1.45
        let columns = 3
        let columnWidth = CGFloat(width) * 0.86 / CGFloat(columns)
        func draw(_ text: String, color: (CGFloat, CGFloat, CGFloat), x: CGFloat, y: CGFloat) {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(red: color.0, green: color.1, blue: color.2, alpha: 1),
            ]
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), ctx)
        }
        for column in 0..<columns {
            let x0 = CGFloat(width) * 0.14 + 20 + CGFloat(column) * columnWidth
            var y = CGFloat(height) - fontPixels * 4.5
            var number = 100 + column * 70
            while y > fontPixels {
                draw(String(format: "%4d", number), color: (0.45, 0.45, 0.5), x: x0, y: y)
                var line = String(repeating: " ", count: Int.random(in: 0...3, using: &rng) * 4)
                for _ in 0..<Int.random(in: 2...7, using: &rng) { line += (words.randomElement(using: &rng) ?? "") + " " }
                draw(line, color: palette[Int.random(in: 0..<palette.count, using: &rng)], x: x0 + fontPixels * 4, y: y)
                y -= lineHeight
                number += 1
            }
        }
        return ctx.makeImage()
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw BenchRunError("cannot create \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw BenchRunError("cannot write \(url.path)") }
    }

    // MARK: HTML replicas of debugging screens

    struct Replica {
        var name: String
        var html: String
        /// Lines the recogniser must reproduce exactly (as whole text, inside whatever row they sit in).
        var expected: [String]
    }

    /// Window size in points; rendered at 2x.
    static let windowPoints = (width: 1512, height: 982)

    @MainActor
    static func render(html: String, to url: URL) async throws -> (pixelWidth: Int, pixelHeight: Int) {
        let size = NSSize(width: windowPoints.width, height: windowPoints.height)
        let web = WKWebView(frame: NSRect(origin: .zero, size: size))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let loader = NavigationWaiter()
        web.navigationDelegate = loader
        web.loadHTMLString(html, baseURL: nil)
        await loader.wait()
        try await Task.sleep(for: .milliseconds(400))
        let config = WKSnapshotConfiguration()
        config.rect = NSRect(origin: .zero, size: size)
        config.snapshotWidth = NSNumber(value: Double(windowPoints.width) * 2)
        let image: NSImage = try await withCheckedThrowingContinuation { continuation in
            web.takeSnapshot(with: config) { image, error in
                if let image { continuation.resume(returning: image) } else {
                    continuation.resume(throwing: error ?? BenchRunError("snapshot failed"))
                }
            }
        }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw BenchRunError("snapshot has no bitmap") }
        // Normalise to exactly 2x the window in pixels whatever the screen's backing scale was.
        let target = (w: windowPoints.width * 2, h: windowPoints.height * 2)
        if cg.width == target.w, cg.height == target.h {
            try writePNG(cg, to: url)
        } else {
            guard let ctx = CGContext(data: nil, width: target.w, height: target.h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw BenchRunError("no context") }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: target.w, height: target.h))
            guard let scaled = ctx.makeImage() else { throw BenchRunError("no scaled image") }
            try writePNG(scaled, to: url)
        }
        return (target.w, target.h)
    }

    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var done = false
        func wait() async {
            if done { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) { finish() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) { finish() }
        private func finish() { done = true; continuation?.resume(); continuation = nil }
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // Shared bits of CSS.
    static let baseCSS = """
    * { box-sizing: border-box; margin: 0; padding: 0; }
    html, body { width: 1512px; height: 982px; overflow: hidden; }
    body { font-family: -apple-system, 'SF Pro Text', Helvetica, sans-serif; font-size: 12px; }
    .mono { font-family: 'SF Mono', Menlo, monospace; }
    .row { white-space: pre; }
    .dots { display: inline-block; width: 12px; height: 12px; border-radius: 6px; margin-right: 8px; }
    """

    static func replicas() -> [Replica] { [xcode(), stackTrace(), terminal(), devTools()] }

    // MARK: Xcode, light

    static func xcode() -> Replica {
        let e1 = "/Users/dev/Developer/Bismuth/Sources/BismuthKit/Chat/ComposerModel.swift:158:23: error: cannot convert value of type 'String' to expected argument type 'Int'"
        let e2 = "/Users/dev/Developer/Bismuth/Sources/BismuthKit/App/AppModel.swift:612:9: error: missing return in instance method expected to return 'Bool'"
        let e3 = "/Users/dev/Developer/Bismuth/Sources/BismuthKit/App/ChatSession.swift:131:28: error: value of type 'ChatSession' has no member 'composerr'"
        let banner = "Cannot convert value of type 'String' to expected argument type 'Int'"
        let code: [String] = [
            "    /// Adds pasted or dropped image bytes as a chip; a refused image shows its error instead.",
            "    func attach(data: Data, typeHint: String?, name: String?) {",
            "        guard let target = reserve() else { return }",
            "        pending += 1",
            "        Task { [weak self] in await self?.ingest(target, read: { data }, typeHint: typeHint, name: name) }",
            "    }",
            "",
            "    /// Adds image files (a drop or the file picker); other files are ignored.",
            "    func attach(files: [URL]) {",
            "        for url in files where url.isFileURL && ImageIntake.imageExtensions.contains(url.pathExtension.lowercased()) {",
            "            guard let target = reserve() else { return }",
            "            pending += 1",
            "            let file = url.resolvingSymlinksInPath()",
            "            let limit: Int = attachment.name",
            "            Task { [weak self] in",
            "                await self?.ingest(target, read: { Self.read(file) }, typeHint: file.pathExtension, name: file.lastPathComponent)",
            "            }",
            "        }",
            "    }",
            "",
            "    private func ingest(_ target: AttachmentTarget, read: @escaping @Sendable () async -> Data?, typeHint: String?,",
            "                        name: String?) async {",
            "        let result: Result<ImageAttachment, ImageIntakeError>",
            "        if let data = await read() {",
            "            do throws(ImageIntakeError) {",
            "                result = .success(try await ImageIntake.ingest(data, typeHint: typeHint, name: name, chatID: target.chatID,",
            "                                                              store: target.store))",
            "            } catch { result = .failure(error) }",
            "        } else {",
            "            result = .failure(.unreadable)",
            "        }",
            "        pending -= 1",
            "        switch result {",
            "        case .failure(let failure): showError(failure.userMessage)",
            "        case .success(let attachment):",
            "            attachments.append(attachment)",
            "            if !noticeShown, let notice = host?.imageNotice() {",
            "                noticeShown = true",
            "                imageNotice = notice",
            "            }",
            "            let url = target.store.url(chatID: target.chatID, file: attachment.file)",
            "            recognize(attachment.id, url)",
            "            Task { [weak self] in",
            "                let bitmap = await Task.detached(priority: .utility) { SnapshotThumbnails.decode(url, maxPixels: 96) }.value",
            "                if let bitmap, self?.attachments.contains(where: { $0.id == attachment.id }) == true {",
            "                    self?.thumbnails[attachment.id] = bitmap",
            "                }",
            "            }",
            "        }",
            "    }",
            "",
            "    /// Reads the text in a stored image (off the main actor) and keeps it on the attachment, if it is still there.",
            "    private func recognize(_ id: UUID, _ url: URL) {",
            "        recognizing += 1",
            "        Task { [weak self, recognizer] in",
            "            let text = await recognizer(url)",
            "            guard let self else { return }",
            "            self.recognizing -= 1",
            "        }",
            "    }",
        ]
        var codeRows = ""
        for (i, line) in code.enumerated() {
            let n = 146 + i
            let bad = line.contains("let limit: Int = attachment.name")
            codeRows += "<div class='row ln\(bad ? " bad" : "")'><span class='num'>\(n)</span>\(highlightSwift(line))</div>"
            if bad {
                codeRows += "<div class='banner'><span class='x'>&#x2297;</span> \(esc(banner))</div>"
            }
        }
        let logLines: [String] = [
            "Build target BismuthCore of project Bismuth with configuration Debug",
            "CompileSwift normal arm64 /Users/dev/Developer/Bismuth/Sources/BismuthCore/Images/ImageIntake.swift (in target 'BismuthCore' from project 'Bismuth')",
            "    cd /Users/dev/Developer/Bismuth",
            "    /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend -frontend -c ImageIntake.swift",
            "CompileSwift normal arm64 /Users/dev/Developer/Bismuth/Sources/BismuthKit/Chat/ComposerModel.swift (in target 'BismuthKit' from project 'Bismuth')",
            e1,
            "            let limit: Int = attachment.name",
            "                             ^~~~~~~~~~~~~~~",
            e2,
            "    }",
            "    ^",
            e3,
            "        session.composerr.attach(data: data, typeHint: nil, name: nil)",
            "        ~~~~~~~ ^~~~~~~~",
            "SwiftEmitModule normal arm64 Emitting module for BismuthKit (in target 'BismuthKit' from project 'Bismuth')",
            "warning: variable 'recognizing' was never mutated; consider changing to 'let' constant",
            "** BUILD FAILED **",
            "",
            "The following build commands failed:",
            "    CompileSwift normal arm64 /Users/dev/Developer/Bismuth/Sources/BismuthKit/Chat/ComposerModel.swift (in target 'BismuthKit' from project 'Bismuth')",
            "(1 failure)",
        ]
        var logHTML = ""
        for line in logLines {
            let cls = line.contains("error:") || line == "** BUILD FAILED **" ? "err" : (line.contains("warning:") ? "warn" : "")
            logHTML += "<div class='row \(cls)'>\(esc(line))</div>"
        }
        var nav = ""
        let files = ["Bismuth", "Package.swift", "Sources", "BismuthCore", "Chat", "Engine", "Images", "ImageIntake.swift", "TextRecognizer.swift",
                     "BismuthKit", "App", "AppModel.swift", "ChatSession.swift", "Chat", "ComposerModel.swift", "ComposerView.swift",
                     "ImageThumbnails.swift", "Tests", "BismuthCoreTests", "BismuthKitTests", "scripts", "README.md"]
        for (i, f) in files.enumerated() { nav += "<div class='navrow' style='padding-left:\(10 + (i % 4) * 12)px'>\(i % 3 == 0 ? "&#9662; &#128193;" : "&#9643;") \(esc(f))</div>" }
        let issues = [
            ("Bismuth", "3 issues", ""),
            ("ComposerModel.swift", "1", ""),
            ("&#x2297; " + esc(banner), "", "err"),
            ("AppModel.swift", "1", ""),
            ("&#x2297; Missing return in instance method expected to return 'Bool'", "", "err"),
            ("ChatSession.swift", "1", ""),
            ("&#x2297; Value of type 'ChatSession' has no member 'composerr'", "", "err"),
        ]
        var issueHTML = ""
        for (t, c, k) in issues { issueHTML += "<div class='navrow \(k)'>\(t) <span class='count'>\(c)</span></div>" }
        let html = """
        <!doctype html><html><head><meta charset='utf-8'><style>\(baseCSS)
        body { background: #ececec; color: #1d1d1f; }
        .toolbar { height: 52px; background: linear-gradient(#f3f3f3,#e4e4e4); border-bottom: 1px solid #c8c8c8; display: flex; align-items: center; padding: 0 14px; gap: 14px; }
        .toolbar .pill { background: #fff; border: 1px solid #cfcfcf; border-radius: 6px; padding: 5px 12px; font-size: 12px; }
        .toolbar .status { margin-left: auto; margin-right: auto; background: #fff; border: 1px solid #cfcfcf; border-radius: 6px; padding: 6px 18px; width: 520px; text-align: center; }
        .main { display: flex; height: calc(982px - 52px); }
        .nav { width: 300px; background: #f6f6f6; border-right: 1px solid #d0d0d0; padding: 6px 0; overflow: hidden; }
        .nav h4 { font-size: 11px; color: #777; padding: 6px 10px; text-transform: uppercase; }
        .navrow { padding: 3px 10px; font-size: 12px; white-space: nowrap; overflow: hidden; }
        .navrow.err { color: #b3261e; }
        .count { color: #888; margin-left: 6px; }
        .ed { flex: 1; display: flex; flex-direction: column; background: #fff; }
        .tabs { height: 28px; background: #f0f0f0; border-bottom: 1px solid #d6d6d6; display: flex; }
        .tabs div { padding: 6px 16px; border-right: 1px solid #d6d6d6; font-size: 12px; }
        .tabs .on { background: #fff; }
        .crumb { height: 24px; padding: 4px 12px; color: #666; font-size: 11px; border-bottom: 1px solid #eee; }
        .code { font-family: 'SF Mono', Menlo, monospace; font-size: 12px; line-height: 17px; padding: 4px 0; height: 560px; overflow: hidden; }
        .ln { padding-left: 6px; }
        .ln .num { display: inline-block; width: 40px; color: #9a9a9a; text-align: right; margin-right: 14px; }
        .ln.bad { background: #fdeaea; }
        .banner { background: #d9534f; color: #fff; font-family: -apple-system, sans-serif; font-size: 12px; padding: 3px 8px 3px 66px; line-height: 17px; }
        .banner .x { margin-right: 6px; }
        .kw { color: #ad3da4; } .ty { color: #3e8087; } .str { color: #d12f1b; } .cm { color: #5d6c79; }
        .log { height: 300px; background: #fff; border-top: 1px solid #c8c8c8; padding: 6px 12px; font-family: 'SF Mono', Menlo, monospace; font-size: 11px; line-height: 15px; overflow: hidden; }
        .log .err { color: #c1272d; font-weight: 600; } .log .warn { color: #8a6d00; }
        .insp { width: 220px; background: #f6f6f6; border-left: 1px solid #d0d0d0; padding: 10px; font-size: 11px; color: #555; }
        .insp p { margin: 5px 0; }
        </style></head><body>
        <div class='toolbar'><span><span class='dots' style='background:#ff5f57'></span><span class='dots' style='background:#febc2e'></span><span class='dots' style='background:#28c840'></span></span>
          <span>&#9654; &#9632;</span><span class='pill'>Bismuth &#8250; My Mac</span>
          <span class='status'>Bismuth | Build Failed | Today at 2:41 PM &nbsp; &#x2297; 3 &nbsp; &#9888; 1</span></div>
        <div class='main'>
          <div class='nav'><h4>Issue Navigator</h4>\(issueHTML)<h4>Project Navigator</h4>\(nav)</div>
          <div class='ed'>
            <div class='tabs'><div class='on'>ComposerModel.swift</div><div>AppModel.swift</div><div>ChatSession.swift</div></div>
            <div class='crumb'>Bismuth &#8250; Sources &#8250; BismuthKit &#8250; Chat &#8250; ComposerModel.swift &#8250; ingest(_:read:typeHint:name:)</div>
            <div class='code'>\(codeRows)</div>
            <div class='log'>\(logHTML)</div>
          </div>
          <div class='insp'><p><b>File Inspector</b></p><p>Identity and Type</p><p>Name: ComposerModel.swift</p><p>Type: Swift Source</p><p>Location: Relative to Group</p><p>Target Membership</p><p>&#9745; BismuthKit</p></div>
        </div></body></html>
        """
        return Replica(name: "xcode-build-error", html: html, expected: [e1, e2, e3, banner, "** BUILD FAILED **"])
    }

    static func highlightSwift(_ line: String) -> String {
        var s = esc(line)
        if let r = s.range(of: "///") { return String(s[..<r.lowerBound]) + "<span class='cm'>" + String(s[r.lowerBound...]) + "</span>" }
        for kw in ["private", "func", "guard", "let", "else", "return", "await", "switch", "case", "if", "for", "where", "while", "self", "do", "catch", "try", "nil", "in"] {
            s = s.replacingOccurrences(of: "\\b\(kw)\\b", with: "<span class='kw'>\(kw)</span>", options: .regularExpression)
        }
        return s
    }

    // MARK: Python and Swift stack traces, dark editor

    static func stackTrace() -> Replica {
        let py: [String] = [
            "Traceback (most recent call last):",
            "  File \"/Users/dev/projects/api/server.py\", line 142, in handle_request",
            "    session = self.sessions[payload[\"session_id\"]]",
            "KeyError: 'session_id'",
            "",
            "During handling of the above exception, another exception occurred:",
            "",
            "Traceback (most recent call last):",
            "  File \"/Users/dev/projects/api/server.py\", line 77, in dispatch",
            "    response = handler(request)",
            "  File \"/Users/dev/projects/api/server.py\", line 150, in handle_request",
            "    limit = int(request.args.get(\"limit\", \"abc\"))",
            "ValueError: invalid literal for int() with base 10: 'abc'",
        ]
        let swift: [String] = [
            "Fatal error: Index out of range: file Swift/ContiguousArrayBuffer.swift, line 691",
            "Thread 1 Crashed:: Dispatch queue: com.apple.main-thread",
            "0   libswiftCore.dylib             0x000000019a3c8f28 _assertionFailure(_:_:file:line:flags:) + 428",
            "1   Bismuth                        0x0000000102a4b2c8 ChatLog.wireMessages(systemPrompt:images:) + 1432",
            "2   Bismuth                        0x0000000102a2d9e4 ChatSession.startReply() + 612",
            "3   Bismuth                        0x0000000102a2a0f0 ComposerModel.dispatch() + 388",
            "4   libdispatch.dylib              0x000000019a1e0a84 _dispatch_call_block_and_release + 32",
            "5   CoreFoundation                 0x000000019a4f2b10 __CFRUNLOOP_IS_CALLING_OUT_TO_A_BLOCK__ + 28",
        ]
        let codeLines = [
            "import json, logging", "from flask import Flask, request, jsonify", "", "log = logging.getLogger(__name__)", "", "class Server:",
            "    def __init__(self, sessions):", "        self.sessions = sessions", "", "    def dispatch(self, request):", "        handler = self.routes[request.path]",
            "        response = handler(request)", "        return jsonify(response)", "", "    def handle_request(self, request):",
            "        payload = request.get_json()", "        session = self.sessions[payload[\"session_id\"]]", "        limit = int(request.args.get(\"limit\", \"abc\"))",
            "        items = session.items[:limit]", "        return {\"items\": items, \"count\": len(items)}", "", "    def close(self, session_id):",
            "        self.sessions.pop(session_id, None)", "", "def make_app():", "    app = Flask(__name__)", "    server = Server({})", "    app.add_url_rule('/items', view_func=server.handle_request)",
            "    return app", "", "if __name__ == '__main__':", "    make_app().run(port=8080, debug=True)",
        ]
        var codeHTML = ""
        for (i, l) in codeLines.enumerated() {
            let hot = i == 16
            codeHTML += "<div class='row ln\(hot ? " hot" : "")'><span class='num'>\(137 + i)</span>\(highlightPy(l))</div>"
        }
        var termHTML = ""
        for l in py { termHTML += "<div class='row \(l.hasPrefix("KeyError") || l.hasPrefix("ValueError") ? "err" : "")'>\(esc(l))</div>" }
        termHTML += "<div class='row'> </div>"
        for l in swift { termHTML += "<div class='row \(l.hasPrefix("Fatal") ? "err" : "")'>\(esc(l))</div>" }
        for i in 0..<12 {
            termHTML += "<div class='row dim'>\(esc(String(format: "2026-12-08 14:%02d:%02d.%03d INFO  [werkzeug] 127.0.0.1 - - \"GET /items?limit=%d HTTP/1.1\" 200 -", 20 + i, i * 3, i * 41, 10 + i)))</div>"
        }
        let tree = ["api", "&#9662; app", "  __init__.py", "  server.py", "  models.py", "  routes.py", "&#9662; tests", "  test_server.py", "  conftest.py", "requirements.txt", "README.md", "Makefile"]
        let treeHTML = tree.map { "<div class='tr'>\($0.replacingOccurrences(of: " ", with: "&nbsp;"))</div>" }.joined()
        let html = """
        <!doctype html><html><head><meta charset='utf-8'><style>\(baseCSS)
        body { background: #1e1e1e; color: #cccccc; }
        .title { height: 32px; background: #323233; display: flex; align-items: center; padding: 0 12px; font-size: 12px; color: #ccc; }
        .title span.t { margin: 0 auto; }
        .work { display: flex; height: calc(982px - 32px - 24px); }
        .act { width: 48px; background: #333; }
        .side { width: 260px; background: #252526; padding: 8px 0; font-size: 12px; }
        .side h5 { font-size: 11px; font-weight: 500; padding: 4px 12px; letter-spacing: .5px; color: #bbb; }
        .tr { padding: 2px 14px; white-space: nowrap; }
        .ed { flex: 1; display: flex; flex-direction: column; }
        .tabs { height: 35px; background: #252526; display: flex; font-size: 12px; }
        .tabs div { padding: 9px 16px; border-right: 1px solid #1e1e1e; color: #999; } .tabs .on { background: #1e1e1e; color: #fff; }
        .code { font-family: 'SF Mono', Menlo, monospace; font-size: 12px; line-height: 18px; height: 520px; overflow: hidden; padding: 6px 0; }
        .ln .num { display: inline-block; width: 50px; text-align: right; color: #858585; margin-right: 18px; }
        .ln.hot { background: #5a1d1d; }
        .kw { color: #569cd6; } .str { color: #ce9178; } .cm { color: #6a9955; } .fn { color: #dcdcaa; }
        .panel { border-top: 1px solid #3c3c3c; flex: 1; background: #1e1e1e; overflow: hidden; }
        .ptabs { height: 30px; display: flex; gap: 22px; padding: 8px 14px; font-size: 11px; color: #999; text-transform: uppercase; }
        .ptabs .on { color: #fff; border-bottom: 1px solid #fff; }
        .term { font-family: 'SF Mono', Menlo, monospace; font-size: 12px; line-height: 17px; padding: 4px 14px; }
        .term .err { color: #f48771; } .term .dim { color: #8a8a8a; }
        .status { height: 24px; background: #007acc; color: #fff; font-size: 12px; display: flex; align-items: center; padding: 0 12px; gap: 18px; }
        </style></head><body>
        <div class='title'><span class='dots' style='background:#ff5f57'></span><span class='dots' style='background:#febc2e'></span><span class='dots' style='background:#28c840'></span><span class='t'>server.py &#8212; api</span></div>
        <div class='work'><div class='act'></div>
          <div class='side'><h5>EXPLORER</h5>\(treeHTML)</div>
          <div class='ed'><div class='tabs'><div class='on'>server.py</div><div>models.py</div><div>test_server.py</div></div>
            <div class='code'>\(codeHTML)</div>
            <div class='panel'><div class='ptabs'><span>Problems</span><span>Output</span><span>Debug Console</span><span class='on'>Terminal</span></div><div class='term'>\(termHTML)</div></div>
          </div></div>
        <div class='status'><span>&#9095; main</span><span>&#x2297; 2 &#9888; 0</span><span>Ln 154, Col 9</span><span>Python 3.12.4</span></div>
        </body></html>
        """
        let expected = ["KeyError: 'session_id'", "File \"/Users/dev/projects/api/server.py\", line 142, in handle_request",
                        "ValueError: invalid literal for int() with base 10: 'abc'",
                        "Fatal error: Index out of range: file Swift/ContiguousArrayBuffer.swift, line 691",
                        "ChatLog.wireMessages(systemPrompt:images:) + 1432"]
        return Replica(name: "stack-trace", html: html, expected: expected)
    }

    static func highlightPy(_ line: String) -> String {
        var s = esc(line)
        for kw in ["import", "from", "class", "def", "return", "if", "None"] {
            s = s.replacingOccurrences(of: "\\b\(kw)\\b", with: "<span class='kw'>\(kw)</span>", options: .regularExpression)
        }
        return s
    }

    // MARK: Terminal, dark

    static func terminal() -> Replica {
        let prompt = "max@Mac-mini Bismuth % "
        var lines: [(String, String)] = []  // (class, text)
        func cmd(_ c: String) { lines.append(("cmd", prompt + c)) }
        func out(_ t: String, _ cls: String = "") { lines.append((cls, t)) }
        cmd("git status -sb")
        out("## img/main...origin/img/main [ahead 3]")
        out(" M Sources/BismuthCore/Images/ImageIntake.swift")
        out(" M Sources/BismuthKit/Chat/ComposerModel.swift")
        out("?? Sources/bismuth-bench/ImagesBench.swift")
        cmd("ls -la Sources/BismuthCore/Images")
        out("total 72")
        out("drwxr-xr-x@  6 max  staff   192 Dec  8 13:58 .")
        out("drwxr-xr-x@ 11 max  staff   352 Dec  8 13:21 ..")
        out("-rw-r--r--@  1 max  staff  4107 Dec  8 13:58 AttachmentStore.swift")
        out("-rw-r--r--@  1 max  staff  6912 Dec  8 13:58 ImageIntake.swift")
        out("-rw-r--r--@  1 max  staff  3544 Dec  8 13:58 ImagePolicy.swift")
        out("-rw-r--r--@  1 max  staff  3320 Dec  8 13:58 TextRecognizer.swift")
        cmd("swift build -c release --product bismuth-engine")
        out("Building for production...")
        out("[0/3] Write sources")
        out("[1/3] Compiling BismuthEngine VisionSupport.swift")
        out("/Users/max/Developer/Bismuth/Sources/BismuthEngine/VisionSupport.swift:70:25: error: cannot find 'mtmd_init_from_file' in scope", "err")
        out("        guard let context = mtmd_init_from_file(projectorPath, model.pointer, params) else {", "")
        out("                            ^~~~~~~~~~~~~~~~~~~", "")
        out("/Users/max/Developer/Bismuth/Sources/BismuthEngine/VisionSupport.swift:76:15: error: cannot find 'mtmd_support_vision' in scope", "err")
        out("error: fatalError", "err")
        cmd("clang -o /tmp/probe probe.c -lllama")
        out("ld: symbol(s) not found for architecture arm64", "err")
        out("clang: error: linker command failed with exit code 1 (use -v to see invocation)", "err")
        cmd("pnpm install")
        out("zsh: command not found: pnpm", "err")
        cmd("node scripts/check.js")
        out("node:internal/fs/utils:356", "")
        out("    throw err;", "")
        out("Error: ENOENT: no such file or directory, open '/Users/max/app/config.json'", "err")
        out("    at Object.openSync (node:fs:603:3)", "")
        out("    at Object.readFileSync (node:fs:471:35)", "")
        out("    at loadConfig (/Users/max/app/scripts/check.js:12:18)", "")
        out("Node.js v22.3.0", "")
        cmd("cd ~/projects/old && git log --oneline | head -5")
        out("fatal: not a git repository (or any of the parent directories): .git", "err")
        cmd("curl -s -o /dev/null -w '%{http_code}' https://api.example.com/v1/health")
        out("503")
        cmd("tail -n 8 ~/Library/Logs/Bismuth/engine.log")
        for i in 0..<8 {
            out(String(format: "2026-12-08 14:%02d:%02d.%03d [engine] decode: batch %d tokens %d ms %.1f", 30 + i, i * 7, i * 93, i + 1, 512, 41.0 + Double(i) * 1.7))
        }
        cmd("df -h /")
        out("Filesystem        Size    Used   Avail Capacity iused ifree %iused  Mounted on")
        out("/dev/disk3s1s1   926Gi    14Gi   118Gi    11%    426k  1.2G    0%   /")
        cmd("python3 scripts/ocr_check.py shot.png")
        out("Traceback (most recent call last):", "")
        out("  File \"/Users/max/Developer/Bismuth/scripts/ocr_check.py\", line 9, in <module>", "")
        out("    import Quartz", "")
        out("ModuleNotFoundError: No module named 'Quartz'", "err")
        for i in 0..<10 { cmd(i % 2 == 0 ? "echo step \(i)" : "sleep 0.1 && echo done \(i)"); out(i % 2 == 0 ? "step \(i)" : "done \(i)") }
        lines.append(("cmd", prompt + "▮"))
        let rows = lines.map { "<div class='row \($0.0)'>\(esc($0.1))</div>" }.joined()
        let html = """
        <!doctype html><html><head><meta charset='utf-8'><style>\(baseCSS)
        body { background: #1c1c1e; color: #e5e5e7; }
        .title { height: 28px; background: #2b2b2d; display: flex; align-items: center; padding: 0 12px; font-size: 13px; color: #c8c8ca; }
        .title span.t { margin: 0 auto; }
        .term { font-family: 'SF Mono', Menlo, monospace; font-size: 12px; line-height: 15.5px; padding: 6px 10px; height: calc(982px - 28px); overflow: hidden; }
        .cmd { color: #e5e5e7; } .err { color: #ff6b68; }
        </style></head><body>
        <div class='title'><span class='dots' style='background:#ff5f57'></span><span class='dots' style='background:#febc2e'></span><span class='dots' style='background:#28c840'></span><span class='t'>max &#8212; zsh &#8212; 190&#215;60</span></div>
        <div class='term'>\(rows)</div></body></html>
        """
        let expected = [
            "/Users/max/Developer/Bismuth/Sources/BismuthEngine/VisionSupport.swift:70:25: error: cannot find 'mtmd_init_from_file' in scope",
            "zsh: command not found: pnpm",
            "Error: ENOENT: no such file or directory, open '/Users/max/app/config.json'",
            "fatal: not a git repository (or any of the parent directories): .git",
            "clang: error: linker command failed with exit code 1 (use -v to see invocation)",
            "ModuleNotFoundError: No module named 'Quartz'",
        ]
        return Replica(name: "terminal-session", html: html, expected: expected)
    }

    // MARK: Browser DevTools console, light

    static func devTools() -> Replica {
        let cors = "Access to fetch at 'https://api.example.com/v1/user' from origin 'https://app.example.com' has been blocked by CORS policy: No 'Access-Control-Allow-Origin' header is present on the requested resource."
        let typeErr = "Uncaught TypeError: Cannot read properties of undefined (reading 'map')"
        let get500 = "GET https://api.example.com/v1/items?page=2 500 (Internal Server Error)"
        let res404 = "Failed to load resource: the server responded with a status of 404 ()"
        let json = "Uncaught (in promise) SyntaxError: Unexpected token '<', \"<!DOCTYPE \"... is not valid JSON"
        struct Entry { var kind: String; var text: String; var src: String }
        var entries: [Entry] = []
        entries.append(Entry(kind: "info", text: "[vite] connecting...", src: "client:742"))
        entries.append(Entry(kind: "info", text: "[vite] connected.", src: "client:865"))
        entries.append(Entry(kind: "log", text: "fetching items page=1", src: "app.js:98"))
        entries.append(Entry(kind: "log", text: "items loaded: 25", src: "app.js:104"))
        entries.append(Entry(kind: "warn", text: "Warning: Each child in a list should have a unique \"key\" prop.", src: "react-dom.development.js:86"))
        entries.append(Entry(kind: "log", text: "fetching items page=2", src: "app.js:98"))
        entries.append(Entry(kind: "err", text: get500, src: "app.js:101"))
        entries.append(Entry(kind: "err", text: typeErr, src: "app.js:214"))
        entries.append(Entry(kind: "trace", text: "    at renderList (app.js:214:23)", src: ""))
        entries.append(Entry(kind: "trace", text: "    at ItemTable (app.js:187:12)", src: ""))
        entries.append(Entry(kind: "trace", text: "    at renderWithHooks (react-dom.development.js:16305:18)", src: ""))
        entries.append(Entry(kind: "err", text: res404, src: "favicon.ico:1"))
        entries.append(Entry(kind: "err", text: cors, src: "dashboard:1"))
        entries.append(Entry(kind: "err", text: "GET https://api.example.com/v1/user net::ERR_FAILED 200 (OK)", src: "app.js:131"))
        entries.append(Entry(kind: "err", text: json, src: "app.js:140"))
        for i in 0..<12 {
            entries.append(Entry(kind: i % 4 == 0 ? "warn" : "log", text: i % 4 == 0 ? "Deprecation: retrying request \(i) in \(100 * (i + 1)) ms" : "poll tick \(i): status=ok latency=\(38 + i * 3)ms", src: "poller.js:\(20 + i)"))
        }
        let consoleHTML = entries.map { e in
            "<div class='ce \(e.kind)'><span class='ic'>\(e.kind == "err" ? "&#x2297;" : e.kind == "warn" ? "&#9650;" : "")</span><span class='msg row'>\(esc(e.text))</span><span class='src'>\(esc(e.src))</span></div>"
        }.joined()
        let cards = (0..<8).map { i in
            "<div class='card'><div class='ct'>Order #\(10420 + i)</div><div class='cs'>Customer \(["Avery", "Jordan", "Riley", "Morgan", "Casey", "Quinn", "Parker", "Reese"][i]) &#183; \(40 + i * 7).00 EUR</div></div>"
        }.joined()
        let html = """
        <!doctype html><html><head><meta charset='utf-8'><style>\(baseCSS)
        body { background: #fff; color: #202124; }
        .chrome { height: 78px; background: #dee1e6; padding: 8px 12px 0; }
        .tab { display: inline-block; background: #fff; border-radius: 8px 8px 0 0; padding: 8px 18px; font-size: 12px; margin-top: 4px; }
        .addr { height: 40px; background: #fff; border-bottom: 1px solid #dadce0; padding: 6px 14px; }
        .addr div { background: #f1f3f4; border-radius: 16px; padding: 5px 16px; font-size: 13px; width: 720px; }
        .page { height: 330px; background: #f8f9fa; padding: 16px 24px; overflow: hidden; }
        .page h1 { font-size: 20px; margin-bottom: 12px; }
        .grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 12px; }
        .card { background: #fff; border: 1px solid #e0e0e0; border-radius: 8px; padding: 12px; } .ct { font-weight: 600; } .cs { color: #5f6368; margin-top: 4px; }
        .dt { height: calc(982px - 78px - 40px - 330px); border-top: 1px solid #ccc; background: #fff; display: flex; flex-direction: column; }
        .dtabs { height: 28px; background: #f1f3f4; border-bottom: 1px solid #ccc; display: flex; font-size: 12px; }
        .dtabs div { padding: 6px 14px; color: #5f6368; } .dtabs .on { color: #1a73e8; border-bottom: 2px solid #1a73e8; }
        .dbar { height: 26px; border-bottom: 1px solid #e0e0e0; padding: 5px 10px; font-size: 11px; color: #5f6368; }
        .console { font-family: 'SF Mono', Menlo, monospace; font-size: 11px; line-height: 16px; overflow: hidden; flex: 1; }
        .ce { display: flex; border-bottom: 1px solid #f0f0f0; padding: 1px 8px 1px 0; white-space: pre; }
        .ce .ic { width: 22px; text-align: center; } .ce .msg { flex: 1; } .ce .src { color: #5f6368; margin-left: 14px; text-decoration: underline; }
        .ce.err { background: #fff0f0; color: #a50e0e; } .ce.warn { background: #fffbe5; color: #5c3c00; } .ce.trace { background: #fff0f0; color: #a50e0e; }
        </style></head><body>
        <div class='chrome'><span class='dots' style='background:#ff5f57'></span><span class='dots' style='background:#febc2e'></span><span class='dots' style='background:#28c840'></span><span class='tab'>Dashboard &#8211; Example App</span></div>
        <div class='addr'><div>&#128274; app.example.com/dashboard</div></div>
        <div class='page'><h1>Orders</h1><div class='grid'>\(cards)\(cards)</div></div>
        <div class='dt'><div class='dtabs'><div>Elements</div><div class='on'>Console</div><div>Sources</div><div>Network</div><div>Performance</div><div>Application</div></div>
          <div class='dbar'>&#8856; &nbsp; top &#9662; &nbsp; Filter &nbsp;&nbsp; Default levels &#9662; &nbsp;&nbsp; 6 errors, 2 warnings</div>
          <div class='console'>\(consoleHTML)</div></div>
        </body></html>
        """
        return Replica(name: "devtools-console", html: html, expected: [typeErr, get500, res404, cors, json])
    }
}
