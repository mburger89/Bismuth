// Adapted from Alloy Sources/AlloyKit/RootView.swift at c0b3276
import MetalUI

/// What is behind everything: the window background and, while the style is see-through, the window material
/// (`containerBackground(_:for: .window)`: the window turns non-opaque with a behind-window blur of the desktop). The
/// background is drawn at the style's tint alpha so the desktop shows through the gutters and islands; at island opacity 1
/// (or glass off) there is no material and the colour is opaque. Reduce Transparency makes MetalUI draw the material as
/// opaque grey and this draws the colour opaque. Equatable on the style so it re-runs only when the look changes.
struct WindowBackdropView: Component, Equatable {
    let style: AppearanceStyle
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    nonisolated static func == (a: Self, b: Self) -> Bool { a.style == b.style }

    var content: some ElementGroup {
        if style.windowSeeThrough {
            // One fill: the tint and the shade folded into the window paint (an opaque colour under Reduce Transparency).
            (reduceTransparency ? Color.windowBackground : Color.windowPaint)
                .containerBackground(.thinMaterial, for: .window)
        } else {
            Color.windowBackground
        }
    }
}
