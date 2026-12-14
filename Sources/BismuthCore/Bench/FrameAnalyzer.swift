import Foundation

/// Frame statistics over one stretch of the run.
public struct FrameWindowStats: Sendable, Equatable {
    public var name: String
    public var startMs: Double
    public var endMs: Double
    public var frameCount: Int
    /// Frames whose build plus encode exceeds the refresh interval.
    public var overBudget: [FrameRecord]
    public var maxMs: Double
    public var p50Ms: Double
    public var p99Ms: Double
}

public struct FrameReport: Sendable, Equatable {
    public var refreshHz: Int
    public var budgetMs: Double
    public var startup: FrameWindowStats?
    /// One window per load (`loadStart` to the next `loadEnd`), in time order.
    public var loads: [FrameWindowStats]
    /// One window per reply (`replyStart`, the first token, to the next `replyEnd`), in time order.
    public var streams: [FrameWindowStats]
    /// Every load window pooled (idle gaps between them excluded); nil with no load.
    public var loadTotal: FrameWindowStats?
    /// Every streaming window pooled (idle gaps between replies excluded); nil with no reply.
    public var streamTotal: FrameWindowStats?
    /// The markers, for naming what a slow frame sits next to.
    public var markers: [FrameMarker]
    /// Frames the recorder's ring overwrote before the dump (their stretch of the run is missing).
    public var droppedFrames: Int
}

/// Reads a frame dump and reports, per window (startup, each model load, each reply), how many frames blew the display's refresh
/// interval, plus pooled totals over all loads and all replies. Startup runs from app start to the first load (else the first token); a
/// load from `loadStart` to the next `loadEnd`; a reply from the first token (`replyStart`) to the next `replyEnd`. A start with no end
/// runs to the last recorded frame or marker; a start inside an open window, and an end with no open start, are ignored.
public enum FrameAnalyzer {
    public static func analyze(_ dump: FrameTimingDump, refreshHz override: Int? = nil) -> FrameReport {
        let hz = override ?? (dump.refreshHz > 0 ? dump.refreshHz : 60)
        let budget = 1000.0 / Double(max(hz, 1))
        let markers = dump.markers.enumerated().sorted { ($0.element.tMs, $0.offset) < ($1.element.tMs, $1.offset) }.map(\.element)
        let endOfRun = max(dump.frames.map(\.tMs).max() ?? 0, markers.last?.tMs ?? 0)
        func frames(_ from: Double, _ to: Double, inclusiveEnd: Bool) -> [FrameRecord] {
            dump.frames.filter { $0.tMs >= from && (inclusiveEnd ? $0.tMs <= to : $0.tMs < to) }
        }
        func windows(_ name: String, start: String, end: String) -> (each: [FrameWindowStats], total: FrameWindowStats?) {
            var spans: [(Double, Double, Bool)] = []
            var open: Double?
            for mark in markers {
                if mark.name == start, open == nil { open = mark.tMs }
                if mark.name == end, let from = open { spans.append((from, mark.tMs, false)); open = nil }
            }
            if let from = open { spans.append((from, endOfRun, true)) }
            let each = spans.map { stats(name, frames($0.0, $0.1, inclusiveEnd: $0.2), $0.0, $0.1, budget) }
            guard let first = spans.first, let last = spans.last else { return ([], nil) }
            let pooled = spans.flatMap { frames($0.0, $0.1, inclusiveEnd: $0.2) }
            return (each, stats(name, pooled, first.0, last.1, budget))
        }
        let loadStart = markers.first { $0.name == FrameMarker.loadStart }?.tMs
        let replyStart = markers.first { $0.name == FrameMarker.replyStart }?.tMs
        var startup: FrameWindowStats?
        if let end = loadStart ?? replyStart { startup = stats("startup", frames(0, end, inclusiveEnd: false), 0, end, budget) }
        let loads = windows("load", start: FrameMarker.loadStart, end: FrameMarker.loadEnd)
        let streams = windows("streaming", start: FrameMarker.replyStart, end: FrameMarker.replyEnd)
        return FrameReport(refreshHz: hz, budgetMs: budget, startup: startup, loads: loads.each, streams: streams.each,
                           loadTotal: loads.total, streamTotal: streams.total, markers: markers, droppedFrames: dump.droppedFrames)
    }

    private static func stats(_ name: String, _ frames: [FrameRecord], _ from: Double, _ to: Double, _ budget: Double)
        -> FrameWindowStats {
        let totals = frames.map(\.totalMs).sorted()
        func percentile(_ p: Double) -> Double {
            guard !totals.isEmpty else { return 0 }
            let rank = Int((p * Double(totals.count)).rounded(.up))
            return totals[min(max(rank, 1), totals.count) - 1]
        }
        return FrameWindowStats(name: name, startMs: from, endMs: to, frameCount: frames.count,
                                overBudget: frames.filter { $0.totalMs > budget }, maxMs: totals.last ?? 0,
                                p50Ms: percentile(0.5), p99Ms: percentile(0.99))
    }

    /// Plain text: one line per window and per pooled total, then each over-budget frame with the markers around it.
    public static func format(_ report: FrameReport) -> String {
        func f(_ v: Double) -> String { String(format: "%.2f", v) }
        var lines = ["refresh \(report.refreshHz) Hz, budget \(f(report.budgetMs)) ms (build+encode)"]
        if report.droppedFrames > 0 { lines.append("WARNING: the ring dropped \(report.droppedFrames) frames before the dump") }
        var all: [FrameWindowStats] = []
        if let startup = report.startup { all.append(startup) }
        all += report.loads
        if report.loads.count > 1, let total = report.loadTotal { all.append(rename(total, "load (all)")) }
        all += report.streams
        if report.streams.count > 1, let total = report.streamTotal { all.append(rename(total, "streaming (all)")) }
        for w in all {
            let label = w.name == "streaming" || w.name == "load" ? "\(w.name) #\(ordinal(w, report))" : w.name
            lines.append("\(label): \(f(w.startMs))..\(f(w.endMs)) ms, frames \(w.frameCount), over budget \(w.overBudget.count), "
                + "max \(f(w.maxMs)) ms, p50 \(f(w.p50Ms)) ms, p99 \(f(w.p99Ms)) ms")
            for frame in w.overBudget {
                let before = report.markers.filter { $0.tMs <= frame.tMs }.last
                let after = report.markers.first { $0.tMs > frame.tMs }
                var near = ""
                if let before { near += " after \(before.name) +\(f(frame.tMs - before.tMs)) ms" }
                if let after { near += ", before \(after.name) in \(f(after.tMs - frame.tMs)) ms" }
                lines.append("  at \(f(frame.tMs)) ms: total \(f(frame.totalMs)) (build \(f(frame.buildMs)), encode \(f(frame.encodeMs)))"
                    + " kind \(frame.kind ?? "-")\(near)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func rename(_ w: FrameWindowStats, _ name: String) -> FrameWindowStats {
        var copy = w
        copy.name = name
        return copy
    }

    private static func ordinal(_ w: FrameWindowStats, _ report: FrameReport) -> Int {
        let list = w.name == "load" ? report.loads : report.streams
        return (list.firstIndex { $0.startMs == w.startMs } ?? 0) + 1
    }
}
