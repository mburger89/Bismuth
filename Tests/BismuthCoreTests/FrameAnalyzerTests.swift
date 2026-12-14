@testable import BismuthCore
import Foundation
import Testing

@Suite struct FrameAnalyzerTests {
    private func frame(_ t: Double, ms: Double) -> FrameRecord {
        FrameRecord(tMs: t, buildNs: UInt64(ms * 700_000), encodeNs: UInt64(ms * 300_000))
    }

    private var markers: [FrameMarker] {
        [FrameMarker(name: "windowShown", tMs: 0), FrameMarker(name: "loadStart", tMs: 100), FrameMarker(name: "loadEnd", tMs: 200),
         FrameMarker(name: "replyStart", tMs: 300), FrameMarker(name: "replyEnd", tMs: 400)]
    }

    @Test func splitsFramesIntoWindowsAndCountsOverBudget() throws {
        let frames = [frame(10, ms: 5), frame(50, ms: 30), frame(120, ms: 8), frame(150, ms: 60),
                      frame(310, ms: 4), frame(320, ms: 5), frame(330, ms: 20), frame(399, ms: 6), frame(450, ms: 90)]
        let report = FrameAnalyzer.analyze(FrameTimingDump(refreshHz: 60, frames: frames, markers: markers))
        #expect(abs(report.budgetMs - 16.667) < 0.01)
        let startup = try #require(report.startup)
        #expect(startup.frameCount == 2 && startup.overBudget.count == 1 && startup.maxMs == 30)
        let load = try #require(report.loads.first)
        #expect(load.frameCount == 2 && load.overBudget.first?.tMs == 150)
        let streaming = try #require(report.streams.first)
        #expect(streaming.frameCount == 4)
        #expect(streaming.overBudget.map(\.tMs) == [330])
        #expect(streaming.maxMs == 20)
        #expect(streaming.p50Ms == 5)
        #expect(streaming.p99Ms == 20)
    }

    @Test func budgetFollowsRefreshRate() throws {
        let dump = FrameTimingDump(refreshHz: 120, frames: [frame(310, ms: 10), frame(320, ms: 7)], markers: markers)
        let streaming = try #require(FrameAnalyzer.analyze(dump).streams.first)
        #expect(streaming.overBudget.count == 1)
        let slow = try #require(FrameAnalyzer.analyze(dump, refreshHz: 60).streams.first)
        #expect(slow.overBudget.isEmpty)
    }

    @Test func missingMarkersGiveNoWindow() {
        let report = FrameAnalyzer.analyze(FrameTimingDump(refreshHz: 60, frames: [frame(1, ms: 1)], markers: []))
        #expect(report.startup == nil && report.loads.isEmpty && report.streams.isEmpty && report.streamTotal == nil)
    }

    @Test func startupEndsAtFirstTokenWithoutALoad() throws {
        let marks = [FrameMarker(name: "replyStart", tMs: 50), FrameMarker(name: "replyEnd", tMs: 80)]
        let report = FrameAnalyzer.analyze(FrameTimingDump(refreshHz: 60, frames: [frame(10, ms: 2)], markers: marks))
        #expect(try #require(report.startup).frameCount == 1)
        #expect(report.loads.isEmpty)
    }

    @Test func dumpRoundTripsAndReadsTheOldFormat() throws {
        let dump = FrameTimingDump(refreshHz: 120, frames: [frame(1.5, ms: 3)], markers: markers)
        #expect(try FrameTimingDump.decode(dump.encode()) == dump)
        let old = Data(#"{"schemaVersion":1,"frames":[{"buildNs":5,"encodeNs":6}]}"#.utf8)
        let decoded = try FrameTimingDump.decode(old)
        #expect(decoded.refreshHz == 0 && decoded.markers.isEmpty && decoded.frames.first?.tMs == 0)
    }

    @Test func formatNamesTheNearestMarker() throws {
        let dump = FrameTimingDump(refreshHz: 60, frames: [frame(330, ms: 40)], markers: markers)
        let text = FrameAnalyzer.format(FrameAnalyzer.analyze(dump))
        #expect(text.contains("streaming #1:") && text.contains("after replyStart +30.00 ms") && text.contains("before replyEnd"))
    }

    private func marks(_ pairs: [(String, Double)]) -> [FrameMarker] { pairs.map { FrameMarker(name: $0.0, tMs: $0.1) } }

    @Test func twoRepliesGetOneWindowEachAndAPooledTotal() throws {
        let frames = [frame(110, ms: 4), frame(120, ms: 30), frame(250, ms: 90), frame(310, ms: 5), frame(320, ms: 6)]
        let dump = FrameTimingDump(refreshHz: 60, frames: frames, markers: marks([
            ("replyStart", 100), ("replyEnd", 200), ("replyStart", 300), ("replyEnd", 400)]))
        let report = FrameAnalyzer.analyze(dump)
        #expect(report.streams.map(\.frameCount) == [2, 2])
        #expect(report.streams.map(\.overBudget.count) == [1, 0])
        let total = try #require(report.streamTotal)
        #expect(total.frameCount == 4)
        #expect(total.overBudget.count == 1)
        #expect(total.p50Ms == 5)
        #expect(total.maxMs == 30)
    }

    @Test func replyWithoutEndRunsToTheLastFrame() throws {
        let dump = FrameTimingDump(refreshHz: 60, frames: [frame(10, ms: 1), frame(60, ms: 2), frame(90, ms: 3)],
                                   markers: marks([("replyStart", 50)]))
        let stream = try #require(FrameAnalyzer.analyze(dump).streams.first)
        #expect(stream.frameCount == 2 && stream.endMs == 90)
    }

    @Test func nestedAndOutOfOrderMarkersPairSanely() throws {
        // Unsorted input, a stray end first, a start inside an open reply, then the end.
        let dump = FrameTimingDump(refreshHz: 60, frames: [frame(15, ms: 1), frame(30, ms: 1), frame(70, ms: 1), frame(95, ms: 1)],
                                   markers: marks([("replyEnd", 90), ("replyStart", 60), ("replyEnd", 10), ("replyStart", 20)]))
        let report = FrameAnalyzer.analyze(dump)
        // Sorted: end 10 (ignored), start 20, start 60 (ignored, nested), end 90.
        #expect(report.streams.count == 1)
        #expect(report.streams[0].startMs == 20 && report.streams[0].endMs == 90 && report.streams[0].frameCount == 2)
    }

    @Test func twoLoadsAreSeparateWindows() {
        let dump = FrameTimingDump(refreshHz: 60, frames: [frame(15, ms: 1), frame(120, ms: 1)], markers: marks([
            ("loadStart", 10), ("loadEnd", 20), ("loadStart", 100), ("loadEnd", 150)]))
        let report = FrameAnalyzer.analyze(dump)
        #expect(report.loads.map(\.frameCount) == [1, 1] && report.loadTotal?.frameCount == 2)
    }

    @Test func droppedFramesSurviveTheRoundTripAndShowInTheReport() throws {
        let dump = FrameTimingDump(refreshHz: 60, frames: [frame(1, ms: 1)], markers: [], droppedFrames: 12)
        #expect(try FrameTimingDump.decode(dump.encode()).droppedFrames == 12)
        #expect(FrameAnalyzer.format(FrameAnalyzer.analyze(dump)).contains("dropped 12 frames"))
    }
}
