import Foundation
import Testing
@testable import BismuthEngine

/// SplitMix64, so a simulation runs the same way every time.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A model and drafter: the share of right guesses at each depth, and the milliseconds a round of each count costs.
private struct Table {
    var name: String
    var right: [Double]
    var cost: [Double]

    private static let small = [21.5, 29, 35.5, 43, 50, 57, 64, 71]
    private static let large = [104.0, 120, 138, 155, 172, 189, 206, 223]
    static let prose = Table(name: "3.6 prose", right: flat(0.60), cost: small)
    static let harder = Table(name: "3.6 prose harder", right: flat(0.5), cost: small)
    static let code = Table(name: "3.6 code", right: [0.88, 0.87, 0.86, 0.85, 0.84, 0.83, 0.82], cost: small)
    static let largeProse = Table(name: "3.8 prose", right: [0.62, 0.62, 0.60, 0.60, 0.60, 0.60, 0.60], cost: large)
    static let largeCode = Table(name: "3.8 code", right: [0.88, 0.87, 0.86, 0.85, 0.84, 0.83, 0.82], cost: large)
    static let useless = Table(name: "useless", right: flat(0.1), cost: small)
    private static func flat(_ share: Double) -> [Double] { Array(repeating: share, count: 7) }
    static let all = [prose, harder, code, largeProse, largeCode, useless]

    // Measured (2026-12-23, llama.cpp b13468): a round's milliseconds and the share of right guesses at each depth, the
    // latter given the ones before it were right. Qwen3.8 27B by kind of text, and a mixture-of-experts model, whose
    // best count is 2 or 3.
    private static let measured = [105.3, 139.5, 150.6, 156.8, 166.8, 179.0, 188.5, 198.9]
    private static let experts = [21.5, 29, 35.5, 43, 50, 57, 64, 71]
    static let toolCall = Table(name: "3.8 tool call", right: [0.978, 0.960, 0.949, 0.951, 0.947, 0.916, 0.927], cost: measured)
    static let data = Table(name: "3.8 data", right: [0.968, 0.931, 0.911, 0.915, 0.901, 0.873, 0.882], cost: measured)
    static let editing = Table(name: "3.8 editing", right: [0.952, 0.936, 0.893, 0.871, 0.853, 0.822, 0.848], cost: measured)
    static let longCode = Table(name: "3.8 long code", right: [0.917, 0.871, 0.847, 0.840, 0.814, 0.827, 0.802], cost: measured)
    static let explanation = Table(name: "3.8 explanation", right: [0.796, 0.655, 0.583, 0.484, 0.497, 0.479, 0.629],
                                   cost: measured)
    static let story = Table(name: "3.8 story", right: [0.722, 0.530, 0.467, 0.430, 0.338, 0.231, 0.05], cost: measured)
    static let expertProse = Table(name: "experts prose", right: [0.60, 0.55, 0.50, 0.45, 0.40, 0.35, 0.30], cost: experts)
    static let expertCode = Table(name: "experts code", right: [0.85, 0.80, 0.70, 0.60, 0.50, 0.45, 0.40], cost: experts)
    static let deep = [toolCall, data, editing, longCode, explanation, story, expertProse, expertCode]

    /// A round of `count` guesses, with 3 % noise in its cost.
    func round(_ count: Int, _ random: inout Seeded) -> (tokens: Int, milliseconds: Double) {
        var right = 0
        while right < count, Double.random(in: 0..<1, using: &random) < self.right[right] { right += 1 }
        let gauss = (-2 * log(Double.random(in: Double.ulpOfOne..<1, using: &random))).squareRoot()
            * cos(2 * .pi * Double.random(in: 0..<1, using: &random))
        return (right + 1, cost[count] * (1 + 0.03 * gauss))
    }
}

struct DraftPlannerTests {
    /// Plays rounds at whatever count the planner asks for and returns those counts.
    /// A round's tokens are whole, so the fraction carries into the next round.
    @discardableResult
    private func drive(_ planner: inout DraftPlanner, rounds: Int,
                       tokens: (Int) -> Double, milliseconds: (Int) -> Double) -> [Int] {
        var carry = 0.0
        return (0..<rounds).map { _ in
            let count = planner.next
            carry += tokens(count)
            let whole = Int(carry)
            carry -= Double(whole)
            planner.record(count: count, tokens: whole, milliseconds: milliseconds(count))
            return count
        }
    }

    /// Plays `rounds` of a table at whatever count the planner asks for.
    private func play(_ planner: inout DraftPlanner, _ table: Table, rounds: Int, random: inout Seeded) {
        for _ in 0..<rounds {
            let count = planner.next
            let round = table.round(count, &random)
            planner.record(count: count, tokens: round.tokens, milliseconds: round.milliseconds)
        }
    }

