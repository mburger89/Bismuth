import Foundation

/// Which moments of a video go to the model, at what size, and what they cost. Everything here is a function of the
/// clip, its size, the context length and the engine's kind of costs, never of counts the engine measured: the same clip
/// must send the same frames every turn, or the engine's prompt cache is lost.
public enum ClipPolicy {
    /// Longest sides tried, largest first.
    static let sides = [896, 640, 448]
    /// Fewest moments a larger side must still fit before it is taken.
    static let wantedMoments = 8
    /// Tokens for the time written before a moment.
    public static let timeTokens = 10
    /// A clip may use this share of the context: a quarter.
    static func budget(contextLength: Int) -> Int { max(0, contextLength / 4) }

    /// Tokens one moment's frame costs at `side`, before its time. An engine that merges the two frames of a moment (Qwen)
    /// counts the one frame on a grid rounded to whole tokens, with no projector minimum. Any other engine takes the first
    /// frame as a picture: partial patches count whole, plus 4, cut at the engine's picture maximum and never below the projector's minimum.
    public static func frameTokens(width: Int, height: Int, longestSide: Int, costs: ImageCosts) -> Int {
        let probe = ImageAttachment(name: "", file: "", pixelWidth: width, pixelHeight: height, byteCount: 0)
        if costs.mergesVideoFrames == true {
            let (w, h) = ImagePolicy.scaledSize(probe, longestSide: longestSide)
            let p = max(1, costs.tokenPixels)
            func cells(_ v: Int) -> Int { max(1, (v + p / 2) / p) }
            return cells(w) * cells(h)
        }
        return max(ImagePolicy.estimatedTokens(probe, longestSide: longestSide, tokenPixels: costs.tokenPixels, maximum: costs.maximum), costs.minimum)
    }

    /// What a moment costs: its frame and its time.
    static func momentTokens(width: Int, height: Int, longestSide: Int, costs: ImageCosts) -> Int {
        frameTokens(width: width, height: height, longestSide: longestSide, costs: costs) + timeTokens
    }

    /// Which moments go (indices into `clip.moments`, ascending), and the longest side their frames are scaled to.
    /// A quarter of the context is the budget. Sides 896, 640 and 448 are tried in that order; the first where at least
    /// `min(8, moments.count)` moments fit wins. If none does, 448 with as many as fit, and at least one. When some must
    /// go, scene starts stay first (longest scenes first), then the widest gaps are filled.
    /// `budget` is what this clip may use; a quarter of the context when nil. A message with several videos gives each a
    /// smaller one (``ImagePolicy/clipBudgets(for:contextLength:costs:)``).
    public static func plan(_ clip: VideoClip, width: Int, height: Int, contextLength: Int,
                            costs: ImageCosts, budget: Int? = nil) -> (moments: [Int], longestSide: Int) {
        let count = clip.moments.count
        guard count > 0 else { return ([], sides[0]) }
        let budget = budget ?? Self.budget(contextLength: contextLength)
        let wanted = min(wantedMoments, count)
        func capacity(_ side: Int) -> Int {
            min(count, budget / max(1, momentTokens(width: width, height: height, longestSide: side, costs: costs)))
        }
        var side = sides[sides.count - 1]
        var fit = max(1, capacity(side))
        for candidate in sides where capacity(candidate) >= wanted {
            side = candidate
            fit = capacity(candidate)
            break
        }
        return (choose(fit, from: clip), side)
    }

    /// The size a tool's video is planned at when its clip does not say: 16:9 at the frames' longest side.
    static let fallbackSize = (width: 896, height: 504)

    /// The upright size of a tool's video: the clip's own, or the fallback. Pricing and resolving both start from here.
    public static func size(of clip: VideoClip) -> (width: Int, height: Int) {
        guard let w = clip.pixelWidth, let h = clip.pixelHeight, w > 0, h > 0 else { return fallbackSize }
        return (w, h)
    }

    /// The plan for a clip a tool carries (`watch_video`): the same as `plan` at the clip's own size. The one place both its
    /// price (`ImagePolicy.blockCost`) and the frames that are sent are worked out from.
    public static func toolPlan(_ clip: VideoClip, contextLength: Int, costs: ImageCosts) -> (moments: [Int], longestSide: Int) {
        let size = size(of: clip)
        return plan(clip, width: size.width, height: size.height, contextLength: contextLength, costs: costs)
    }

    /// `limit` indices of `clip.moments`: all of them when they fit.
    static func choose(_ limit: Int, from clip: VideoClip) -> [Int] {
        let moments = clip.moments
        if limit >= moments.count { return Array(moments.indices) }
        let starts = moments.indices.filter { moments[$0].startsScene }
        if starts.count <= 1 {
            // No cuts to keep (the first moment of every video is marked as a scene start, so a video with no cuts has
            // exactly one): the middle of each of `limit` equal stretches.
            return (0..<limit).map { moments.count * (2 * $0 + 1) / (2 * limit) }
        }
        func sceneLength(_ i: Int) -> Double {
            let next = starts.first { $0 > i }.map { moments[$0].seconds } ?? max(clip.end, moments[i].seconds)
            return next - moments[i].seconds
        }
        var chosen: [Int]
        if starts.count > limit {
            chosen = Array(starts.sorted {
                let a = sceneLength($0), b = sceneLength($1)
                return a != b ? a > b : $0 < $1
            }.prefix(limit))
        } else {
            chosen = starts
        }
        while chosen.count < limit {
            var best: (index: Int, gap: Double)?
            for i in moments.indices where !chosen.contains(i) {
                let gap = chosen.map { abs(moments[$0].seconds - moments[i].seconds) }.min() ?? 0
                if best.map({ gap > $0.gap }) ?? true { best = (i, gap) }
            }
            guard let best else { break }
            chosen.append(best.index)
        }
        return chosen.sorted()
    }

    /// `m:ss`, or `h:mm:ss` from an hour on.
    public static func timeText(_ seconds: Double) -> String {
        let total = Int((seconds.isFinite ? max(0, seconds) : 0).rounded())
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// The line for a video that goes as frames.
    public static func shownLine(name: String, clip: VideoClip, moments: Int) -> String {
        "[Video \"\(name)\", \(timeText(clip.seconds)), \(moments) frames from \(timeText(clip.start)) to \(timeText(clip.end)).]"
    }

    /// The line for a video that does not go as frames.
    public static func earlierLine(name: String, clip: VideoClip) -> String {
        "[Earlier video \"\(name)\", \(timeText(clip.seconds)), not shown.]"
    }

    /// The line that stands in a `watch_video` result whose frames are not sent.
    public static let earlierFramesLine = "[Earlier video frames, not shown.]"

    /// The line for a model that cannot see.
    public static func blindLine(name: String, clip: VideoClip) -> String {
        "[Video \"\(name)\", \(timeText(clip.seconds)). This model can't see it.]"
    }
}
