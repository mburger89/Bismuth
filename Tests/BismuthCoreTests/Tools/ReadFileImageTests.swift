import Testing
import CoreGraphics
import Foundation
@testable import BismuthCore

@Suite struct ReadFileImageTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let notes: URL
    let snaps: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("readimage-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        notes = home.appendingPathComponent("notes")
        snaps = root.appendingPathComponent("snaps")
        for d in [home, data, work, notes, snaps] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    final class Saves: @unchecked Sendable {
        let lock = NSLock()
        var files: [URL] = []
        var count: Int { lock.lock(); defer { lock.unlock() }; return files.count }
    }

    func images(canSee: Bool, saves: Saves = Saves(), fails: Bool = false) -> ToolImages {
        let dir = snaps
        return ToolImages(canSee: canSee) { bytes, ext in
            struct Failure: Error {}
            if fails { throw Failure() }
            let url = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
            try bytes.write(to: url)
            saves.lock.lock(); saves.files.append(url); saves.lock.unlock()
            return url
        }
    }

    func context(_ images: ToolImages?) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                    scopes: Scopes(readable: [notes.path], writable: [], network: true, shell: true),
                    home: home, workDirectory: work, dataDirectory: data, images: images)
    }

    func read(_ path: String, _ ctx: ToolContext) async throws -> ToolOutput {
        try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(path)]), context: ctx)
    }

    @Test func imageToSeeingModelIsHandedOver() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        let file = notes.appendingPathComponent("pic.png")
        try png.write(to: file)
        let out = try await read(file.path, context(images(canSee: true)))
        #expect(out.text == "")
        #expect(out.imageShown == nil)
        let saved = try #require(out.imageForModel)
        #expect(try Data(contentsOf: saved) == png)
    }

    @Test func tiffIsSavedAsPNG() async throws {
        defer { cleanup() }
        let file = notes.appendingPathComponent("pic.tiff")
        try ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .tiff).write(to: file)
        let out = try await read(file.path, context(images(canSee: true)))
        #expect(try #require(out.imageForModel).pathExtension == "png")
    }

    @Test func imageToTextOnlyModelGetsRecognisedText() async throws {
        defer { cleanup() }
        let drawn = try TextRecognizerTests.writeTextImage(["HELLO 42"])
        defer { try? FileManager.default.removeItem(at: drawn) }
        let file = notes.appendingPathComponent("note.png")
        try Data(contentsOf: drawn).write(to: file)
        let out = try await read(file.path, context(images(canSee: false)))
        #expect(out.text.hasPrefix("[Text read from image \"note.png\":]\n"))
        #expect(out.text.contains("HELLO"))
        #expect(out.imageForModel == nil)
        let shown = try #require(out.imageShown)
        #expect(shown.pathExtension == "png")
        #expect(try Data(contentsOf: shown) == Data(contentsOf: file))
    }

    @Test func blankImageToTextOnlyModelSaysNoText() async throws {
        defer { cleanup() }
        let file = notes.appendingPathComponent("blank.png")
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        try ImageIntakeTests.encode([ctx.makeImage()!], as: .png).write(to: file)
        let out = try await read(file.path, context(images(canSee: false)))
        #expect(out.text == "[No text found in image \"blank.png\".]")
        #expect(out.imageShown != nil)
        #expect(out.imageForModel == nil)
    }

    @Test func offsetAndLimitAreIgnoredForAnImage() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        let file = notes.appendingPathComponent("pic.png")
        try png.write(to: file)
        let out = try await ReadFileTool().run(
            ToolCall(id: "1", name: "read_file", arguments: ["path": .string(file.path), "offset": .number(5), "limit": .number(1)]),
            context: context(images(canSee: true)))
        #expect(!out.isError)
        #expect(out.text == "")
        #expect(try Data(contentsOf: #require(out.imageForModel)) == png)
    }

    @Test func imageExactlyAtTheLimitIsRead() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        var exact = png
        exact.append(Data(count: ImageIntake.maxFileBytes - png.count))
        let file = notes.appendingPathComponent("exact.png")
        try exact.write(to: file)
        let out = try await read(file.path, context(images(canSee: true)))
        #expect(out.imageForModel != nil)
    }

    @Test func withoutImagesKeepsBinaryNote() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        let file = notes.appendingPathComponent("pic.png")
        try png.write(to: file)
        let out = try await read(file.path, context(nil))
        #expect(out.text == "Binary file, \(png.count) bytes. Not shown.")
    }

    @Test func saveFailureFallsBackToBinaryNote() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        let file = notes.appendingPathComponent("pic.png")
        try png.write(to: file)
        let out = try await read(file.path, context(images(canSee: true, fails: true)))
        #expect(out.text == "Binary file, \(png.count) bytes. Not shown.")
        #expect(out.imageForModel == nil)
    }

    @Test func outsideScopeStillRefused() async throws {
        defer { cleanup() }
        let file = home.appendingPathComponent("secret.png")
        try ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png).write(to: file)
        let saves = Saves()
        let out = try await read(file.path, context(images(canSee: true, saves: saves)))
        #expect(out.isError)
        #expect(out.imageForModel == nil)
        #expect(saves.count == 0)
    }

    @Test func fakeImageExtensionReadsAsBefore() async throws {
        defer { cleanup() }
        let saves = Saves()
        let ctx = context(images(canSee: true, saves: saves))
        try "line one\nline two\n".write(to: notes.appendingPathComponent("notes.png"), atomically: true, encoding: .utf8)
        #expect(try await read(notes.appendingPathComponent("notes.png").path, ctx).text == "line one\nline two\n")
        let bytes = Data([1, 0, 2, 0, 3])
        try bytes.write(to: notes.appendingPathComponent("x.jpg"))
        #expect(try await read(notes.appendingPathComponent("x.jpg").path, ctx).text == "Binary file, 5 bytes. Not shown.")
        #expect(saves.count == 0)
    }

    @Test func imageOverIntakeLimitGetsBinaryNote() async throws {
        defer { cleanup() }
        let png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        var big = png
        big.append(Data(count: ImageIntake.maxFileBytes + 1 - png.count))
        let file = notes.appendingPathComponent("huge.png")
        try big.write(to: file)
        let saves = Saves()
        let out = try await read(file.path, context(images(canSee: true, saves: saves)))
        #expect(out.text == "Binary file, \(big.count) bytes. Not shown.")
        #expect(saves.count == 0)
    }

    @Test func textOnlyContentMatchesAttachedImages() {
        var a = ImageAttachment(name: "n.png", file: "f.png", pixelWidth: 1, pixelHeight: 1, byteCount: 1)
        a.recognizedText = "hello there"
        let viaPolicy = ImagePolicy.userContent(text: "", images: [a], asImages: false, canSee: false, contextLength: 8_192)
        #expect(viaPolicy == ImagePolicy.textOnlyContent(name: "n.png", recognized: "hello there",
                                                         budgetChars: toolResultBudgetTokens(contextLength: 8_192) * 4))
        a.recognizedText = ""
        #expect(ImagePolicy.userContent(text: "", images: [a], asImages: false, canSee: false, contextLength: 8_192)
                == ImagePolicy.textOnlyContent(name: "n.png", recognized: "", budgetChars: 100))
    }
}
