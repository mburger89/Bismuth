import Foundation

/// Notices a model looping in its streamed text. Two rules:
/// - the token rule: one streamed piece (with a letter) repeated 200 times in a row; any other non-empty piece breaks the run;
/// - the stretch rule: the same stretch of 20 to 512 scalars (with a letter, and not itself a shorter repeat) repeated back
///   to back at least 5 times, and for at least 2000 scalars in all (so 100 copies of a 20-scalar unit, 5 of a 400-scalar one).
///
/// The stretch rule costs at most `maxStretch` compare-and-adds per Unicode scalar on the hot path (a rare candidate adds a
/// bounded check), in two buffers allocated once and kept across blocks. Nothing is allocated per piece.
public struct RepeatingText: Sendable {
    public static let minStretch = 20, stretchRepeats = 5, maxStretch = 512, tokenRepeats = 200, keptRepeats = 2,
        minRepeatedScalars = 2000

    public struct Hit: Equatable, Sendable {
        /// Scalars of the fed text up to and including the one that completed the run (5 copies and 2000 scalars).
        public var keep: Int
        /// Scalars to take off the block's end once `keep` is appended: every copy of the stretch beyond the first 2.
        public var drop: Int
    }

    private var lastPiece = ""
    private var pieceRun = 0

    /// The last `maxStretch` scalars of the block's text, as a ring.
    private var ring: [UInt32] = []
    /// `run[p]`: the length of the current run of positions where a scalar equals the one p places back.
    private var run: [Int] = []
    private var seen = 0

    public init() {}

    /// The token rule, fed every raw streamed piece: true when this piece makes 200 identical pieces in a row. A different
    /// piece breaks the run, and so does a piece without a letter (which never starts one). An empty piece is ignored.
    public mutating func piece(_ piece: String) -> Bool {
        if piece.isEmpty { return false }
        if piece == lastPiece {
            pieceRun += 1
        } else if Self.hasLetter(piece) {
            lastPiece = piece
            pieceRun = 1
        } else {
            lastPiece = ""
            pieceRun = 0
        }
        return pieceRun == Self.tokenRepeats
    }

    /// The stretch rule, fed the text the open block shows.
    public mutating func text(_ text: String) -> Hit? { feed(text, stopAtHit: true) }

    /// Feeds text, ignoring hits.
    public mutating func prime(_ text: String) { _ = feed(text, stopAtHit: false) }

    /// A new block: the stretch count starts over. The buffers stay.
    public mutating func resetText() {
        seen = 0
        if !run.isEmpty { for i in run.indices { run[i] = 0 } }
    }

    private static func hasLetter(_ s: String) -> Bool {
        for u in s.unicodeScalars where isLetter(u) { return true }
        return false
    }

    @inline(__always) private static func isLetter(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        if v < 128 { return (v | 0x20) &- 0x61 < 26 }
        return u.properties.isAlphabetic
    }

    private mutating func feed(_ text: String, stopAtHit: Bool) -> Hit? {
        if ring.isEmpty {
            ring = [UInt32](repeating: 0, count: Self.maxStretch)
            run = [Int](repeating: 0, count: Self.maxStretch + 1)
        }
        let cap = Self.maxStretch, minP = Self.minStretch, minTotal = Self.minRepeatedScalars
        var seen = self.seen
        var hit: Hit?
        var index = 0
        ring.withUnsafeMutableBufferPointer { ringBuffer in
            run.withUnsafeMutableBufferPointer { runBuffer in
                // Raw pointers, Int counts and a while loop: this loop runs up to 512 times per scalar on the main actor, and in
                // a debug build (every test run) a buffer subscript, an integer conversion or a range iterator is a call that
                // costs many times the compare-and-add itself.
                guard let ring = ringBuffer.baseAddress, let run = runBuffer.baseAddress else { return }
                for scalar in text.unicodeScalars {
                    let x = scalar.value
                    let top = seen < cap ? seen : cap
                    var found = 0, foundRun = 0
                    // Position of the scalar p places back: (seen - p) mod cap, walked down without a division.
                    var at = seen % cap
                    var p = 1
                    while p <= top {
                        at = at == 0 ? cap &- 1 : at &- 1
                        if ring[at] == x {
                            let r = run[p] &+ 1
                            run[p] = r
                            // Fires once, as the run passes the larger of 5 copies and 2000 scalars in all.
                            if found == 0, p >= minP, r >= 4 &* p, r == (4 &* p > minTotal &- p ? 4 &* p : minTotal &- p),
                               Self.isStretch(p, run, ring, seen, x) {
                                found = p
                                foundRun = r
                            }
                        } else {
                            run[p] = 0
                        }
                        p &+= 1
                    }
                    index += 1
                    if found > 0, stopAtHit {
                        hit = Hit(keep: index, drop: (foundRun / found + 1 - Self.keptRepeats) * found)
                        break
                    }
                    ring[seen % cap] = x
                    seen += 1
                }
            }
        }
        self.seen = seen
        return hit
    }

    /// Whether a run of 4p at period p is a real stretch: not itself a shorter repeat, and holding a letter.
    private static func isStretch(_ p: Int, _ run: UnsafeMutablePointer<Int>, _ ring: UnsafeMutablePointer<UInt32>,
                                  _ seen: Int, _ x: UInt32) -> Bool {
        for q in 1..<minStretch where run[q] >= p - q { return false }
        if let u = Unicode.Scalar(x), isLetter(u) { return true }
        for k in 1..<p {
            if let u = Unicode.Scalar(ring[(seen - k) % maxStretch]), isLetter(u) { return true }
        }
        return false
    }
}
