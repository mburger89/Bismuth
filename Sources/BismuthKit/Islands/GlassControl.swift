// Adapted from Alloy Sources/AlloyKit/Glass/GlassControl.swift at c0b3276
import Foundation
import MetalUI

/// What a control bar draws, decided from the style, Reduce Transparency and the `BISMUTH_GLASS` switch.
enum GlassLook {
    /// What the bar draws: glass (and whether it sits on a thick material), or the solid fill.
    enum Resolved: Equatable {
        case glass(Glass, thickMaterial: Bool)
        case solid
    }

    static func glass(for style: AppearanceStyle) -> Glass {
        switch style.controlBlur {
        case .light: .clear
        case .medium, .heavy: .regular
        }
    }

    static func resolve(style: AppearanceStyle, reduceTransparency: Bool,
                        glassEnabled: Bool = AppearanceStyle.glassEnabledAtLaunch) -> Resolved {
        guard glassEnabled, style.glass, !reduceTransparency else { return .solid }
        return .glass(glass(for: style), thickMaterial: style.controlBlur == .heavy)
    }
}

/// The glass behind a control bar: liquid glass tinted with `controlFill` at the style's control opacity, with a
/// `glassRim` stroke. Under Reduce Transparency, with the Glass setting off, or with `BISMUTH_GLASS=0`, it draws
/// `solid` and no glass. Deliberately not inside a `GlassEffectContainer`, whose subtree refuses retention.
///
/// Equatable on style and radius, and a background of the bar rather than a wrapper of its content: a generic wrapper
/// component cannot be skipped (its content closure is a new value every build), so it would re-run each frame; this
/// leaf is skipped until the style changes, and the bar's content is built by its own parent.
struct GlassBackdrop: Component, Equatable {
    let style: AppearanceStyle
    let cornerRadius: Double
    /// What the bar draws without glass, and whether that has the rim.
    var solid: Color = .controlFill
    var solidRim = true
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.style == b.style && a.cornerRadius == b.cornerRadius && a.solid == b.solid && a.solidRim == b.solidRim
    }

    var content: some ElementGroup {
        let shape = RoundedRectangle(cornerRadius: Pixels(Float(cornerRadius)))
        let rim = Color.glassRim
        switch GlassLook.resolve(style: style, reduceTransparency: reduceTransparency) {
        case .glass(let glass, let thick):
            let tinted = glass.tint(Color.controlFill.opacity(style.controlOpacity))
            if thick {
                shape.fill(Color.clear).background(.thickMaterial, in: shape).glassEffect(tinted, in: shape)
                    .overlay { shape.stroke(rim) }
            } else {
                shape.fill(Color.clear).glassEffect(tinted, in: shape)
                    .overlay { shape.stroke(rim) }
            }
        case .solid:
            if solidRim {
                shape.fill(solid)
                    .overlay { shape.stroke(rim) }
            } else {
                shape.fill(solid)
            }
        }
    }
}

extension ElementGroup {
    /// Draws a glass control bar behind this view: a modifier, not a wrapper component, so the bar's own content stays
    /// skippable (see ``GlassBackdrop``).
    func glassControl(style: AppearanceStyle, cornerRadius: Double, solid: Color = .controlFill,
                      solidRim: Bool = true) -> BackgroundModifier<Self, EquatableComponent<GlassBackdrop>> {
        background { GlassBackdrop(style: style, cornerRadius: cornerRadius, solid: solid, solidRim: solidRim).equatable() }
    }
}
