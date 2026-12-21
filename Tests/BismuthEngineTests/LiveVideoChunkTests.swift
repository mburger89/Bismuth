import BismuthCore
import BismuthEngineCommon
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import BismuthEngine

/// What mtmd makes of video moments, with the real Qwen3.5 projector: which frames become one chunk, what a chunk costs and
/// how it is identified. Gated by `BISMUTH_LIVE=1`; skipped unless the model and projector are on disk.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveVideoChunkTests {
    static var model: String { ProcessInfo.processInfo.environment["BISMUTH_TEST_VIDEO_MODEL"] ?? "" }
    static var projector: String { ProcessInfo.processInfo.environment["BISMUTH_TEST_VIDEO_PROJECTOR"] ?? "" }
    static var present: Bool { !model.isEmpty && !projector.isEmpty && FileManager.default.fileExists(atPath: model) && FileManager.default.fileExists(atPath: projector) }

    static func frame(_ dir: URL, name: String, width: Int, height: Int, shade: Int) throws -> String {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: Double(shade % 7) / 7, green: Double(shade % 5) / 5, blue: Double(shade % 3) / 3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: shade * 7 % width, y: shade * 3 % height, width: 20, height: 20))
        let url = dir.appendingPathComponent(name + ".png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url.path
    }

    @Test(.enabled(if: LiveVideoChunkTests.present)) func momentsMergeInPairsNeverAcrossAndCostWhatTheEstimateSays() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-chunks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try LlamaModel(path: Self.model, gpuLayers: 0)
        let vision = try #require(VisionSupport(projectorPath: Self.projector, model: model))
        let marker = VisionSupport.defaultMarker
        var report: [String] = []

        for (w, h, expected) in [(896, 504, 448), (640, 360, 220), (448, 252, 112)] {
            let frames = try (0..<8).map { try Self.frame(dir, name: "f\(w)-\($0)", width: w, height: h, shade: $0 + 1) }
            let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, mergesVideoFrames: true)
            #expect(ClipPolicy.frameTokens(width: w, height: h, longestSide: w, costs: costs) == expected)
            let inputs = (0..<4).map { EngineReply.MediaInput.moment(frames: [frames[2 * $0], frames[2 * $0 + 1]], merged: true) }
            let messages = [WireMessage(role: "user", content: "x", clips: (0..<4).map { [WireMoment(seconds: Double($0) * 3.5, paths: [frames[2 * $0], frames[2 * $0 + 1]])] })]
            let prompt = PromptBuilder.insertingMarkers(messages, marker: marker, clipFrames: 2)[0].content
            let media = try vision.tokenize(prompt: prompt, inputs: inputs)
            report.append("\(w)x\(h): 4 moments of 2 frames -> \(media.imageTokenCounts.count) chunks, tokens \(media.imageTokenCounts), positions \(media.positionCount)")
            #expect(media.imageTokenCounts == [expected, expected, expected, expected])
        }

        // Without time text between them, neighbouring frames of different moments do merge: the control.
        let single = try (0..<4).map { try Self.frame(dir, name: "s\($0)", width: 448, height: 252, shade: $0 + 20) }
        let control = try vision.tokenize(prompt: String(repeating: marker, count: 4),
                                          inputs: single.map { .moment(frames: [$0], merged: true) })
        report.append("control, 4 frames with no text between: \(control.imageTokenCounts.count) chunks \(control.imageTokenCounts)")
        #expect(control.imageTokenCounts.count == 2)

        // Ids: a chunk's id covers both frames, so two pairs sharing a first frame get different ids; the same pair, the same id.
        let a = try (0..<5).map { try Self.frame(dir, name: "i\($0)", width: 448, height: 252, shade: $0 + 40) }
        func ids(_ pairs: [[String]]) throws -> [String] {
            let prompt = (0..<pairs.count).map { "<\($0).0 seconds>\(marker)\(marker)" }.joined()
            let media = try vision.tokenize(prompt: prompt, inputs: pairs.map { .moment(frames: $0, merged: true) })
            return media.items.compactMap { if case .image(let id, _) = $0 { id } else { nil } }
        }
        let first = try ids([[a[0], a[1]], [a[2], a[3]]])
        let again = try ids([[a[0], a[1]], [a[2], a[3]]])
        let sharedFirst = try ids([[a[0], a[4]], [a[2], a[3]]])
        let swapped = try ids([[a[1], a[0]], [a[2], a[3]]])
        report.append("ids: same pair equal \(first == again), pair sharing first frame equal \(first[0] == sharedFirst[0]), swapped order equal \(first[0] == swapped[0]), second pair unchanged \(first[1] == sharedFirst[1])")
        #expect(first == again)
        #expect(first[0] != sharedFirst[0])
        #expect(first[0] != swapped[0])
        #expect(first[1] == sharedFirst[1])
        #expect(Set(first).count == 2)

        // A one-frame moment sends its frame twice and costs one chunk.
        let one = try vision.tokenize(prompt: "<1.0 seconds>\(marker)\(marker)", inputs: [.moment(frames: [a[0], a[0]], merged: true)])
        report.append("one frame sent twice -> \(one.imageTokenCounts)")
        #expect(one.imageTokenCounts == [112])

        // A frame file that is gone is an error without its path.
        #expect {
            try vision.tokenize(prompt: "<1.0 seconds>\(marker)\(marker)", inputs: [.moment(frames: [dir.path + "/gone-secret.png", a[0]], merged: true)])
        } throws: { error in
            let text = "\(error)"
            return text == "Couldn't read a frame of a video." && !text.contains(dir.path)
        }
        print("LIVECHUNKS\n" + report.joined(separator: "\n"))
    }
}
