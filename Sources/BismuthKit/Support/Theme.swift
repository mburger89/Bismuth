// Adapted from Alloy Theme.swift at ff5563e
import MetalUI

// App palette tokens. Each is a `ThemeColorKey`: one value per scheme through `Color(light:dark:)`, read anywhere a
// colour goes. Text and accent are also in the window themes below, which MetalUI's own controls and `Text` read.

private func pair(_ light: UInt32, _ dark: UInt32) -> Color { Color(light: Color(hex: light), dark: Color(hex: dark)) }

/// `ink` at 8 % (light) or 12 % (dark) over the island, as one solid fill behind a chip.
private func tint(_ light: UInt32, _ dark: UInt32) -> Color {
    func mix(_ ink: UInt32, _ back: UInt32, _ a: Float) -> Color {
        let (i, b) = (Rgba(hex: ink), Rgba(hex: back))
        return Color(Rgba(r: b.r + (i.r - b.r) * a, g: b.g + (i.g - b.g) * a, b: b.b + (i.b - b.b) * a, a: 1))
    }
    return Color(light: mix(light, Ink.islandLight, 0.08), dark: mix(dark, Ink.islandDark, 0.12))
}

private enum Ink {
    static let windowLight: UInt32 = 0xD3D6DD, windowDark: UInt32 = 0x191A21
    static let islandLight: UInt32 = 0xFFFFFF, islandDark: UInt32 = 0x282A36
    static let controlLight: UInt32 = 0xE3E6EC, controlDark: UInt32 = 0x44475A
    static let accentLight: UInt32 = 0x644AC9, accentDark: UInt32 = 0xBD93F9
    static let quietLight: UInt32 = 0x4E545F, quietDark: UInt32 = 0xBFC2D4
    static let cyan = (light: UInt32(0x036A96), dark: UInt32(0x8BE9FD))
    static let pink = (light: UInt32(0xA3144D), dark: UInt32(0xFF79C6))
    static let yellow = (light: UInt32(0x786413), dark: UInt32(0xF1FA8C))
    static let green = (light: UInt32(0x14710A), dark: UInt32(0x50FA7B))
    static let orange = (light: UInt32(0xA34D14), dark: UInt32(0xFFB86C))
    static let red = (light: UInt32(0xB81D28), dark: UInt32(0xFF7575))
}

struct StepCyan: ThemeColorKey { static let defaultValue = pair(Ink.cyan.light, Ink.cyan.dark) }
struct StepPink: ThemeColorKey { static let defaultValue = pair(Ink.pink.light, Ink.pink.dark) }
struct StepYellow: ThemeColorKey { static let defaultValue = pair(Ink.yellow.light, Ink.yellow.dark) }
struct StepGreen: ThemeColorKey { static let defaultValue = pair(Ink.green.light, Ink.green.dark) }
struct StepOrange: ThemeColorKey { static let defaultValue = pair(Ink.orange.light, Ink.orange.dark) }
struct StepRed: ThemeColorKey { static let defaultValue = pair(Ink.red.light, Ink.red.dark) }

struct AccentFill: ThemeColorKey { static let defaultValue = pair(Ink.accentLight, Ink.accentDark) }
struct OnAccent: ThemeColorKey { static let defaultValue = pair(0xFFFFFF, 0x21222C) }
/// Reply bubbles and cards.
struct BubbleFill: ThemeColorKey { static let defaultValue = pair(0xE6E8ED, 0x343746) }
/// A button inside a bubble; elsewhere a button is `controlFill`.
struct ButtonFill: ThemeColorKey { static let defaultValue = pair(0xFFFFFF, 0x44475A) }
/// Code and text fields.
struct CodeFill: ThemeColorKey { static let defaultValue = pair(0xFFFFFF, 0x21222C) }
/// The unfilled part of the ring and of bars.
struct TrackFill: ThemeColorKey { static let defaultValue = pair(0xCFD3DB, 0x44475A) }
/// Behind an icon button the pointer is on. Icons only: not for text.
struct HoverFill: ThemeColorKey { static let defaultValue = pair(0xCFD3DB, 0x4D5165) }

struct ThinkingTint: ThemeColorKey { static let defaultValue = tint(Ink.pink.light, Ink.pink.dark) }
struct ThinkingInk: ThemeColorKey { static let defaultValue = StepPink.defaultValue }
struct ErrorTint: ThemeColorKey { static let defaultValue = tint(Ink.red.light, Ink.red.dark) }
struct ErrorInk: ThemeColorKey { static let defaultValue = StepRed.defaultValue }
/// The context figure and ring from 70% full.
struct WarningInk: ThemeColorKey { static let defaultValue = StepOrange.defaultValue }
struct MarkdownCodeFill: ThemeColorKey { static let defaultValue = CodeFill.defaultValue }
private let rule = Color(light: Color.black.opacity(0.12), dark: Color.white.opacity(0.14))
struct MarkdownQuoteBar: ThemeColorKey { static let defaultValue = rule }
struct MarkdownRule: ThemeColorKey { static let defaultValue = rule }

/// Secondary text and glyphs; held to 4.5:1 on every fill the views draw it on.
struct MutedInk: ThemeColorKey { static let defaultValue = pair(Ink.quietLight, Ink.quietDark) }

