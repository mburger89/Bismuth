import Foundation

public enum ContextLevel: String, Sendable, Equatable { case normal, amber, red }

/// The status line's shared formatting: model name, context fill and reply speed.
public struct ChatStatus: Equatable, Sendable {
    public var modelName: String?
    public var contextPercent: Int?
    public var tokensPerSecond: Int?

    public init(modelName: String? = nil, contextPercent: Int? = nil, tokensPerSecond: Int? = nil) {
        self.modelName = modelName
        self.contextPercent = contextPercent
        self.tokensPerSecond = tokensPerSecond
    }

    public init(flags: RemoteFlags, fallbackModelName: String?) {
        self.init(modelName: flags.modelName ?? fallbackModelName, contextPercent: flags.contextPercent,
                  tokensPerSecond: flags.tokensPerSecond)
    }

    public static let amberFrom = 70
    public static let redFrom = 85
    public static let barCells = 7
    public static let separator = " \u{00B7} "
    /// Ends the model name of a chat whose messages go to Claude or Codex, after `separator`.
    public static let leavesThisMac = "Leaves this Mac"

    /// Whether a model name marks its chat as one that leaves the Mac.
    public static func marksLeaving(_ name: String?) -> Bool { name?.hasSuffix(separator + leavesThisMac) == true }

    public static func level(percent: Int) -> ContextLevel {
        percent >= redFrom ? .red : percent >= amberFrom ? .amber : .normal
    }

    public static func bar(percent: Int) -> String {
        let p = min(max(percent, 0), 100)
        let filled = Int((Double(p) * Double(barCells) / 100).rounded())
        return String(repeating: "\u{2587}", count: filled) + String(repeating: "\u{2591}", count: barCells - filled)
    }

    public var contextLevel: ContextLevel? { contextPercent.map(Self.level(percent:)) }

    /// The bar and the percent, without the "Ctx " label ("▇▇▇░░░░ 42%"); nil when no percent is known.
    public var contextBarText: String? {
        contextPercent.map { "\(Self.bar(percent: $0)) \($0)%" }
    }

    public var contextText: String? { contextBarText.map { "Ctx " + $0 } }

    public var speedText: String? { tokensPerSecond.map { "\($0) tok/s" } }

    public var isMeasured: Bool { contextPercent != nil || tokensPerSecond != nil }
}