    /// Tokens a second over a 32-token warm-up and three 200-token replies, over 200 seeds, with a fresh planner each.
    private func rate(_ table: Table, fixed: Int? = nil) -> Double {
        var tokens = 0
        var milliseconds = 0.0
        for seed in 0..<200 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            for length in [32, 200, 200, 200] {
                var got = 0
                while got < length {
                    let count = fixed ?? planner.next
                    let round = table.round(count, &random)
                    planner.record(count: count, tokens: round.tokens, milliseconds: round.milliseconds)
                    got += round.tokens
                    milliseconds += round.milliseconds
                }
                tokens += got
            }
        }
        return Double(tokens) / milliseconds * 1000
    }

    @Test(arguments: 0..<6) func comesCloseToTheBestFixedCount(table: Int) {
        let table = Table.all[table]
        let fixed = (0...DraftPlanner.maximum).map { rate(table, fixed: $0) }
        let planned = rate(table)
        // For useless guesses the best is 0, normal writing.
        #expect(planned >= 0.97 * fixed.max()!, "\(table.name): \(planned) against \(fixed)")
    }

    /// With the counts a model can now be given: close to the best one for every kind of text.
    @Test(arguments: 0..<8) func comesCloseToTheBestCountOfAMeasuredKind(table: Int) {
        let table = Table.deep[table]
        let fixed = (0...DraftPlanner.maximum).map { rate(table, fixed: $0) }
        let planned = rate(table)
        #expect(planned >= 0.97 * fixed.max()!, "\(table.name): \(planned) against \(fixed)")
    }

    @Test func guessesUpToSeven() {
        #expect(DraftPlanner.maximum == 7)
    }

    /// Where the planner settles, and how often it pays for a round far deeper than that, after 1000 rounds.
    private func settled(_ table: Table) -> (counts: [Int], deep: Double) {
        var counts: [Int] = []
        var deep = 0
        for seed in 0..<50 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            play(&planner, table, rounds: 1000, random: &random)
            counts.append(planner.current)
            for _ in 0..<200 {
                if planner.next > 4 { deep += 1 }
                play(&planner, table, rounds: 1, random: &random)
            }
        }
        return (counts, Double(deep) / (50 * 200))
    }

    @Test func findsSevenForAToolCall() {
        let result = settled(.toolCall)
        #expect(result.counts.filter { $0 == 7 }.count >= 45, "\(result.counts)")
    }

    @Test func staysShallowForAStory() {
        let result = settled(.story)
        #expect(result.counts.filter { (2...4).contains($0) }.count >= 45, "\(result.counts)")
        #expect(result.deep <= 0.05, "\(result.deep)")
    }

    /// Code, then a story, then code again: it goes down, and finds its way back up.
    @Test func followsAChangeBetweenShallowAndDeep() {
        var down = 0
        var up = 0
        for seed in 0..<50 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            play(&planner, .toolCall, rounds: 300, random: &random)
            play(&planner, .story, rounds: 200, random: &random)
            if planner.current <= 4 { down += 1 }
            play(&planner, .toolCall, rounds: 300, random: &random)
            if planner.current >= 6 { up += 1 }
        }
        #expect(down >= 45)
        #expect(up >= 45)
    }

    @Test func startsAtTwo() {
        let planner = DraftPlanner()
        #expect(planner.current == 2)
        #expect(planner.next == 2)
    }

    @Test func climbsToTheMostWhenGuessesAreCheap() {
        let cheap = Table(name: "cheap", right: Array(repeating: 0.9, count: 7),
                          cost: (0...7).map { 100 + 17 * Double($0) })
        var random = Seeded(state: 1)
        var planner = DraftPlanner()
        play(&planner, cheap, rounds: 300, random: &random)
        #expect(planner.current == 7)

        // At the top there is only below to try, now and then.
        let later = (0..<200).map { _ in
            let count = planner.next
            play(&planner, cheap, rounds: 1, random: &random)
            return count
        }
        #expect(Set(later) == [6, 7])
        #expect(later.filter { $0 == 7 }.count >= 190)
    }

    @Test func movesOnlyForAClearlyFasterCount() {
        var planner = DraftPlanner()
        // Every guess right and a cost in step with the tokens: all counts write as fast as each other.
        var milliseconds = (0...DraftPlanner.maximum).map { 10 * Double($0 + 1) }
        func drive(rounds: Int) {
            self.drive(&planner, rounds: rounds, tokens: { Double($0 + 1) }, milliseconds: { milliseconds[$0] })
        }
        drive(rounds: 20_000)
        let settled = planner.current
        let neighbour = settled == DraftPlanner.maximum ? settled - 1 : settled + 1
        milliseconds[neighbour] /= 1.01
        drive(rounds: 1000)
        #expect(planner.current == settled)
        milliseconds[neighbour] /= 1.1
        drive(rounds: 1000)
        #expect(planner.current == neighbour)
    }

    @Test func turnsItselfOffWhenGuessesAreWrong() {
        var planner = DraftPlanner()
        let tokens = { (_: Int) in 1.0 }
        let milliseconds = { (n: Int) in 20 + 4 * Double(n) }
        drive(&planner, rounds: 500, tokens: tokens, milliseconds: milliseconds)
        #expect(planner.current == 0)

        // It still looks, one guess at a time.
        let counts = drive(&planner, rounds: 960, tokens: tokens, milliseconds: milliseconds)
        #expect(Set(counts) == [0, 1])
        #expect(counts.filter { $0 == 1 }.count <= 960 / 20)
    }

    @Test func followsAChangeFromCodeToProseAndBack() {
        var followed = (prose: 0, code: 0)
        for seed in 0..<50 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            play(&planner, .code, rounds: 500, random: &random)
            play(&planner, .harder, rounds: 300, random: &random)
            if planner.current <= 2 { followed.prose += 1 }
            play(&planner, .code, rounds: 500, random: &random)
            if planner.current >= 3 { followed.code += 1 }
        }
        #expect(followed.prose >= 45)
        #expect(followed.code >= 45)
    }

    /// Without a rate for the settled count there is nothing to compare another one with.
    @Test(arguments: [0, 1, 7]) func staysUntilTheSettledCountHasARate(other: Int) {
        var planner = DraftPlanner()
        planner.record(count: other, tokens: 1, milliseconds: 10)
        #expect(planner.current == DraftPlanner.start)
    }

    @Test func findsItsWayBackFromZero() {
        var reached = 0
        var back = 0
        for seed in 0..<50 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            play(&planner, .useless, rounds: 600, random: &random)
            guard planner.current == 0 else { continue }
            reached += 1
            play(&planner, .code, rounds: 150, random: &random)
            if planner.current >= 2 { back += 1 }
        }
        #expect(reached >= 45)
        #expect(back >= 45)
    }

    /// The first round of a batch size may include one-time Metal work.
    @Test(arguments: [false, true]) func aHugeFirstCostDoesNotMislead(everyCount: Bool) {
        var good = 0
        for seed in 0..<50 {
            var random = Seeded(state: UInt64(seed))
            var planner = DraftPlanner()
            var seen: Set<Int> = []
            for _ in 0..<400 {
                let count = planner.next
                var round = Table.code.round(count, &random)
                if seen.insert(count).inserted, everyCount || seen.count == 1 { round.milliseconds *= 30 }
                planner.record(count: count, tokens: round.tokens, milliseconds: round.milliseconds)
            }
            if planner.current >= 3 { good += 1 }
        }
        #expect(good >= 45)
    }

    @Test func nonsenseIsIgnored() {
        var planner = DraftPlanner()
        var clean = DraftPlanner()
        var random = Seeded(state: 1)
        for i in 0..<300 {
            planner.record(count: planner.next, tokens: 0, milliseconds: 10)
            planner.record(count: planner.next, tokens: -3, milliseconds: 10)
            planner.record(count: planner.next, tokens: 2, milliseconds: 0)
            planner.record(count: planner.next, tokens: 2, milliseconds: -1)
            planner.record(count: planner.next, tokens: 2, milliseconds: .nan)
            planner.record(count: planner.next, tokens: 2, milliseconds: .infinity)
            planner.record(count: -1, tokens: 2, milliseconds: 10)
            planner.record(count: DraftPlanner.maximum + 1, tokens: 2, milliseconds: 10)
            let round = Table.code.round(clean.next, &random)
            planner.record(count: clean.next, tokens: round.tokens, milliseconds: round.milliseconds)
            clean.record(count: clean.next, tokens: round.tokens, milliseconds: round.milliseconds)
            #expect(planner.next == clean.next, "after round \(i)")
        }
    }

    /// A round cut short by a limit is a round of the count it had: its guesses and its cost are as good as any.
    @Test func cutShortRoundsAreLearntFrom() {
        var planner = DraftPlanner()
        planner.record(count: 2, tokens: 3, milliseconds: 30)
        for _ in 0..<100 {
            planner.record(count: 0, tokens: 1, milliseconds: 10)
            planner.record(count: 4, tokens: 5, milliseconds: 20)
        }
        #expect(planner.current == 4)
    }
}

struct DraftPlannerFixedCountTests {
    @Test func onlyOneToSevenFixTheCount() {
        for count in 1...7 {
            #expect(DraftPlanner.fixedCount(environment: ["BISMUTH_ENGINE_MTP": "\(count)"]) == count)
        }
        for value in ["0", "8", "-1", "", "on", "01", "+2", " 2", "2.0"] {
            #expect(DraftPlanner.fixedCount(environment: ["BISMUTH_ENGINE_MTP": value]) == nil, "\(value)")
        }
        #expect(DraftPlanner.fixedCount(environment: [:]) == nil)
    }

    @Test func aFixedCountStays() {
        var planner = DraftPlanner(fixed: 4)
        #expect(planner.next == 4)
        for i in 0..<200 {
            planner.record(count: i % 2 == 0 ? 4 : 1, tokens: 1, milliseconds: 50)
            #expect(planner.next == 4)
        }
    }
}