extension Color {
    static let stepCyan = Color(StepCyan.self)
    static let stepYellow = Color(StepYellow.self)
    static let stepGreen = Color(StepGreen.self)
    static let stepOrange = Color(StepOrange.self)
    static let stepRed = Color(StepRed.self)
    static let accentFill = Color(AccentFill.self)
    static let onAccent = Color(OnAccent.self)
    static let bubbleFill = Color(BubbleFill.self)
    static let buttonFill = Color(ButtonFill.self)
    static let codeFill = Color(CodeFill.self)
    static let track = Color(TrackFill.self)
    static let hoverFill = Color(HoverFill.self)
    static let thinkingTint = Color(ThinkingTint.self)
    static let thinkingInk = Color(ThinkingInk.self)
    static let errorTint = Color(ErrorTint.self)
    static let errorInk = Color(ErrorInk.self)
    static let warningInk = Color(WarningInk.self)
    static let markdownCodeFill = Color(MarkdownCodeFill.self)
    static let markdownQuoteBar = Color(MarkdownQuoteBar.self)
    static let markdownRule = Color(MarkdownRule.self)
    static let mutedInk = Color(MutedInk.self)
}

struct WindowBackgroundKey: ThemeColorKey { static let defaultValue = pair(Ink.windowLight, Ink.windowDark) }
struct IslandFillKey: ThemeColorKey { static let defaultValue = pair(Ink.islandLight, Ink.islandDark) }
struct ControlFillKey: ThemeColorKey { static let defaultValue = pair(Ink.controlLight, Ink.controlDark) }
struct GlassRimKey: ThemeColorKey {
    static let defaultValue = Color(light: Color.black.opacity(0.10), dark: Color.white.opacity(0.12))
}
/// The surface of tool, notice and task cards and the slash list: visibly off `islandFill`.
struct CardFillKey: ThemeColorKey { static let defaultValue = BubbleFill.defaultValue }
/// The window background and island fill folded with the default style's shade, tint and sheen (see `AppearanceStyle`).
struct WindowPaintKey: ThemeColorKey {
    static let defaultValue = Color(light: paint(Ink.windowLight), dark: paint(Ink.windowDark))
    private static func paint(_ hex: UInt32) -> Color { Color(AppearanceStyle.defaults.windowPaint(Rgba(hex: hex))) }
}
struct IslandPaintKey: ThemeColorKey {
    static let defaultValue = Color(light: paint(Ink.islandLight), dark: paint(Ink.islandDark))
    private static func paint(_ hex: UInt32) -> Color { Color(AppearanceStyle.defaults.islandPaint(Rgba(hex: hex))) }
}

extension Rgba {
    init(hex: UInt32) {
        self.init(r: Float((hex >> 16) & 0xFF) / 255, g: Float((hex >> 8) & 0xFF) / 255, b: Float(hex & 0xFF) / 255)
    }
}
extension Color {
    init(_ rgba: Rgba) { self.init(red: Double(rgba.r), green: Double(rgba.g), blue: Double(rgba.b), opacity: Double(rgba.a)) }

    static let windowBackground = Color(WindowBackgroundKey.self)
    static let islandFill = Color(IslandFillKey.self)
    static let controlFill = Color(ControlFillKey.self)
    static let glassRim = Color(GlassRimKey.self)
    static let cardFill = Color(CardFillKey.self)
    static let windowPaint = Color(WindowPaintKey.self)
    static let islandPaint = Color(IslandPaintKey.self)
}

struct WarnTint: ThemeColorKey { static let defaultValue = tint(Ink.orange.light, Ink.orange.dark) }
struct WarnInk: ThemeColorKey { static let defaultValue = StepOrange.defaultValue }

extension Color {
    static let warnTint = Color(WarnTint.self)
    static let warnInk = Color(WarnInk.self)
}

extension Theme {
    /// The window themes: MetalUI's defaults with the app's text, accent and surfaces.
    public static let bismuthLight = bismuth(.light, window: Ink.windowLight, surface: Ink.islandLight,
                                             secondary: Ink.controlLight, accent: Ink.accentLight,
                                             rule: .rgb(0x000000, alpha: 0.12), text: 0x16181D, quiet: Ink.quietLight)
    public static let bismuthDark = bismuth(.dark, window: Ink.windowDark, surface: Ink.islandDark,
                                            secondary: Ink.controlDark, accent: Ink.accentDark,
                                            rule: .rgb(0xFFFFFF, alpha: 0.14), text: 0xF8F8F2, quiet: Ink.quietDark)

    private static func bismuth(_ base: Theme, window: UInt32, surface: UInt32, secondary: UInt32, accent: UInt32,
                                rule: Hsla, text: UInt32, quiet: UInt32) -> Theme {
        var theme = base
        theme.background = .rgb(window)
        theme.surface = .rgb(surface)
        theme.surfaceSecondary = .rgb(secondary)
        theme.accent = .rgb(accent)
        theme.separator = rule
        theme.textPrimary = .rgb(text)
        theme.textSecondary = .rgb(quiet)
        return theme
    }
}

extension ElementGroup {
    /// Set once per window root: the app's accent on every toggle, picker, checkmark, slider, progress bar and focus ring,
    /// and help text also for the control Tab lands on.
    func windowRoot() -> some ElementGroup {
        // MetalUI's own rule would draw white on the dark accent.
        tint(Color.accentFill).controlAccentForeground(Color(light: .white, dark: .black)).helpOnKeyboardFocus()
    }
}
