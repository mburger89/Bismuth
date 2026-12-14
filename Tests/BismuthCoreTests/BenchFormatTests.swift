import Foundation
import Testing
@testable import BismuthCore

@Suite struct BenchFormatTests {
    @Test func historyLineHasRequiredKeys() throws {
        let line = BenchFormat.historyLine(
            date: "2026-12-07", scenario: "gguf-chat-nemotron-4b", run: "A", bismuth: "abc1234", metalui: "def5678",
            load: 1.5, metrics: [("bismuthTtftMs", BenchFormat.stats([10, 20, 30])), ("lmstudioTps", BenchFormat.stats([5]))],
            note: "quiet machine")
        #expect(!line.contains("\n"))
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        for key in ["date", "scenario", "run", "bismuth", "metalui", "load", "unit", "metrics", "note"] {
            #expect(object[key] != nil, "missing \(key)")
        }
        #expect(object["unit"] as? String == "ms, tok/s, MB")
        #expect(object["scenario"] as? String == "gguf-chat-nemotron-4b")
        let metrics = try #require(object["metrics"] as? [String: Any])
        #expect(metrics["bismuthTtftMs"] as? Double == 20)
        #expect(metrics["bismuthTtftMsRange"] as? [Double] == [10, 30])
        #expect(metrics["lmstudioTps"] as? Double == 5)
    }

    @Test func historyLineWritesNullLoadWhenUnknown() throws {
        let line = BenchFormat.historyLine(date: "d", scenario: "s", run: "A", bismuth: "b", metalui: "m",
                                           load: nil, metrics: [], note: "say \"hi\"\n")
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["load"] is NSNull)
        #expect(object["note"] as? String == "say \"hi\"\n")
        #expect(!line.contains("\n"))
    }

    @Test func verdictPassWhenFasterOrEqual() {
        let faster = BenchFormat.verdict(bismuthTTFT: 100, bismuthTPS: 50, lmstudioTTFT: 120, lmstudioTPS: 45)
        #expect(faster.passed)
        #expect(faster.line.hasPrefix("PASS"))
        let equal = BenchFormat.verdict(bismuthTTFT: 100, bismuthTPS: 50, lmstudioTTFT: 100, lmstudioTPS: 50)
        #expect(equal.passed)
    }

    @Test func verdictFailWhenSlowerOnEitherMetric() {
        let slowTTFT = BenchFormat.verdict(bismuthTTFT: 130, bismuthTPS: 60, lmstudioTTFT: 120, lmstudioTPS: 45)
        #expect(!slowTTFT.passed)
        #expect(slowTTFT.line.hasPrefix("FAIL"))
        #expect(slowTTFT.line.contains("130") && slowTTFT.line.contains("120"))
        let slowTPS = BenchFormat.verdict(bismuthTTFT: 100, bismuthTPS: 40, lmstudioTTFT: 120, lmstudioTPS: 45)
        #expect(!slowTPS.passed)
        #expect(slowTPS.line.contains("40") && slowTPS.line.contains("45"))
    }

    @Test func medianAndRange() {
        let odd = BenchFormat.stats([5, 1, 3])
        #expect(odd.median == 3 && odd.min == 1 && odd.max == 5)
        let even = BenchFormat.stats([4, 1, 2, 10])
        #expect(even.median == 3 && even.min == 1 && even.max == 10)
        let empty = BenchFormat.stats([])
        #expect(empty.median == 0 && empty.min == 0 && empty.max == 0)
    }

    @Test func coldRepIsFirstValueAndMedianCoversAll() {
        let split = BenchFormat.coldSplit([900, 100, 120, 110])
        #expect(split.cold == 900)
        #expect(split.all.median == 115)
        #expect(split.all.max == 900)
        #expect(BenchFormat.coldSplit([]).cold == 0)
    }

    @Test func tokenMismatchThreshold() {
        #expect(!BenchFormat.tokenMismatch(512, 512))
        #expect(!BenchFormat.tokenMismatch(512, 530))
        #expect(BenchFormat.tokenMismatch(512, 600))
        #expect(BenchFormat.tokenMismatch(128, 40))
        #expect(!BenchFormat.tokenMismatch(0, 0))
        #expect(BenchFormat.mismatchWarning(label: "generated", bismuth: 128, lmstudio: 40)?.hasPrefix("WARNING") == true)
        #expect(BenchFormat.mismatchWarning(label: "generated", bismuth: 128, lmstudio: 128) == nil)
    }

    @Test func serverStatusRunningWithPort() throws {
        #expect(try BenchFormat.parseServerStatus(#"{"running":true,"port":1235}"#) == .running(port: 1235))
    }

    @Test func serverStatusStopped() throws {
        #expect(try BenchFormat.parseServerStatus(#"{"running":false,"port":1235}"#) == .stopped)
    }

    @Test func serverStatusRunningWithoutPortThrows() {
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus(#"{"running":true}"#) }
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus(#"{"running":true,"port":"x"}"#) }
    }

    @Test func serverStatusGarbageThrows() {
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus("not json at all") }
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus("") }
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus(#"{"port":1234}"#) }
        #expect(throws: BenchParseError.self) { try BenchFormat.parseServerStatus(#"{"running":"yes"}"#) }
    }

    @Test func serverStatusSkipsLogTextBeforeJSON() throws {
        let text = "[info] connecting {to daemon}\nwarming up\n{\"running\":true,\"port\":4321}\n"
        #expect(try BenchFormat.parseServerStatus(text) == .running(port: 4321))
    }

    @Test func jsonArrayExtractionSkipsLogText() throws {
        let text = "[lms] starting\n[{\"modelKey\":\"a/b\",\"sizeBytes\":5}]\n"
        let array = try #require(BenchFormat.extractJSON(text, opening: "[") as? [[String: Any]])
        #expect(array.first?["modelKey"] as? String == "a/b")
    }
}
