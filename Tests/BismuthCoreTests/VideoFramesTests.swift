import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import BismuthCore

/// Writes small test videos with AVAssetWriter into a temp dir.
enum TestClip {
    struct Scene {
        var rgb: (UInt8, UInt8, UInt8)
        var seconds: Double
    }

    static let red: (UInt8, UInt8, UInt8) = (220, 30, 30)
    static let green: (UInt8, UInt8, UInt8) = (30, 200, 40)
    static let blue: (UInt8, UInt8, UInt8) = (30, 40, 220)
    static let yellow: (UInt8, UInt8, UInt8) = (230, 220, 30)
    static let fourScenes = [Scene(rgb: red, seconds: 3), Scene(rgb: green, seconds: 3),
                             Scene(rgb: blue, seconds: 3), Scene(rgb: yellow, seconds: 3)]

    static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `fps` may be below 1. `rotate` marks the track as turned a quarter clockwise.
    static func write(_ scenes: [Scene], width: Int = 320, height: Int = 180, fps: Double = 10, rotate: Bool = false,
                      keyFrameFrames: Int? = nil, fragmented: Bool = false, to url: URL) async throws {
        var frameColours: [(UInt8, UInt8, UInt8)] = []
        for scene in scenes {
            frameColours += Array(repeating: scene.rgb, count: max(1, Int((scene.seconds * fps).rounded())))
        }
        try await writeFrames(frameColours.count, width: width, height: height, fps: fps, rotate: rotate,
                              keyFrameFrames: keyFrameFrames, fragmented: fragmented, to: url) { index, buffer in
            fillSolid(buffer, frameColours[index])
        }
    }

