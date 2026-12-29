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

    /// Agent text takes the same append as a local reply, without the watch for repeats: equal pieces stay linear.
    @Test func agentTextIsLinear() {
        var times: [Int: Double] = [:]
        for n in [40_000, 80_000, 160_000, 320_000] {
            var log = ChatLog()
            log.journaling = true
            log.beginAgentReply(modelName: "m")
            let start = Date()
            for _ in 0..<n {
                log.applyAgentText("abcd")
                _ = log.drainChanges()
            }
            times[n] = Date().timeIntervalSince(start)
            print("PERF agent \(n) \(times[n]!)")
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
        /// Microseconds of this thread's CPU time per scalar, which other work on the Mac does not add to.
        func cost(_ apply: (String) -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for p in pieces { apply(p) }
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e3 / Double(scalars.count)
        }
        var log = ChatLog()
        log.beginReply(modelName: "m")
        let per = cost { log.applyPiece($0) }
        // A yardstick measured here and now: the same text appended with neither the watch nor the splitting off of
        // thinking (`splitter.feed`). The median of five runs, since each is only a few milliseconds.
        let plain = (0..<5).map { _ in
            var unwatched = ChatLog()
            unwatched.beginAgentReply(modelName: "m")
            return cost { unwatched.applyAgentText($0) }
        }.sorted()[2]
        print("PERF repeat watch \(per) us per scalar, \(plain) without")
        #expect(!log.repeatCut)
        // The 2 µs is for a release build. A debug build is slower, so there the reply is held to the yardstick (about 70).
        #if DEBUG
        #expect(per / plain <= 120)
        #else
        #expect(per <= 2.0)
        #endif
    }
}
