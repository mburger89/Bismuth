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
        for _ in 0..<pieces { log.applyPiece(piece) }
        return Date().timeIntervalSince(start)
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
