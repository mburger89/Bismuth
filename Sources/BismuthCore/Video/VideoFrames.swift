import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Why a video could not give frames.
public enum VideoError: Error, Equatable, Sendable, LocalizedError {
    case unreadable
    case noPicture
    case badRange

    /// The line shown to the person (and returned to the model).
    public var userMessage: String {
        switch self {
        case .unreadable: "macOS can't open this video."
        case .noPicture: "This file has no video in it."
        case .badRange: "That part is outside the video."
        }
    }

    public var errorDescription: String? { userMessage }
}

/// What a video is: its length and its upright size in pixels.
public struct VideoInfo: Sendable, Equatable {
    public var seconds: Double
    public var width: Int
    public var height: Int
}

/// One moment of a video: one or two JPEGs, the second `pairGap` after the first.
public struct PulledMoment: Sendable {
    public var seconds: Double
    /// True when a new scene begins just before this moment.
    public var startsScene: Bool
    public var frames: [Data]
}

/// Pulls labelled frames out of a video file with AVFoundation. The file is only read. Nothing here runs until a
/// video is opened.
public enum VideoFrames {
    /// File extensions a dropped file is read as a video for.
    public static let extensions: Set<String> = ["mp4", "m4v", "mov", "qt", "3gp", "avi", "mpg", "mpeg"]
    /// The longest side of a pulled frame, in pixels.
    public static let longestSide = 896
    public static let maxMoments = 32
    /// How far after a moment its second frame is taken.
    public static let pairGap = 0.5

    private static let jpegQuality = 0.85
    private static let tinySide = 64
    private static let maxSamples = 256
    private static let samplesPerSecond = 4.0
    /// How far the generator may move a chosen frame to a cheaper one.
    private static let chosenTolerance = 0.1
    /// A pair whose frames differ this much (mean absolute RGB over an 8x8 grid) is across a cut.
    private static let pairCutDifference = MomentPicker.cutFloor
    private static let minPairGap = 0.1

    // MARK: guarded numbers (a damaged file can claim any length or size)

    /// The longest time taken at face value, about 31 years.
    private static let maxSeconds = 1e9
    private static let maxPixels = 1 << 20
    /// The longest span scanned with every sample decoded exactly (see `findCuts`).
    static let denseScanLimit = 240.0
    /// The second try for a pair that moved too much to match at `pairGap`.
    private static let retryGap = 0.2

    /// How many tiny frames to look at over `span` seconds.
    static func sampleCount(span: Double) -> Int {
        guard span > 0 else { return 0 }  // false for NaN too
        return Int(min(Double(maxSamples), span * samplesPerSecond))
    }

    /// A pixel count from a size that may be NaN, negative or huge.
    static func pixels(_ value: Double) -> Int {
        guard value > 0 else { return 0 }
        return Int(min(value, Double(maxPixels)).rounded())
    }

