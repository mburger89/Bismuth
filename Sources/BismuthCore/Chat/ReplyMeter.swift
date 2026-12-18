import Foundation

/// Measures a reply's decode speed across its generates (a reply is several when tools run), token-weighted.
public struct ReplyMeter: Equatable, Sendable {
    private var tokens = 0
    private var seconds = 0.0

    public init() {}

    /// Counts a finished generate. One that made no tokens, or reports no usable rate, is left out.
    public mutating func add(_ result: GenerateResult) {
        guard result.generatedTokens > 0, result.tokensPerSecond.isFinite, result.tokensPerSecond > 0 else { return }
        tokens += result.generatedTokens
        seconds += Double(result.generatedTokens) / result.tokensPerSecond
    }

    /// Total tokens over total decode time, rounded; nil before any generate was counted.
    public var tokensPerSecond: Int? {
        guard tokens > 0, seconds > 0 else { return nil }
        return Int((Double(tokens) / seconds).rounded())
    }

    /// How full the window was by the last prompt, in whole percent (rounded down, at most 100); nil when either figure is unknown.
    public static func contextPercent(promptTokens: Int, contextLength: Int) -> Int? {
        guard promptTokens > 0, contextLength > 0 else { return nil }
        return min(100, promptTokens * 100 / contextLength)
    }
}
