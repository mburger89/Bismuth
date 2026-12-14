import Foundation

/// Median and range over the repetitions of one metric.
public struct BenchStats: Sendable, Equatable {
    public var median: Double
    public var min: Double
    public var max: Double

    public init(median: Double, min: Double, max: Double) {
        self.median = median
        self.min = min
        self.max = max
    }
}

public struct BenchVerdict: Sendable, Equatable {
    public var passed: Bool
    /// `PASS ...` or `FAIL ...` with both numbers.
    public var line: String
}

public enum LMStudioServerStatus: Equatable, Sendable {
    case stopped
    case running(port: Int)
}

public struct BenchParseError: Error, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Pure formatting and arithmetic for `bismuth-bench`: history lines, median/range and the LM Studio verdict.
public enum BenchFormat {
    public static let unit = "ms, tok/s, MB"

    public static func stats(_ values: [Double]) -> BenchStats {
        guard !values.isEmpty else { return BenchStats(median: 0, min: 0, max: 0) }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        let median = sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
        return BenchStats(median: median, min: sorted[0], max: sorted[sorted.count - 1])
    }

    /// The first rep (cold: shader warm-up, empty caches) on its own, plus stats over every rep.
    public static func coldSplit(_ values: [Double]) -> (cold: Double, all: BenchStats) {
        (values.first ?? 0, stats(values))
    }

    /// Largest accepted relative difference between the two sides' token counts.
    public static let tokenTolerance = 0.05

    public static func tokenMismatch(_ a: Int, _ b: Int, tolerance: Double = tokenTolerance) -> Bool {
        let larger = Swift.max(a, b)
        guard larger > 0 else { return false }
        return Double(abs(a - b)) / Double(larger) > tolerance
    }

    /// A warning line when the two sides did unequal work, else nil.
    public static func mismatchWarning(label: String, bismuth: Int, lmstudio: Int) -> String? {
        guard tokenMismatch(bismuth, lmstudio) else { return nil }
        return "WARNING: \(label) token counts differ (bismuth \(bismuth), lmstudio \(lmstudio)); TTFT and tok/s are not like-for-like"
    }

    /// `lms server status --json` output. `.stopped` only for an explicit `"running": false`; anything unexpected throws,
    /// so a caller never mistakes an unreadable status for "no server".
    public static func parseServerStatus(_ text: String) throws -> LMStudioServerStatus {
        guard let object = extractJSON(text, opening: "{") as? [String: Any] else {
            throw BenchParseError("could not read a JSON object from `lms server status --json`")
        }
        guard let running = (object["running"] as? NSNumber).flatMap({ CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }) else {
            throw BenchParseError("server status has no boolean `running`")
        }
        if !running { return .stopped }
        guard let port = object["port"] as? Int, port > 0 else {
            throw BenchParseError("server is running but its status has no usable port")
        }
        return .running(port: port)
    }

    /// The first JSON value (object for `{`, array for `[`) found in `text`, tolerating log lines before or after it.
    /// Tries line starts first, then any occurrence of the opening character; each start is tried with the rest of
    /// the text and then with fewer trailing lines.
    public static func extractJSON(_ text: String, opening: Character) -> Any? {
        let closing: Character = opening == "{" ? "}" : "]"
        var starts: [String.Index] = []
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            if let first = text[lineStart..<lineEnd].firstIndex(where: { !$0.isWhitespace }), text[first] == opening { starts.append(first) }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        starts += text.indices.filter { text[$0] == opening && !starts.contains($0) }
        for start in starts {
            let tail = text[start...]
            var ends = tail.indices.filter { tail[$0] == closing }
            ends.reverse()
            for end in ends {
                let candidate = text[start...end]
                if let value = try? JSONSerialization.jsonObject(with: Data(candidate.utf8)) { return value }
            }
        }
        return nil
    }

    /// PASS when Bismuth's median TTFT is at most LM Studio's and its median tokens/s is at least LM Studio's.
    public static func verdict(bismuthTTFT: Double, bismuthTPS: Double, lmstudioTTFT: Double, lmstudioTPS: Double) -> BenchVerdict {
        let passed = bismuthTTFT <= lmstudioTTFT && bismuthTPS >= lmstudioTPS
        let numbers = "TTFT \(number(bismuthTTFT)) ms vs \(number(lmstudioTTFT)) ms (LM Studio), "
            + "\(number(bismuthTPS)) tok/s vs \(number(lmstudioTPS)) tok/s (LM Studio)"
        return BenchVerdict(passed: passed, line: (passed ? "PASS " : "FAIL ") + numbers)
    }

    /// One JSON line in Alloy's perf-history format. Each metric writes its median under its name and `[min, max]`
    /// under `<name>Range`. Key order is fixed so lines diff cleanly.
    public static func historyLine(date: String, scenario: String, run: String, bismuth: String, metalui: String,
                                   load: Double?, metrics: [(String, BenchStats)], note: String) -> String {
        var metricFields: [String] = []
        for (name, stats) in metrics {
            metricFields.append("\(string(name)):\(number(stats.median))")
            metricFields.append("\(string(name + "Range")):[\(number(stats.min)),\(number(stats.max))]")
        }
        let fields = [
            "\"date\":\(string(date))",
            "\"scenario\":\(string(scenario))",
            "\"run\":\(string(run))",
            "\"bismuth\":\(string(bismuth))",
            "\"metalui\":\(string(metalui))",
            "\"load\":\(load.map(number) ?? "null")",
            "\"unit\":\(string(unit))",
            "\"metrics\":{\(metricFields.joined(separator: ","))}",
            "\"note\":\(string(note))",
        ]
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func string(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let text = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(text.dropFirst().dropLast()).replacingOccurrences(of: "\\/", with: "/")
    }

    /// Whole numbers print without a fraction; others keep two decimals, or six below 0.1 so microsecond costs in ms survive.
    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value == value.rounded() && abs(value) < 1e15 { return String(Int64(value)) }
        return String(format: abs(value) < 0.1 ? "%.6f" : "%.2f", value)
    }
}
