import Foundation

/// Text attributes the renderer asks for; `Style` turns them into ANSI codes, or nothing when colour is off.
public struct TextAttrs: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let bold = TextAttrs(rawValue: 1)
    public static let dim = TextAttrs(rawValue: 2)
    public static let italic = TextAttrs(rawValue: 4)
    public static let red = TextAttrs(rawValue: 8)
    public static let yellow = TextAttrs(rawValue: 16)
    public static let cyan = TextAttrs(rawValue: 32)
}

/// Whether output carries ANSI styling.
public struct Style: Sendable, Equatable {
    public let color: Bool

    public init(color: Bool) { self.color = color }

    /// No colour when `NO_COLOR` is present (any value, as no-color.org says) or the output is not a TTY.
    public static func detect(environment: [String: String], isTTY: Bool) -> Style {
        Style(color: isTTY && environment["NO_COLOR"] == nil)
    }

    func apply(_ attrs: TextAttrs, to text: String) -> String {
        guard color, !attrs.isEmpty, !text.isEmpty else { return text }
        var codes: [String] = []
        if attrs.contains(.bold) { codes.append("1") }
        if attrs.contains(.dim) { codes.append("2") }
        if attrs.contains(.italic) { codes.append("3") }
        if attrs.contains(.red) { codes.append("31") }
        if attrs.contains(.yellow) { codes.append("33") }
        if attrs.contains(.cyan) { codes.append("36") }
        return "\u{1B}[" + codes.joined(separator: ";") + "m" + text + "\u{1B}[0m"
    }
}
