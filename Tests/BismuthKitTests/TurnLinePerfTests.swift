import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct TurnLinePerfTests {
    /// Send to the engine's generate call (a line appears in the recorded params), median of 50. Runs with BISMUTH_PERF=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func sendToGenerate() async throws {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = folder.appendingPathComponent("params.jsonl")
        try await withFixture(script: ["tokens": ["ok"], "delayMs": 0, "recordParamsTo": record.path]) { f in
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            let session = try #require(f.app.current)
            func lines() -> Int { ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").count }
            var samples: [Double] = []
            for i in 0..<55 {
                let before = lines()
                let start = ContinuousClock.now
                session.send("hello \(i)")
                while lines() == before, ContinuousClock.now - start < .seconds(5) { await Task.yield() }
                let d = ContinuousClock.now - start
                if i >= 5 { samples.append(Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
                _ = await waitUntil { !session.isGenerating }
            }
            samples.sort()
            print("PERF sendToGenerate median_ms=\(samples[samples.count / 2]) min=\(samples[0]) max=\(samples[samples.count - 1]) n=\(samples.count)")
        }
    }
}
