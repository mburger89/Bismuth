// Adapted from Alloy Sources/AlloyCore/Themes/AppearanceStyle.swift at c0b3276
import Foundation
import MetalUI

enum ControlBlur: String, Sendable, CaseIterable { case light, medium, heavy }

/// The layout and glass look of the window: island gutter, corner radius, panel and control opacity.
/// Opacities are 0...1 fractions. Bismuth uses Alloy's defaults as constants; only `glass` changes at run time.
struct AppearanceStyle: Equatable, Sendable {
    var gutter: Double
    var cornerRadius: Double
    var islandOpacity: Double
    var controlOpacity: Double
    var controlBlur: ControlBlur
    var pillButtons: Bool
    /// Glass on: blurred controls and a see-through window. Off (the Glass setting, or `BISMUTH_GLASS=0`) draws solid
    /// controls and an opaque window and islands; the opacity and blur values stay as they are.
    var glass: Bool

    init(gutter: Double, cornerRadius: Double, islandOpacity: Double, controlOpacity: Double,
         controlBlur: ControlBlur, pillButtons: Bool, glass: Bool = true) {
        self.gutter = gutter
        self.cornerRadius = cornerRadius
        self.islandOpacity = islandOpacity
        self.controlOpacity = controlOpacity
        self.controlBlur = controlBlur
        self.pillButtons = pillButtons
        self.glass = glass
    }

    static let defaults = AppearanceStyle(gutter: 6, cornerRadius: 10, islandOpacity: 0.70,
                                          controlOpacity: 0.60, controlBlur: .heavy, pillButtons: true)

    /// `BISMUTH_GLASS=0` forces glass off for the whole run; read once at launch.
    static let glassEnabledAtLaunch: Bool = ProcessInfo.processInfo.environment["BISMUTH_GLASS"] != "0"

    // MARK: Derived look (the views carry no numbers of their own)

    /// Whether the window lets the desktop show through its gutters and islands: any island opacity below 1.
    var windowSeeThrough: Bool { glass && islandOpacity < 1 }
    /// The window background's tint alpha at island opacity 0 (the floor of ``windowTintOpacity``).
    static let windowTintFloor = 0.60
    /// How much of the island opacity the window tint follows.
    static let windowTintSlope = 0.50
    /// The black shade over the tinted window background while see-through, so the gutters sit darker than the islands.
    static let windowShade = 0.20
    /// The white sheen over an island's fill while see-through, so a translucent island stays lighter than its gutter.
    static let islandSheen = 0.05
    /// The alpha of the window background over the window material: opaque when not see-through, else
    /// `windowTintFloor + windowTintSlope * islandOpacity` (0.95 at the default 0.70).
    var windowTintOpacity: Double {
        windowSeeThrough ? Self.windowTintFloor + Self.windowTintSlope * islandOpacity : 1
    }
    /// The window background as one fill: the colour at ``windowTintOpacity`` with the black ``windowShadeOpacity`` shade
    /// over it, folded exactly into a single layer. Unchanged when not see-through.
    func windowPaint(_ window: Rgba) -> Rgba {
        guard windowSeeThrough else { return window }
        let tint = windowTintOpacity * Double(window.a), shade = windowShadeOpacity
        let alpha = 1 - (1 - shade) * (1 - tint)
        guard alpha > 0 else { return window }
        let k = Float((1 - shade) * tint / alpha)
        return Rgba(r: window.r * k, g: window.g * k, b: window.b * k, a: Float(alpha))
    }
    /// An island's fill as one layer: the colour at the island opacity with the white ``islandSheenOpacity`` sheen over it.
    func islandPaint(_ fill: Rgba) -> Rgba {
        let opacity = (glass ? islandOpacity : 1) * Double(fill.a), sheen = islandSheenOpacity
        let alpha = 1 - (1 - opacity) * (1 - sheen)
        guard alpha > 0 else { return fill }
        func mix(_ c: Float) -> Float { Float((sheen + (1 - sheen) * opacity * Double(c)) / alpha) }
        return Rgba(r: mix(fill.r), g: mix(fill.g), b: mix(fill.b), a: Float(alpha))
    }
    /// The alpha of the black shade over the tinted window background: ``windowShade`` while see-through, else none.
    var windowShadeOpacity: Double { windowSeeThrough ? Self.windowShade : 0 }
    /// The alpha of the white sheen over an island's fill: ``islandSheen`` while see-through, else none.
    var islandSheenOpacity: Double { windowSeeThrough ? Self.islandSheen : 0 }
    /// The title island's height.
    var titleIslandHeight: Double { 38 }
    /// The title-bar band the window reserves: the island with a gutter above and below it.
    var titleBandHeight: Double { titleIslandHeight + 2 * gutter }
    /// Where the first traffic light's left edge sits from the window's left: inside the island's rounded corner.
    var titleControlsLeading: Double { gutter + titleLightsInset }
    /// How far the first light sits inside the title island's left edge.
    var titleLightsInset: Double { 14 }
    /// The standard three window buttons' width (MetalUI's measured cluster width).
    var titleLightsWidth: Double { 60 }
    /// The least space between the lights and the island's text.
    var titleLightsBreathing: Double { max(gutter, 8) }
    /// The spacer at the title island's start, measured from the island's left edge (one gutter in from the window's).
    /// `rightEdge` is MetalUI's `titleBarInsets.left`; within the reserve the spacer does not depend on it.
    func titleLightsSpacer(rightEdge: Double) -> Double {
        max(rightEdge, titleControlsLeading + titleLightsWidth) + titleLightsBreathing - gutter
    }
    /// The corner radius of the title island's pill buttons.
    var titleButtonCornerRadius: Double { buttonCornerRadius }
    /// A button's corner radius: fully round, or half the island radius when pills are off.
    var buttonCornerRadius: Double { pillButtons ? 999 : cornerRadius / 2 }
    /// A button's resting fill alpha: half the control opacity, so the pill reads over an island.
    var buttonFillOpacity: Double { controlOpacity / 2 }
    /// A pressed button's fill alpha: the full control opacity.
    var buttonPressedOpacity: Double { controlOpacity }
    /// A button's horizontal and vertical padding.
    var buttonPaddingHorizontal: Double { 11 }
    var buttonPaddingVertical: Double { 4 }
    /// The composer's glass bar content (one line of text, the mode row) before it is measured.
    static let composerBarContentEstimate = 78.0
    /// The composer's glass bar height with a gutter above and below, as the transcript's bottom margin on a column's first frame.
    var composerBarHeightEstimate: Double { Self.composerBarContentEstimate + 2 * gutter }
    /// One gutter on every side.
    var gutterInsets: Edges<Pixels> { Edges(all: Pixels(Float(gutter))) }
}
