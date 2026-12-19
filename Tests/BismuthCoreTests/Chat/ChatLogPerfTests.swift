import Foundation
import Testing
@testable import BismuthCore

@Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
struct ChatLogPerfTests {
    private func time(_ pieces: Int, piece: String, prefill: Int = 0) -> Double {
        var log = ChatLog()
        log.beginReply(modelName: "m")
        if prefill > 0 { log.applyPiece(String(repeating: "x", count: prefill)) }
        let start = Date()
        // Alternating, so the token rule (200 identical pieces) does not cut the stream.
        let other = piece + "-"
        for i in 0..<pieces { log.applyPiece(i % 2 == 0 ? piece : other) }
        let elapsed = Date().timeIntervalSince(start)
        // A cut stream would make the timing a no-op measurement.
        #expect(!log.repeatCut)
        return elapsed
    }

    @Test func streamingIsLinear() {
        var times: [Int: Double] = [:]
        for n in [40_000, 80_000, 160_000, 320_000] {
            times[n] = time(n, piece: "x")
            print("PERF single \(n) \(times[n]!)")
        }
        #expect(times[320_000]! / max(times[160_000]!, 1e-6) < 3.0)
    }

    @Test func fourCharPiecesIntoLargeBlock() {
        let a = time(20_000, piece: "abcd", prefill: 200_000)
        let b = time(40_000, piece: "abcd", prefill: 200_000)
        print("PERF big 20k \(a) 40k \(b)")
        #expect(b / max(a, 1e-6) < 3.0)
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
struct ChatLogRepeatPerfTests {
    @Test func repeatWatchCostPerScalar() {
        // Varied prose: a deterministic pseudo-random walk over a word list, so no stretch repeats.
        let words = ["alpha", "storm", "lantern", "river", "quiet", "mountain", "vector", "pencil", "orbit", "maple", "ledger",
                     "harbor", "violet", "kernel", "meadow", "signal", "bridge", "copper", "drift", "ember"]
        var state: UInt64 = 88172645463325252
        var text = ""
        var count = 0
        while count < 200_000 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            let w = words[Int(state % UInt64(words.count))] + String(state % 1000) + " "
            text += w
            count += w.unicodeScalars.count
        }
        let scalars = Array(text.unicodeScalars.prefix(200_000))
        var pieces: [String] = []
        var i = 0
        while i < scalars.count {
            var v = String.UnicodeScalarView()
            v.append(contentsOf: scalars[i..<min(i + 4, scalars.count)])
            pieces.append(String(v))
            i += 4
        }
        var log = ChatLog()
        log.beginReply(modelName: "m")
        let start = Date()
        for p in pieces { log.applyPiece(p) }
        let per = Date().timeIntervalSince(start) / Double(scalars.count) * 1e6
        print("PERF repeat watch \(per) us per scalar")
        #expect(!log.repeatCut)
        #expect(per <= 2.0)
    }
}
