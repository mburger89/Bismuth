// Adapted from Alloy BlockStyle.swift at ff5563e
import MetalUI

/// What a transcript block is, for colour and icon.
enum BlockKind: CaseIterable {
    case thinking, error, notice, tool
}

/// The tint behind a block, the ink its header icon draws in, and its SF Symbol name.
struct BlockStyle {
    var tint: Color
    var ink: Color
    var icon: String

    static func style(_ kind: BlockKind) -> BlockStyle {
        switch kind {
        case .thinking: BlockStyle(tint: .thinkingTint, ink: .thinkingInk, icon: "brain.head.profile")
        case .error: BlockStyle(tint: .errorTint, ink: .errorInk, icon: "xmark.circle")
        case .notice: BlockStyle(tint: .cardFill, ink: .mutedInk, icon: "info.circle")
        case .tool: BlockStyle(tint: .cardFill, ink: .mutedInk, icon: "wrench.and.screwdriver")
        }
    }

    init(tint: Color, ink: Color, icon: String) { self.tint = tint; self.ink = ink; self.icon = icon }
}