    /// Writes `count` frames; `paint` fills each BGRA buffer. `keyFrameFrames` is the longest gap between keyframes.
    static func writeFrames(_ count: Int, width: Int, height: Int, fps: Double, rotate: Bool = false,
                            keyFrameFrames: Int? = nil, hdr: Bool = false, pq: Bool = false, fragmented: Bool = false, to url: URL,
                            paint: (Int, CVPixelBuffer) -> Void) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: hdr || fragmented ? .mov : .mp4)
        var settings: [String: Any] = [AVVideoCodecKey: hdr ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                                       AVVideoWidthKey: width, AVVideoHeightKey: height]
        var compression: [String: Any] = [:]
        if let keyFrameFrames {
            compression[AVVideoMaxKeyFrameIntervalKey] = keyFrameFrames
            compression[AVVideoAllowFrameReorderingKey] = false
            compression[AVVideoAverageBitRateKey] = 2_000_000
        }
        if hdr {
            compression[AVVideoProfileLevelKey] = "HEVC_Main10_AutoLevel"
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: pq ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        }
        if !compression.isEmpty { settings[AVVideoCompressionPropertiesKey] = compression }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        if rotate { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) }
        let format = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: format,
                                          kCVPixelBufferWidthKey as String: width,
                                          kCVPixelBufferHeightKey as String: height])
        if fragmented { writer.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue((Double(frame) / fps * 600).rounded()), timescale: 600) }
        for frame in 0..<count {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, format, nil, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            if hdr {
                CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            }
            paint(frame, buffer)
            guard adaptor.append(buffer, withPresentationTime: time(frame)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: time(count))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// A QuickTime reference movie: only a header, its samples live in another file.
    static func writeReferenceMovie(of source: URL, to url: URL) async throws {
        let asset = AVURLAsset(url: source)
        let movie = AVMutableMovie()
        let duration = try await asset.load(.duration)
        try movie.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: asset, at: .zero, copySampleData: false)
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    static func fillSolid(_ buffer: CVPixelBuffer, _ rgb: (UInt8, UInt8, UInt8)) {
        var pattern = UInt32(rgb.2) | UInt32(rgb.1) << 8 | UInt32(rgb.0) << 16 | 0xFF << 24
        CVPixelBufferLockBaseAddress(buffer, [])
        memset_pattern4(CVPixelBufferGetBaseAddress(buffer)!, &pattern,
                        CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }

    /// A grey ramp across the frame that scrolls `perFrame` of its width each frame.
    static func fillScrolling(_ buffer: CVPixelBuffer, frame: Int, perFrame: Double) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var row = [UInt8](repeating: 255, count: w * 4)
        let phase = Double(frame) * perFrame
        for x in 0..<w {
            var f = Double(x) / Double(w) - phase
            f -= f.rounded(.down)
            let v = UInt8(f * 255)
            row[x * 4] = v; row[x * 4 + 1] = v; row[x * 4 + 2] = v
        }
        for y in 0..<h { memcpy(base + y * stride, row, w * 4) }
    }

    /// Left half mid grey, right half saturated red, in 10-bit BT.2020 HLG (video range, 4:2:0).
    static func fillHLG(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt16.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
        // 10-bit codes sit in the top bits of each 16-bit word.
        func code(_ v: Int) -> UInt16 { UInt16(v << 6) }
        for y in 0..<h { for x in 0..<w { yBase[y * yStride + x] = code(x < w / 2 ? 502 : 294) } }
        for y in 0..<(h / 2) {
            for x in 0..<(w / 2) {
                let red = x >= w / 4
                cBase[y * cStride + x * 2] = code(red ? 387 : 512)
                cBase[y * cStride + x * 2 + 1] = code(red ? 960 : 512)
            }
        }
    }

    /// Left half ordinary white (75% HLG, 203 nits), right half twice as bright (about 86% HLG), grey chroma.
    static func fillHLGWhites(_ buffer: CVPixelBuffer, white: Int = 721, brighter: Int = 818) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt16.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
        func code(_ v: Int) -> UInt16 { UInt16(v << 6) }
        for y in 0..<h { for x in 0..<w { yBase[y * yStride + x] = code(x < w / 2 ? white : brighter) } }
        for y in 0..<(h / 2) { for x in 0..<(w / 2) {
            cBase[y * cStride + x * 2] = code(512)
            cBase[y * cStride + x * 2 + 1] = code(512)
        } }
    }

    /// Vertical grey bars, 10-bit HLG luma codes left to right, grey chroma.
    static func fillHLGBars(_ buffer: CVPixelBuffer, codes: [Int]) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt16.self)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
        func code(_ v: Int) -> UInt16 { UInt16(v << 6) }
        for y in 0..<h { for x in 0..<w { yBase[y * yStride + x] = code(codes[x * codes.count / w]) } }
        for y in 0..<(h / 2) { for x in 0..<(w / 2) {
            cBase[y * cStride + x * 2] = code(512)
            cBase[y * cStride + x * 2 + 1] = code(512)
        } }
    }

    /// How many samples in the file are keyframes.
    static func keyFrameCount(_ url: URL) throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = asset.tracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var keys = 0
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            if list?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true { keys += 1 }
        }
        return keys
    }

    /// Paints a white column whose place says which frame it is: 8 pixels a frame, 320 wide.
    static func fillColumn(_ buffer: CVPixelBuffer, frame: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<CVPixelBufferGetHeight(buffer) {
            for x in 0..<CVPixelBufferGetWidth(buffer) { memset(base + y * stride + x * 4, x / 8 == frame ? 255 : 20, 4) }
        }
    }

    /// The frame number a `fillColumn` JPEG shows.
    static func column(_ jpeg: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let ctx = CGContext(data: nil, width: 40, height: 1, bitsPerComponent: 8, bytesPerRow: 40,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 40, height: 1))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return (0..<40).max { p[$0] < p[$1] }
    }

    /// A short sound-only file, named `.m4a`.
    static func writeSound(to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        buffer.frameLength = 44100
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = sinf(Float(i) * 0.05) * 0.3 }
        var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1])
        try file?.write(from: buffer)
        file = nil
    }

    /// The colour at the centre of a JPEG, and its size.
    static func probe(_ jpeg: Data, x fx: Double = 0.5) -> (rgb: (Int, Int, Int), width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        // Draw so the image's centre lands in the single pixel.
        ctx.draw(image, in: CGRect(x: -Int(fx * Double(image.width)), y: -image.height / 2, width: image.width, height: image.height))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return ((Int(p[0]), Int(p[1]), Int(p[2])), image.width, image.height)
    }

    /// Which of the four scene colours a JPEG is closest to (0...3), or nil when it is none of them.
    static func sceneIndex(_ jpeg: Data) -> Int? {
        guard let c = probe(jpeg)?.rgb else { return nil }
        let palette = [red, green, blue, yellow]
        let distances = palette.map { abs(c.0 - Int($0.0)) + abs(c.1 - Int($0.1)) + abs(c.2 - Int($0.2)) }
        // The encoder shifts the colours: green always comes back about 82 away. The nearest two palette colours are
        // 230 apart.
        guard let best = distances.min(), best < 115 else { return nil }
        return distances.firstIndex(of: best)
    }
}

