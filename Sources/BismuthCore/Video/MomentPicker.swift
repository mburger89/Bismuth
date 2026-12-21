import Foundation

/// Decides where in a video to look, from how much neighbouring tiny frames differ. Pure arithmetic; no AVFoundation.
public enum MomentPicker {
    /// A neighbour difference at least this large can be a cut.
    static let cutFloor = 0.08
    /// A cut must also be this many times the median difference.
    static let cutRatio = 3.0
    /// No two moments are closer than this.
    static let minSpacing = 0.25
    /// A moment sits this long after its scene starts, or a quarter into a shorter scene.
    static let sceneOffset = 0.3

    /// `differences[i]` is how much sample i+1 differs from sample i (0...1), samples at `times`. Returns the time of
    /// the first sample of each new scene, in order.
    static func cuts(times: [Double], differences: [Double]) -> [Double] {
        let n = min(differences.count, times.count - 1)
        guard n >= 1 else { return [] }
        let valid = differences[..<n].filter { $0.isFinite }.sorted()
        guard !valid.isEmpty else { return [] }
        let median = valid.count % 2 == 1 ? valid[valid.count / 2] : (valid[valid.count / 2 - 1] + valid[valid.count / 2]) / 2
        let threshold = max(cutFloor, cutRatio * median)
        var found: [Double] = []
        for i in 0..<n where differences[i].isFinite && differences[i] >= threshold && times[i + 1].isFinite {
            found.append(times[i + 1])
        }
        return found
    }

    /// Up to `count` moments in `start...end`, sorted by time. Each scene (the stretch between cuts) gets one; with
    /// more scenes than `count` the longest win; spare moments go to the middle of the widest gap.
    static func moments(start: Double, end: Double, cuts: [Double], count: Int) -> [(seconds: Double, startsScene: Bool)] {
        guard start.isFinite, end.isFinite, end > start, count > 0 else { return [] }
        let inside = cuts.filter { $0.isFinite && $0 > start && $0 < end }.sorted()
        let bounds = [start] + inside + [end]
        var scenes: [(start: Double, length: Double)] = []
        for i in 0..<(bounds.count - 1) where bounds[i + 1] > bounds[i] {
            scenes.append((bounds[i], bounds[i + 1] - bounds[i]))
        }
        // Longest first, earlier first on ties; then back into time order.
        let chosen = scenes.enumerated().sorted { a, b in
            a.element.length != b.element.length ? a.element.length > b.element.length : a.offset < b.offset
        }.prefix(count).map(\.element).sorted { $0.start < $1.start }

        var result: [(seconds: Double, startsScene: Bool)] = []
        for scene in chosen {
            let t = scene.start + min(sceneOffset, scene.length / 4)
            if let last = result.last, t - last.seconds < minSpacing { continue }
            result.append((t, true))
        }

        while result.count < count {
            let points = [start] + result.map(\.seconds) + [end]
            var widest = 0
            for i in 0..<(points.count - 1) where points[i + 1] - points[i] > points[widest + 1] - points[widest] {
                widest = i
            }
            let gap = points[widest + 1] - points[widest]
            guard gap / 2 >= minSpacing else { break }
            let t = points[widest] + gap / 2
            let at = result.firstIndex { $0.seconds > t } ?? result.count
            result.insert((t, false), at: at)
        }
        return result
    }
}
