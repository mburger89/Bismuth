// Adapted from Alloy Theme.swift at ff5563e
import MetalUI

// App palette tokens. Each is a `ThemeColorKey`: one value per scheme through `Color(light:dark:)`, read anywhere a
// colour goes. Alloy's ThemeController / AppearanceStyle are replaced by these constants.

struct ThinkingTint: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xEEE7FB), dark: Color(hex: 0x2A2340))
}
struct ThinkingInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0x6B46C1), dark: Color(hex: 0xB79BF5))
}
struct ErrorTint: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xF8DADE), dark: Color(hex: 0x3A1A1E))
}
struct ErrorInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xB81D28), dark: Color(hex: 0xFF7B72))
}
/// The context figure from 70% full: dark amber on light, yellow on dark; held to 4.5:1 on the chat fills.
struct WarningInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0x9A6700), dark: Color(hex: 0xE3B341))
}
struct SidebarFillKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xEFF0F3), dark: Color(hex: 0x1D2027))
}
struct ChatFillKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xFAFAFB), dark: Color(hex: 0x16181D))
}
struct MarkdownCodeFill: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xECEEF2), dark: Color(hex: 0x20242B))
}
struct MarkdownQuoteBar: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xC5C9D1), dark: Color(hex: 0x3A3F4A))
}
struct MarkdownRule: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xD6D9DF), dark: Color(hex: 0x2C313A))
}

/// Secondary text and glyphs; held to 4.5:1 on every fill the views draw it on.
struct MutedInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0x4E545F), dark: Color(hex: 0xC2C8D3))
}

extension Color {
    static let thinkingTint = Color(ThinkingTint.self)
    static let thinkingInk = Color(ThinkingInk.self)
    static let errorTint = Color(ErrorTint.self)
    static let errorInk = Color(ErrorInk.self)
    static let warningInk = Color(WarningInk.self)
    static let sidebarFill = Color(SidebarFillKey.self)
    static let chatFill = Color(ChatFillKey.self)
    static let markdownCodeFill = Color(MarkdownCodeFill.self)
    static let markdownQuoteBar = Color(MarkdownQuoteBar.self)
    static let markdownRule = Color(MarkdownRule.self)
    static let mutedInk = Color(MutedInk.self)
}

struct WindowBackgroundKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xE4E6EB), dark: Color(hex: 0x0E1015))
}
struct IslandFillKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xFAFAFB), dark: Color(hex: 0x16181D))
}
struct ControlFillKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xE0E3EA), dark: Color(hex: 0x2C2E3E))
}
struct GlassRimKey: ThemeColorKey {
    static let defaultValue = Color(light: Color.black.opacity(0.10), dark: Color.white.opacity(0.15))
}
/// The surface of tool, notice and task cards and the slash list: visibly off `islandFill`.
struct CardFillKey: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xEEF0F4), dark: Color(hex: 0x1F232B))
}
/// The window background and island fill folded with the default style's shade, tint and sheen (see `AppearanceStyle`).
struct WindowPaintKey: ThemeColorKey {
    static let defaultValue = Color(light: paint(0xE4E6EB), dark: paint(0x0E1015))
    private static func paint(_ hex: UInt32) -> Color { Color(AppearanceStyle.defaults.windowPaint(Rgba(hex: hex))) }
}
struct IslandPaintKey: ThemeColorKey {
    static let defaultValue = Color(light: paint(0xFAFAFB), dark: paint(0x16181D))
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

struct OkTint: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xDFF3E5), dark: Color(hex: 0x17321F))
}
struct OkInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0x1B6234), dark: Color(hex: 0x7EE2A0))
}
struct WarnTint: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0xFCEBC8), dark: Color(hex: 0x3A2C10))
}
struct WarnInk: ThemeColorKey {
    static let defaultValue = Color(light: Color(hex: 0x6E4300), dark: Color(hex: 0xFFC966))
}

extension Color {
    static let okTint = Color(OkTint.self)
    static let okInk = Color(OkInk.self)
    static let warnTint = Color(WarnTint.self)
    static let warnInk = Color(WarnInk.self)
}
