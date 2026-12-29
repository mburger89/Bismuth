// Adapted from Alloy BlockStyle.swift at ff5563e
import MetalUI

/// What a notice is, for colour and icon.
enum BlockKind {
    case error, notice
}

/// The tint behind a block, the ink its header icon draws in, and its SF Symbol name.
struct BlockStyle {
    var tint: Color
    var ink: Color
    var icon: String

    /// The widest a bubble in the transcript gets.
    static let bubbleWidth: Float = 520

    static func style(_ kind: BlockKind) -> BlockStyle {
        switch kind {
        case .error: BlockStyle(tint: .errorTint, ink: .errorInk, icon: "xmark.circle")
        case .notice: BlockStyle(tint: .cardFill, ink: .mutedInk, icon: "info.circle")
        }
    }

    init(tint: Color, ink: Color, icon: String) { self.tint = tint; self.ink = ink; self.icon = icon }
}
