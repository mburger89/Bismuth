/// Decides how many tokens MTP guesses ahead each round, from what rounds have cost and how often guesses were right.
///
/// It keeps, for each depth, the share of guesses that were right, and for each count, what its recent rounds cost.
/// A round of `k` guesses is expected to write 1 + p1 + p1·p2 + … (`k` terms after the 1) tokens, and it settles on the
/// count that writes them fastest. Now and then it tries one round one deeper or shallower, to keep both fresh.
/// A count of 0 is normal writing.
struct DraftPlanner {
    /// The most guesses in a round. llama.cpp can roll back a batch of one more than this; on Metal a batch of 9 rows
    /// costs far more than one of 8, so a higher count never pays.
    static let maximum = 7
    static let start = 2
    /// How much of its weight an older guess keeps with each newer one at its depth.
    static let fade = 0.97
    /// How many of a count's round costs are kept.
    static let costsKept = 5
    /// How much faster another count must be expected to write to move to it.
    static let margin = 1.02
    /// A round goes one deeper every so many rounds, and one shallower every so many.
    static let deeperEvery = 24
    static let shallowerEvery = 96

    /// The settled count.
    private(set) var current: Int
    /// The count for the coming round.
    private(set) var next: Int
    /// A count that stays for the whole run, for measuring.
    private let fixed: Int?
    private var rounds = 0
    // Per depth, fading counts of right guesses and of all guesses. They begin as two guesses, 70 % right.
    private var right = [Double](repeating: 1.4, count: maximum)
    private var guessed = [Double](repeating: 2, count: maximum)
    /// Per count, the milliseconds of its latest rounds.
    private var costs = [[Double]](repeating: [], count: maximum + 1)

    init(fixed: Int? = nil) {
        self.fixed = fixed
        current = fixed ?? Self.start
        next = fixed ?? Self.start
    }

    /// The count `BISMUTH_ENGINE_MTP` fixes for a whole run: 1 to 7, else nil. (0 turns MTP off; see `mtpRequest`.)
    static func fixedCount(environment: [String: String]) -> Int? {
        let value = environment["BISMUTH_ENGINE_MTP"]
        return (1...maximum).first { String($0) == value }
    }

    /// Takes a finished round: the guesses it made, the tokens it wrote and what it cost. A round cut short by a limit
    /// (`count` below `next`) is taken too: its guesses and its cost are as good as those of any round of its count.
    mutating func record(count: Int, tokens: Int, milliseconds: Double) {
        guard fixed == nil, (0...Self.maximum).contains(count), tokens > 0,
              milliseconds > 0, milliseconds.isFinite else { return }

        // The guesses up to the first wrong one were checked; nothing is known about those after it.
        let hits = min(tokens - 1, count)
        for depth in 0..<min(hits + 1, count) {
            right[depth] = right[depth] * Self.fade + (depth < hits ? 1 : 0)
            guessed[depth] = guessed[depth] * Self.fade + 1
        }
        costs[count].append(milliseconds)
        if costs[count].count > Self.costsKept { costs[count].removeFirst() }

        let rates = expectedRates()
        // Without a rate for the settled count there is nothing to compare with.
        if rates[current] > 0, let best = rates.indices.max(by: { rates[$0] < rates[$1] }),
           rates[best] > rates[current] * Self.margin {
            current = best
        }

        rounds += 1
        next = current
        if rounds == 1 {
            next = 1  // two early rounds, so that there are costs to compare
        } else if rounds == 2 {
            next = 3
        } else if current == 0, count > 0, hits == count, !costs[0].isEmpty {
            next = 1  // guesses seem to pay again: look further while they are right
        } else if rounds % Self.deeperEvery == 0 {
            next = min(current + 1, Self.maximum)
        } else if rounds % Self.shallowerEvery == Self.deeperEvery / 2 {
            next = max(current - 1, 0)
        }
    }

    /// Tokens per millisecond each count is expected to write; 0 while its cost cannot be told.
    private func expectedRates() -> [Double] {
        // The lower median: a first round may include one-time Metal work, so costs stray only upward.
        let known: [(count: Int, cost: Double)] = costs.indices.compactMap { count in
            costs[count].isEmpty ? nil : (count, costs[count].sorted()[(costs[count].count - 1) / 2])
        }
        // What a guess costs, for counts never tried.
        var slope: Double?
        if let low = known.first, let high = known.last, low.count < high.count {
            slope = max(0, (high.cost - low.cost) / Double(high.count - low.count))
        }
        var chance = 1.0
        var expected = 1.0
        return costs.indices.map { count in
            if count > 0 {
                chance *= right[count - 1] / guessed[count - 1]
                expected += chance
            }
            guard let near = known.min(by: { abs($0.count - count) < abs($1.count - count) }) else { return 0 }
            if near.count == count { return expected / near.cost }
            guard let slope else { return 0 }
            // Never below half the nearest: a steep slope must not make an untried count look free.
            return expected / max(near.cost + slope * Double(count - near.count), near.cost / 2)
        }
    }
}