@Suite struct VideoFramesTests {
    private func withClip(_ scenes: [TestClip.Scene], width: Int = 320, height: Int = 180, fps: Double = 10,
                          rotate: Bool = false, keyEvery: Int? = nil,
                          _ body: (URL) async throws -> Void) async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("clip.mp4")
        try await TestClip.write(scenes, width: width, height: height, fps: fps, rotate: rotate,
                                 keyFrameFrames: keyEvery, to: url)
        try await body(url)
    }

    @Test func fourScenesGiveFramesOfTheRightColoursInOrder() async throws {
        try await withClip(TestClip.fourScenes) { url in
            let (info, moments) = try await VideoFrames.pull(url, range: nil, moments: 8)
            #expect(abs(info.seconds - 12) < 0.3)
            #expect(moments.count == 8)
            #expect(moments.map(\.seconds) == moments.map(\.seconds).sorted())
            let scenes = moments.compactMap { $0.frames.first.flatMap(TestClip.sceneIndex) }
            #expect(scenes.count == moments.count)
            #expect(scenes == scenes.sorted())
            #expect(Set(scenes) == [0, 1, 2, 3])
            #expect(moments.filter(\.startsScene).count == 4)
            // The expected colour for each moment's time.
            for m in moments { #expect(TestClip.sceneIndex(m.frames[0]) == min(3, Int(m.seconds / 3))) }
        }
    }

    @Test func aPairNeverStraddlesACut() async throws {
        // Scenes of 0.7 s: a half-second pair from 0.3 s after a cut would run into the next scene.
        let scenes = (0..<8).map { TestClip.Scene(rgb: [TestClip.red, TestClip.green, TestClip.blue, TestClip.yellow][$0 % 4],
                                                  seconds: 0.7) }
        try await withClip(scenes) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 16)
            #expect(!moments.isEmpty)
            for m in moments where m.frames.count == 2 {
                #expect(TestClip.sceneIndex(m.frames[0]) == TestClip.sceneIndex(m.frames[1]))
            }
            #expect(moments.contains { $0.frames.count == 1 })
        }
    }

    @Test func aRotatedTrackComesOutUpright() async throws {
        try await withClip(TestClip.fourScenes, width: 320, height: 180, rotate: true) { url in
            let info = try await VideoFrames.info(url)
            #expect(info.width == 180 && info.height == 320)
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 4)
            let size = try #require(TestClip.probe(moments[0].frames[0]))
            #expect(size.width == 180 && size.height == 320)
        }
    }

    @Test func longestSideIs896AndNeverEnlarged() async throws {
        try await withClip([TestClip.Scene(rgb: TestClip.red, seconds: 2)], width: 1280, height: 720) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
            let big = try #require(TestClip.probe(moments[0].frames[0]))
            #expect(big.width == 896 && abs(big.height - 504) <= 1)
        }
        try await withClip([TestClip.Scene(rgb: TestClip.red, seconds: 2)], width: 320, height: 180) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
            let small = try #require(TestClip.probe(moments[0].frames[0]))
            #expect(small.width == 320 && small.height == 180)
        }
    }

    /// With a keyframe every second the scan is sure to be handed the frame at 6.0 for its sample at 5.875.
    @Test(arguments: [nil, 10] as [Int?]) func aRangeOnlyGivesThatPart(keyEvery: Int?) async throws {
        try await withClip(TestClip.fourScenes, keyEvery: keyEvery) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: 3...6, moments: 6)
            #expect(!moments.isEmpty)
            #expect(moments.allSatisfy { $0.seconds >= 3 && $0.seconds <= 6 })
            for m in moments {
                #expect(m.frames.allSatisfy { TestClip.sceneIndex($0) == 1 },
                        "at \(m.seconds): \(m.frames.map { TestClip.probe($0)?.rgb as Any })")
            }
        }
    }

    /// The generator takes any frame within its tolerance, a keyframe first: here each asks for one past an end.
    @Test(arguments: [(nil, 0.5...1.0, 2), (10, 0.9...1.0, 1), (10, 0.5...2.0, 4)] as
        [(Int?, ClosedRange<Double>, Int)])
    func noFrameComesFromOutsideTheRange(keyEvery: Int?, range: ClosedRange<Double>, count: Int) async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("column.mp4")
        try await TestClip.writeFrames(40, width: 320, height: 180, fps: 10, keyFrameFrames: keyEvery, to: url) { i, buffer in
            TestClip.fillColumn(buffer, frame: i)
        }
        let (_, moments) = try await VideoFrames.pull(url, range: range, moments: count)
        let shown = moments.flatMap(\.frames).compactMap(TestClip.column)
        #expect(!shown.isEmpty)
        // From the frame on screen at the start to the last one that begins before the end.
        let first = Int(range.lowerBound * 10 + 0.001), past = Int((range.upperBound * 10).rounded(.up))
        #expect(shown.allSatisfy { $0 >= first && $0 < past }, "frames \(shown)")
    }

    /// Scenes of a second, and ones no longer than the generator's tolerance, with a keyframe at each cut.
    @Test(arguments: [1.0, 0.1]) func everyFrameIsOfItsMomentsScene(length: Double) async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cuts.mp4")
        let colours = [TestClip.red, TestClip.blue]
        let scenes = (0..<(length < 1 ? 12 : 2)).map { TestClip.Scene(rgb: colours[$0 % 2], seconds: length) }
        try await TestClip.write(scenes, keyFrameFrames: max(1, Int((length * 10).rounded())), to: url)
        for start in stride(from: 0.0, to: length, by: length / 10) {
            for count in [2, 4, 8] {
                let (_, moments) = try await VideoFrames.pull(url, range: start...(length * Double(scenes.count)),
                                                              moments: count)
                for m in moments {
                    let want = Int((m.seconds + 0.001) / length) % 2 == 0 ? 0 : 2
                    #expect(m.frames.allSatisfy { TestClip.sceneIndex($0) == want },
                            "from \(start), \(count) moments, at \(m.seconds)")
                }
            }
        }
    }

    @Test func aTimeNearAnEdgeIsMovedInside() {
        // Room on both sides: moved in by the tolerance.
        let near = VideoFrames.fit(5.906, lo: 3, hi: 5.9)
        #expect(!near.exact && abs(near.seconds - 5.8) < 1e-9)
        #expect(abs(VideoFrames.fit(3.01, lo: 3, hi: 5.9).seconds - 3.1) < 1e-9)
        #expect(VideoFrames.fit(4, lo: 3, hi: 5.9).seconds == 4)
        // Less room than twice the tolerance: that very frame.
        let narrow = VideoFrames.fit(6.2, lo: 6, hi: 6.1)
        #expect(narrow.exact && narrow.seconds == 6.1)
    }

    @Test func aRangePastTheEndIsBad() async throws {
        try await withClip(TestClip.fourScenes) { url in
            await #expect(throws: VideoError.badRange) { try await VideoFrames.pull(url, range: 20...30, moments: 4) }
            await #expect(throws: VideoError.badRange) { try await VideoFrames.pull(url, range: -2...3, moments: 4) }
            // A range that runs past the end is cut at the end.
            let (_, moments) = try await VideoFrames.pull(url, range: 9...99, moments: 4)
            #expect(moments.allSatisfy { $0.seconds <= 12 })
        }
    }

    @Test func aOneFrameClipGivesOneMoment() async throws {
        try await withClip([TestClip.Scene(rgb: TestClip.blue, seconds: 0.1)], fps: 10) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 8)
            #expect(moments.count == 1)
            #expect(moments[0].frames.count == 1)
            #expect(TestClip.sceneIndex(moments[0].frames[0]) == 2)
        }
    }

    @Test func aTwoTenthsClipGivesOneMoment() async throws {
        try await withClip([TestClip.Scene(rgb: TestClip.green, seconds: 0.2)], fps: 10) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 8)
            #expect(moments.count == 1)
        }
    }

    @Test func soundOnlyFileHasNoPicture() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m4a = dir.appendingPathComponent("sound.m4a")
        try TestClip.writeSound(to: m4a)
        let renamed = dir.appendingPathComponent("sound.mp4")
        try FileManager.default.moveItem(at: m4a, to: renamed)
        await #expect(throws: VideoError.noPicture) { try await VideoFrames.pull(renamed, range: nil, moments: 4) }
        await #expect(throws: VideoError.noPicture) { try await VideoFrames.info(renamed) }
    }

    @Test func aReferenceMovieCannotPullInAnotherFile() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mp4")
        try await TestClip.write(TestClip.fourScenes, to: source)
        let reference = dir.appendingPathComponent("reference.mov")
        try await TestClip.writeReferenceMovie(of: source, to: reference)
        #expect(FileManager.default.fileExists(atPath: reference.path))
        #expect(((try? FileManager.default.attributesOfItem(atPath: reference.path)[.size] as? Int) ?? 0)
                < ((try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0))
        await #expect(throws: VideoError.unreadable) { try await VideoFrames.pull(reference, range: nil, moments: 4) }
        // info() only shows what the reference file's own header says (length, size); no media is read from the other file.
    }

    @Test func aFragmentedFileStillOpens() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fragmented.mov")
        try await TestClip.write(TestClip.fourScenes, fragmented: true, to: url)
        let (info, moments) = try await VideoFrames.pull(url, range: nil, moments: 4)
        #expect(abs(info.seconds - 12) < 0.3)
        #expect(moments.count == 4)
    }

    @Test func aTextFileIsUnreadable() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("notes.mp4")
        try Data("this is not a video\n".utf8).write(to: url)
        await #expect(throws: VideoError.unreadable) { try await VideoFrames.pull(url, range: nil, moments: 4) }
        await #expect(throws: VideoError.unreadable) { try await VideoFrames.info(url) }
        let missing = dir.appendingPathComponent("gone.mp4")
        await #expect(throws: VideoError.unreadable) { try await VideoFrames.info(missing) }
    }

    @Test func cancellingStopsQuickly() async throws {
        try await withClip(TestClip.fourScenes) { url in
            let task = Task { try await VideoFrames.pull(url, range: nil, moments: 8) }
            task.cancel()
            let began = ContinuousClock.now
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - began < .seconds(2))
        }
    }

    @Test func aHostileLengthDoesNotTrap() {
        #expect(VideoFrames.sampleCount(span: 9e18) == 256)
        #expect(VideoFrames.sampleCount(span: .infinity) == 256)
        #expect(VideoFrames.sampleCount(span: .nan) == 0)
        #expect(VideoFrames.sampleCount(span: -5) == 0)
        #expect(VideoFrames.sampleCount(span: 10) == 40)
        #expect(VideoFrames.pixels(9e18) == 1 << 20)
        #expect(VideoFrames.pixels(.nan) == 0)
        #expect(VideoFrames.pixels(-3) == 0)
        #expect(VideoFrames.pixels(179.6) == 180)
        let t = VideoFrames.cmTime(9e18)
        #expect(t.isValid && t.isNumeric && t.seconds.isFinite)
        #expect(VideoFrames.cmTime(.nan).seconds == 0)
        #expect(VideoFrames.cmTime(-4).seconds == 0)
        #expect(abs(VideoFrames.cmTime(2.5).seconds - 2.5) < 0.001)
    }

    @Test func scenesAreFoundWhenTheClipHasOneKeyframe() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sparse.mp4")
        try await TestClip.write(TestClip.fourScenes, fps: 10, keyFrameFrames: 100_000, to: url)
        #expect(try TestClip.keyFrameCount(url) == 1)
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 8)
        #expect(moments.filter(\.startsScene).count == 4)
        let scenes = moments.compactMap { $0.frames.first.flatMap(TestClip.sceneIndex) }
        #expect(Set(scenes) == [0, 1, 2, 3])
    }

    @Test func fastMotionKeepsItsSecondFrameAt200ms() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fast.mp4")
        // Scrolls 0.15 of the width a second: a half second apart differs by more than 0.08, 0.2 s apart by less.
        try await TestClip.writeFrames(240, width: 320, height: 180, fps: 20, to: url) { i, buffer in
            TestClip.fillScrolling(buffer, frame: i, perFrame: 0.15 / 20)
        }
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 6)
        #expect(!moments.isEmpty)
        #expect(moments.allSatisfy { $0.frames.count == 2 })
    }

    @Test func hdrFramesComeOutAsNormalSDR() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hlg.mov")
        try await TestClip.writeFrames(20, width: 320, height: 180, fps: 10, hdr: true, to: url) { _, buffer in
            TestClip.fillHLG(buffer)
        }
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
        let jpeg = try #require(moments.first?.frames.first)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.bitsPerComponent == 8)
        let space = try #require(image.colorSpace)
        #expect(space.model == .rgb && !space.isWideGamutRGB && !CGColorSpaceUsesITUR_2100TF(space))
        let grey = try #require(TestClip.probe(jpeg, x: 0.25)).rgb
        let red = try #require(TestClip.probe(jpeg, x: 0.75)).rgb
        #expect(abs(grey.0 - grey.1) < 16 && abs(grey.1 - grey.2) < 16)
        #expect(grey.1 > 60 && grey.1 < 200)
        #expect(red.0 > 150 && red.1 < 90 && red.2 < 90)
    }

    @Test func hdrWhiteStaysWhiteAndBrighterStaysBrighter() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hlg-white.mov")
        try await TestClip.writeFrames(20, width: 320, height: 180, fps: 10, hdr: true, to: url) { _, buffer in
            TestClip.fillHLGWhites(buffer)
        }
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
        let jpeg = try #require(moments.first?.frames.first)
        let white = try #require(TestClip.probe(jpeg, x: 0.25)).rgb
        let brighter = try #require(TestClip.probe(jpeg, x: 0.75)).rgb
        #expect([white.0, white.1, white.2].allSatisfy { abs($0 - 230) <= 5 })  // 255 is what an old-SDK tone map gives
        #expect(brighter.1 >= white.1 + 8)
    }

    @Test func hdrGreyRampKeepsItsSteps() async throws {
        // 0.1, 0.25, 0.5, 1, 1.5 and 2 times ordinary white (203 nits) in HLG. The tone map must not depend on the SDK
        // the program was built against: a version-14 conversion gives 253 or more from the third bar on.
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hlg-ramp.mov")
        try await TestClip.writeFrames(20, width: 320, height: 180, fps: 10, hdr: true, to: url) { _, buffer in
            TestClip.fillHLGBars(buffer, codes: [363, 502, 618, 721, 778, 818])
        }
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
        let jpeg = try #require(moments.first?.frames.first)
        let expected = [82, 125, 170, 229, 248, 255]
        let grey = try (0..<6).map { try #require(TestClip.probe(jpeg, x: (Double($0) + 0.5) / 6)).rgb.1 }
        for (value, want) in zip(grey, expected) { #expect(abs(value - want) <= 6, "got \(grey), want \(expected)") }
        for i in 0..<4 { #expect(grey[i + 1] - grey[i] >= 15, "bars not apart: \(grey)") }
    }

    @Test func extremeHLGValuesDoNotCrashTheToneMap() throws {
        // Half floats: 0, 1, infinity, NaN, the largest number, a negative, and codes around the end of the tone curve.
        var values: [UInt16] = [0, 0x3C00, 0x7C00, 0x7E00, 0x7BFF, 0xBC00]
        values += (0x3A00...0x3C80).map { UInt16($0) }
        var words: [UInt16] = []
        for v in values { words += [v, v, v, 0x3C00]; words += [v, 0, 0, 0x3C00]; words += [0, v, 0x3C00, 0x3C00] }
        let width = words.count / 4
        let data = words.withUnsafeBytes { Data($0) }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue)
        let space = try #require(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(CGImage(width: width, height: 1, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                                         space: space, bitmapInfo: info, provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        let mapped = try #require(HLGToneMap.map(image))
        let bytes = try #require(mapped.dataProvider?.data as Data?)
        #expect(Array(bytes[0..<3]) == [0, 0, 0])
        for grey in 1...4 { #expect(Array(bytes[(grey * 12)..<(grey * 12 + 3)]) == [255, 255, 255]) }
        #expect(Array(bytes[60..<63]) == [0, 0, 0])
    }

    @Test func pqWhiteStaysOnTheOldMapping() async throws {
        // PQ stays on forceSDR as before (203 nits comes out near 230); the HLG tone map would give about 214.
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("pq-white.mov")
        try await TestClip.writeFrames(20, width: 320, height: 180, fps: 10, hdr: true, pq: true, to: url) { _, buffer in
            TestClip.fillHLGWhites(buffer, white: 573, brighter: 637)
        }
        let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 2)
        let jpeg = try #require(moments.first?.frames.first)
        let white = try #require(TestClip.probe(jpeg, x: 0.25)).rgb
        #expect(abs(white.1 - 230) <= 4)
    }

    @Test func momentsWhoseFrameTimesCoincideEachKeepTheirPair() async throws {
        // 0...1.3 with two moments puts them at 0.3 and 0.8: the first one's second frame is the second one's first.
        try await withClip(TestClip.fourScenes) { url in
            let (_, moments) = try await VideoFrames.pull(url, range: 0...1.3, moments: 2)
            #expect(moments.count == 2)
            #expect(abs(moments[0].seconds - 0.3) < 0.01 && abs(moments[1].seconds - 0.8) < 0.01)
            #expect(moments.allSatisfy { $0.frames.count == 2 })
            #expect(moments.allSatisfy { $0.frames.allSatisfy { TestClip.sceneIndex($0) == 0 } })
        }
    }

    @Test func secondFrameTimesFollowTheLimits() {
        #expect(VideoFrames.secondTimes(first: 1, limit: 10) == [1.5, 1.2])
        #expect(VideoFrames.secondTimes(first: 1, limit: 1.3) == [1.3, 1.2])
        #expect(VideoFrames.secondTimes(first: 1, limit: 1.2) == [1.2])
        #expect(VideoFrames.secondTimes(first: 1, limit: 1.05).isEmpty)
    }

    @Test func messagesAreShort() {
        #expect(VideoError.unreadable.userMessage == "macOS can't open this video.")
        #expect(VideoError.noPicture.userMessage == "This file has no video in it.")
        #expect(VideoError.badRange.userMessage == "That part is outside the video.")
        #expect(VideoFrames.extensions == ["mp4", "m4v", "mov", "qt", "3gp", "avi", "mpg", "mpeg"])
    }

    /// Run by hand: `BISMUTH_SCAN_TIMING=1 swift test --filter denseScanTiming`. Times a full pull of 1080p30 clips with
    /// moving content and sparse keyframes, scanning exactly (every sample dense) and cheaply, to choose the limit.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_SCAN_TIMING"] != nil))
    func denseScanTiming() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (seconds, keyEvery) in [(30, 300), (60, 300), (120, 300), (240, 300), (60, 100_000), (120, 100_000)] {
            let url = dir.appendingPathComponent("t\(seconds)-\(keyEvery).mp4")
            try await TestClip.writeFrames(seconds * 30, width: 1920, height: 1080, fps: 30, keyFrameFrames: keyEvery,
                                           to: url) { i, buffer in
                TestClip.fillScrolling(buffer, frame: i, perFrame: 0.01)
            }
            for (name, limit) in [("dense", Double.infinity), ("cheap", 0.0)] {
                let began = ContinuousClock.now
                let (_, moments) = try await VideoFrames.pull(url, range: nil, moments: 16, denseScanLimit: limit)
                print("SCANTIME clip=\(seconds)s keyEvery=\(keyEvery) \(name) took=\(ContinuousClock.now - began) moments=\(moments.count)")
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Run by hand: `BISMUTH_LONG_VIDEO=1 swift test --filter twoHourClip`. Writes a two-hour 1080p clip with long
    /// keyframe gaps, then times the pull and prints peak memory.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LONG_VIDEO"] != nil))
    func twoHourClip() async throws {
        let dir = try TestClip.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("long.mp4")
        let colours = [TestClip.red, TestClip.green, TestClip.blue, TestClip.yellow]
        let scenes = (0..<24).map { TestClip.Scene(rgb: colours[$0 % 4], seconds: 300) }
        let wrote = ContinuousClock.now
        try await TestClip.write(scenes, width: 1920, height: 1080, fps: 0.2, keyFrameFrames: 100_000, to: url)
        print("LONGCLIP wrote in \(ContinuousClock.now - wrote)")
        let began = ContinuousClock.now
        let (info, moments) = try await VideoFrames.pull(url, range: nil, moments: 16)
        let took = ContinuousClock.now - began
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("LONGCLIP seconds=\(info.seconds) moments=\(moments.count) took=\(took) peakRSS=\(usage.ru_maxrss / 1_048_576) MB")
        #expect(moments.count == 16)
        #expect(took < .seconds(10))
    }
}