    /// A time that cannot overflow `CMTime`: NaN and negatives become 0, huge values are capped.
    static func cmTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds > 0 ? min(seconds, maxSeconds) : 0, preferredTimescale: 600)
    }

    /// Where a moment's second frame may come from, in the order tried: `pairGap` after the first, then
    /// `retryGap`, each cut off at `limit`, each at least `minPairGap` away, none the same as the one before.
    static func secondTimes(first: Double, limit: Double) -> [Double] {
        var out: [Double] = []
        for gap in [pairGap, retryGap] {
            let t = min(first + gap, limit)
            if t - first >= minPairGap, t != out.last { out.append(t) }
        }
        return out
    }

    // MARK: opening

    private struct Opened {
        var asset: AVURLAsset
        var info: VideoInfo
        /// True when the video track's transfer function is HLG (this includes iPhone Dolby Vision 8.4, tagged HLG).
        var isHLG: Bool
    }

    private static func open(_ url: URL) async throws(VideoError) -> Opened {
        // A reference movie must not pull its media from other files: that would get past the folder rules.
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey:
            AVAssetReferenceRestrictions.forbidAll.rawValue])
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration)
            guard let track = tracks.first else { throw VideoError.noPicture }
            let (size, transform, span) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
            let hlg = isHLG(try? await track.load(.formatDescriptions))
            let upright = CGRect(origin: .zero, size: size).applying(transform)
            var seconds = duration.seconds
            if !(seconds > 0) || seconds.isInfinite { seconds = span.duration.seconds }
            if !(seconds >= 0) { seconds = 0 }
            seconds = min(seconds, maxSeconds)
            let w = pixels(abs(upright.width)), h = pixels(abs(upright.height))
            guard w > 0, h > 0 else { throw VideoError.noPicture }
            return Opened(asset: asset, info: VideoInfo(seconds: seconds, width: w, height: h), isHLG: hlg)
        } catch let error as VideoError {
            throw error
        } catch {
            throw .unreadable
        }
    }

    /// True when a track's format descriptions say the transfer function is HLG.
    static func isHLG(_ descriptions: [CMFormatDescription]?) -> Bool {
        descriptions?.contains {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        } ?? false
    }

    /// Length and upright size of the video at `url`.
    public static func info(_ url: URL) async throws(VideoError) -> VideoInfo {
        try await open(url).info
    }

    // MARK: pulling

    /// Picks up to `moments` moments in `range` (the whole video when nil) and pulls their frames. Runs off the
    /// caller's actor and stops when the task is cancelled.
    public static func pull(_ url: URL, range: ClosedRange<Double>?, moments: Int) async throws
        -> (info: VideoInfo, moments: [PulledMoment]) {
        try await pull(url, range: range, moments: moments, denseScanLimit: denseScanLimit)
    }

    /// `denseScanLimit`: spans up to this many seconds are scanned with exact frames (see `findCuts`).
    static func pull(_ url: URL, range: ClosedRange<Double>?, moments: Int, denseScanLimit: Double) async throws
        -> (info: VideoInfo, moments: [PulledMoment]) {
        try Task.checkCancellation()
        let opened: Opened
        do { opened = try await open(url) } catch {
            try Task.checkCancellation()
            throw error
        }
        let info = opened.info
        let start: Double
        var end: Double
        if let range {
            guard range.lowerBound.isFinite, range.upperBound.isFinite, range.lowerBound >= 0,
                  range.lowerBound < max(info.seconds, 0.001) else { throw VideoError.badRange }
            start = range.lowerBound
            end = min(range.upperBound, info.seconds)
        } else {
            start = 0
            end = info.seconds
        }
        // A one-frame video or a zero-length range still has one picture to give.
        end = max(end, start + 0.04)
        let lastTime = max(0, info.seconds - 0.001)
        let count = min(max(moments, 1), maxMoments)

        let cuts = try await findCuts(opened.asset, start: start, end: end, denseScanLimit: denseScanLimit)
        try Task.checkCancellation()
        let chosen = MomentPicker.moments(start: start, end: end, cuts: cuts, count: count)

        // Every frame is asked for in sorted batches: the decoder then runs through the video once instead of
        // starting again from a keyframe for each frame.
        struct Plan {
            var first: Double
            var startsScene: Bool
            var seconds: [Double]
        }
        let plans: [Plan] = chosen.map { moment in
            let first = min(moment.seconds, lastTime)
            var limit = min(end, lastTime)
            if let cut = cuts.first(where: { $0 > first }) { limit = min(limit, cut - 0.05) }
            return Plan(first: first, startsScene: moment.startsScene, seconds: secondTimes(first: first, limit: limit))
        }
        let generator = Generator(opened.asset, side: longestSide, tolerance: chosenTolerance, toneMapHLG: opened.isHLG)
        var frames = try await generator.frames(at: plans.flatMap { [$0.first] + $0.seconds.prefix(1) })
        func key(_ t: Double) -> CMTimeValue { cmTime(t).value }
        // Moments whose first try was rejected get one more, at the shorter gap.
        var retries: [Double] = []
        for plan in plans {
            guard let a = frames[key(plan.first)], a.jpeg != nil, a.grid != nil, plan.seconds.count > 1 else { continue }
            if !matches(a, frames[key(plan.seconds[0])]) { retries.append(plan.seconds[1]) }
        }
        if !retries.isEmpty {
            frames.merge(try await generator.frames(at: retries), uniquingKeysWith: { old, _ in old })
        }
        var pulled: [PulledMoment] = []
        for plan in plans {
            guard let a = frames[key(plan.first)], let jpegA = a.jpeg else { continue }
            var out = [jpegA]
            if a.grid != nil {
                for second in plan.seconds {
                    guard let b = frames[key(second)], matches(a, b) else { continue }
                    if let jpegB = b.jpeg { out.append(jpegB) }
                    break
                }
            }
            pulled.append(PulledMoment(seconds: plan.first, startsScene: plan.startsScene, frames: out))
        }
        try Task.checkCancellation()
        guard !pulled.isEmpty else { throw VideoError.unreadable }
        return (info, pulled)
    }

    /// One pulled frame, already encoded and squeezed to a grid so the picture itself is not kept.
    struct Frame {
        var jpeg: Data?
        var grid: [UInt8]?
        var actual: CMTime
    }

    /// True when `b` is a different frame from `a` and close enough to it that no cut lies between.
    private static func matches(_ a: Frame, _ b: Frame?) -> Bool {
        guard let b, b.actual != a.actual, let gridA = a.grid, let gridB = b.grid else { return false }
        return meanDifference(gridA, gridB) < pairCutDifference
    }

    // MARK: scene cuts

    /// Looks at up to 256 evenly spaced tiny frames and returns where scenes begin. Up to `denseScanLimit` seconds
    /// each sample may be any frame within half a step, so a clip with few keyframes still shows its changes
    /// (taking the cheapest frame would return the one keyframe for every sample). Longer spans take the cheapest
    /// frame, which keeps a long video fast.
    private static func findCuts(_ asset: AVURLAsset, start: Double, end: Double, denseScanLimit: Double) async throws
        -> [Double] {
        let span = end - start
        let n = sampleCount(span: span)
        guard n >= 2 else { return [] }
        let step = span / Double(n)
        let times = (0..<n).map { start + (Double($0) + 0.5) * step }
        let generator = Generator(asset, side: tinySide, tolerance: span <= denseScanLimit ? step / 2 : .infinity)
        let grids = try await generator.grids(at: times)
        var differences: [Double] = []
        for i in 0..<(n - 1) {
            if let a = grids[i], let b = grids[i + 1] { differences.append(meanDifference(a, b)) } else {
                differences.append(.nan)
            }
        }
        return MomentPicker.cuts(times: times, differences: differences)
    }

    /// Mean absolute difference of two 8x8 grids, 0...1.
    static func meanDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .nan }
        var total = 0
        for i in 0..<a.count { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count) / 255
    }

    /// The picture squeezed to 8x8 RGB (192 bytes).
    static func grid(of image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: raw.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        guard drawn else { return nil }
        var rgb: [UInt8] = []
        rgb.reserveCapacity(192)
        for i in stride(from: 0, to: pixels.count, by: 4) { rgb += [pixels[i], pixels[i + 1], pixels[i + 2]] }
        return rgb
    }

    // MARK: frame generator

    /// Owns one `AVAssetImageGenerator`. Only one call is in flight at a time.
    private final class Generator: @unchecked Sendable {
        private let generator: AVAssetImageGenerator
        /// True for pulled frames of an HLG video: they come in their own range and `HLGToneMap` maps them.
        private let toneMapHLG: Bool
        private let makeSDR: () -> AVAssetImageGenerator
        /// A `.forceSDR` generator, made only if an HLG frame could not be mapped.
        private var fallback: AVAssetImageGenerator?

        /// `tolerance` in seconds either side of each requested time; `.infinity` takes the cheapest frame.
        /// `toneMapHLG`: keep the video's own range and map it to SDR ourselves (HLG videos only, macOS 15 and later).
        init(_ asset: AVAsset, side: Int, tolerance: Double, toneMapHLG: Bool = false) {
            let t = tolerance.isInfinite ? CMTime.positiveInfinity : VideoFrames.cmTime(tolerance)
            func make(hdr: Bool) -> AVAssetImageGenerator {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: side, height: side)
                if #available(macOS 15, *) { generator.dynamicRangePolicy = hdr ? .matchSource : .forceSDR }
                generator.requestedTimeToleranceBefore = t
                generator.requestedTimeToleranceAfter = t
                return generator
            }
            if #available(macOS 15, *) { self.toneMapHLG = toneMapHLG } else { self.toneMapHLG = false }
            generator = make(hdr: self.toneMapHLG)
            makeSDR = { make(hdr: false) }
        }

        /// 8x8 grids by sample index; a frame that failed to decode is missing.
        func grids(at times: [Double]) async throws -> [Int: [UInt8]] {
            let requested = times.map(VideoFrames.cmTime)
            var index: [CMTimeValue: Int] = [:]
            for (i, t) in requested.enumerated() { index[t.value] = i }
            var out: [Int: [UInt8]] = [:]
            try await withTaskCancellationHandler {
                for await result in generator.images(for: requested) {
                    try Task.checkCancellation()
                    if case let .success(requestedTime, image, _) = result, let i = index[requestedTime.value] {
                        out[i] = VideoFrames.grid(of: image)
                    }
                }
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            try Task.checkCancellation()
            return out
        }

        /// Pulls the frames at `times` (each time once, in time order, in one request) and encodes each as it
        /// arrives. A frame that fails to decode is missing from the result.
        func frames(at times: [Double]) async throws -> [CMTimeValue: Frame] {
            var byValue: [CMTimeValue: CMTime] = [:]
            for t in times { let c = VideoFrames.cmTime(t); byValue[c.value] = c }
            let requested = byValue.values.sorted { $0.value < $1.value }
            guard !requested.isEmpty else { return [:] }
            var out: [CMTimeValue: Frame] = [:]
            var unmapped: [CMTime] = []
            try await withTaskCancellationHandler {
                for await result in generator.images(for: requested) {
                    try Task.checkCancellation()
                    guard case let .success(requestedTime, source, actualTime) = result else { continue }
                    if toneMapHLG {
                        guard let image = HLGToneMap.map(source) else { unmapped.append(requestedTime); continue }
                        out[requestedTime.value] = Frame(jpeg: VideoFrames.jpeg(image), grid: VideoFrames.grid(of: image),
                                                         actual: actualTime)
                    } else {
                        out[requestedTime.value] = Frame(jpeg: VideoFrames.jpeg(source), grid: VideoFrames.grid(of: source),
                                                         actual: actualTime)
                    }
                }
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            // An HLG frame we could not map is asked for again as an ordinary SDR frame, never used unmapped.
            for time in unmapped {
                try Task.checkCancellation()
                let sdr = fallback ?? makeSDR()
                fallback = sdr
                if let (image, actual) = try? await sdr.image(at: time) {
                    out[time.value] = Frame(jpeg: VideoFrames.jpeg(image), grid: VideoFrames.grid(of: image), actual: actual)
                }
            }
            try Task.checkCancellation()
            return out
        }
    }

    /// JPEG bytes in 8-bit sRGB at quality 0.85. A frame in any other colour space (wide gamut, HDR) is redrawn
    /// in sRGB first; frames are at most `longestSide` wide, so the copy is small.
    static func jpeg(_ image: CGImage) -> Data? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var source = image
        if image.colorSpace?.name != srgb.name || image.bitsPerComponent != 8 {
            guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let redrawn = ctx.makeImage() else { return nil }
            source = redrawn
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, source, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
