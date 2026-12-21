import Foundation
import Testing
@testable import BismuthCore

@Suite struct MomentPickerTests {
    private func spread(_ m: [(seconds: Double, startsScene: Bool)]) -> [Double] { m.map(\.seconds) }

    @Test func fourScenesGetOneMomentEachWithEightInTotal() {
        let moments = MomentPicker.moments(start: 0, end: 12, cuts: [3, 6, 9], count: 8)
        #expect(moments.count == 8)
        for (lo, hi) in [(0.0, 3.0), (3, 6), (6, 9), (9, 12)] {
            #expect(moments.contains { $0.startsScene && $0.seconds >= lo && $0.seconds < hi })
        }
        #expect(moments.filter(\.startsScene).count == 4)
        #expect(spread(moments) == spread(moments).sorted())
    }

    @Test func sceneMomentSitsThreeTenthsAfterTheCut() {
        let moments = MomentPicker.moments(start: 0, end: 12, cuts: [3, 6, 9], count: 4)
        #expect(spread(moments).map { ($0 * 10).rounded() / 10 } == [0.3, 3.3, 6.3, 9.3])
    }

    @Test func noCutsSpreadsEvenly() throws {
        let moments = MomentPicker.moments(start: 0, end: 16, cuts: [], count: 8)
        #expect(moments.count == 8)
        let times = spread(moments)
        let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
        #expect(gaps.allSatisfy { $0 > 1 && $0 < 4 })
    }

    @Test func manyScenesKeepTheLongest() {
        // 40 scenes; the 8 at indices 5, 10, ..., 40 are 2 s long, the rest 1 s.
        var cuts: [Double] = []
        var t = 0.0
        var longStarts: [Double] = []
        for i in 0..<40 {
            let long = (i + 1) % 5 == 0
            if long { longStarts.append(t) }
            t += long ? 2 : 1
            if i < 39 { cuts.append(t) }
        }
        let moments = MomentPicker.moments(start: 0, end: t, cuts: cuts, count: 8)
        #expect(moments.count == 8)
        #expect(moments.allSatisfy { $0.startsScene })
        for (m, s) in zip(moments, longStarts) { #expect(m.seconds >= s && m.seconds < s + 2) }
    }

    @Test func aShortRangeGivesOneMoment() {
        let moments = MomentPicker.moments(start: 5, end: 5.2, cuts: [], count: 8)
        #expect(moments.count == 1)
        #expect(moments.first.map { $0.seconds >= 5 && $0.seconds <= 5.2 } == true)
    }

    @Test func momentsAreNeverCloserThanAQuarterSecond() {
        let moments = MomentPicker.moments(start: 0, end: 3, cuts: [0.5, 0.6, 0.7, 1.0], count: 32)
        let times = spread(moments)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 - $0 >= 0.25 - 1e-9 })
        #expect(times.count < 32)
    }

    @Test func sameInputSameOutput() {
        let a = MomentPicker.moments(start: 1, end: 40, cuts: [10, 20, 30], count: 9)
        let b = MomentPicker.moments(start: 1, end: 40, cuts: [10, 20, 30], count: 9)
        #expect(a.map(\.seconds) == b.map(\.seconds))
        #expect(a.map(\.startsScene) == b.map(\.startsScene))
    }

    @Test func oddInputDoesNotTrap() {
        #expect(MomentPicker.moments(start: .nan, end: 5, cuts: [], count: 4).isEmpty)
        #expect(MomentPicker.moments(start: 0, end: .infinity, cuts: [], count: 4).isEmpty)
        #expect(MomentPicker.moments(start: 5, end: 5, cuts: [], count: 4).isEmpty)
        #expect(MomentPicker.moments(start: 0, end: 5, cuts: [.nan, 99, -1], count: 0).isEmpty)
        #expect(MomentPicker.moments(start: 0, end: 5, cuts: [.nan, 99, -1], count: 3).count == 3)
        #expect(MomentPicker.cuts(times: [], differences: []).isEmpty)
        #expect(MomentPicker.cuts(times: [1], differences: []).isEmpty)
        #expect(MomentPicker.cuts(times: [1, 2], differences: [.nan]).isEmpty)
        #expect(MomentPicker.cuts(times: [1, 2, 3, 4, 5], differences: [0, 0, 0.5]) == [4])
        #expect(MomentPicker.cuts(times: [1], differences: [0.5, 0.5]).isEmpty)
    }

    @Test func cutNeedsTheFloorAndThreeTimesTheMedian() {
        let times = (0..<8).map(Double.init)
        // Quiet video: a 0.5 jump is a cut, a 0.05 wobble is not.
        #expect(MomentPicker.cuts(times: times, differences: [0, 0.05, 0, 0.5, 0, 0, 0]) == [4])
        // Busy video (median 0.1): 0.25 is below 3x, 0.4 is above.
        #expect(MomentPicker.cuts(times: times, differences: [0.1, 0.1, 0.25, 0.1, 0.4, 0.1, 0.1]) == [5])
        // Under the floor never counts, even at many times the median.
        #expect(MomentPicker.cuts(times: times, differences: [0, 0, 0, 0.07, 0, 0, 0]).isEmpty)
    }
}
