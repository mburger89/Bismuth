import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import Testing

/// Every text and fill pair in use is at least 4.5:1, dark and light, glass on and off.
@Suite struct ThemeContrastTests {
    private func resolve(_ color: Color, dark: Bool) -> Rgba {
        var env = EnvironmentValues()
        env.colorScheme = dark ? .dark : .light
        let r = color.resolve(in: env)
        return Rgba(r: r.red, g: r.green, b: r.blue, a: r.opacity)
    }

    private func luminance(_ c: Rgba) -> Double {
        func lin(_ v: Float) -> Double { let d = Double(v); return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    private func contrast(_ a: Rgba, _ b: Rgba) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func over(_ top: Rgba, _ bottom: Rgba) -> Rgba {
        let a = top.a
        return Rgba(r: top.r * a + bottom.r * (1 - a), g: top.g * a + bottom.g * (1 - a), b: top.b * a + bottom.b * (1 - a))
    }

    /// What an island shows: solid with glass off, else its paint over the window's paint over a white or black desktop.
    private func islands(dark: Bool) -> [(String, Rgba)] {
        let style = AppearanceStyle.defaults
        var off = style
        off.glass = false
        let window = resolve(.windowBackground, dark: dark), island = resolve(.islandFill, dark: dark)
        var out = [("island", off.islandPaint(island))]
        for (name, v) in [("white", Float(1)), ("black", Float(0))] {
            let back = over(style.windowPaint(window), Rgba(r: v, g: v, b: v))
            out.append(("glass island over \(name)", over(style.islandPaint(island), back)))
        }
        return out
    }

    private func check(_ inks: [(String, Color)], on fills: [(String, Rgba)], dark: Bool, atLeast: Double = 4.5) {
        for (inkName, ink) in inks {
            for (fillName, fill) in fills {
                let ratio = contrast(resolve(ink, dark: dark), fill)
                #expect(ratio >= atLeast, "\(dark ? "dark" : "light"): \(inkName) on \(fillName) is \(String(format: "%.2f", ratio))")
            }
        }
    }

    private func fills(_ list: [(String, Color)], dark: Bool) -> [(String, Rgba)] {
        list.map { ($0.0, resolve($0.1, dark: dark)) }
    }

    private static let steps: [(String, Color)] = [("cyan", .stepCyan), ("thinking", .thinkingInk), ("yellow", .stepYellow),
                                                   ("green", .stepGreen), ("orange", .stepOrange), ("red", .stepRed)]

    @Test(arguments: [false, true]) func textIsReadable(dark: Bool) {
        let theme = dark ? Theme.bismuthDark : Theme.bismuthLight
        let text = Color(theme.textPrimary.toRgba()), accent = Color(theme.accent.toRgba())
        let surfaces = islands(dark: dark) + fills([("bubble", .bubbleFill), ("card", .cardFill), ("code", .codeFill)], dark: dark)
        check([("text", text), ("quiet text", .mutedInk)] + Self.steps, on: surfaces, dark: dark)
        check([("accent", accent)], on: islands(dark: dark) + fills([("bubble", .bubbleFill)], dark: dark), dark: dark)
        check([("text", text)], on: fills([("button", .buttonFill), ("control", .controlFill)], dark: dark), dark: dark)
        check([("quiet text", .mutedInk)], on: fills([("control", .controlFill)], dark: dark), dark: dark)
        // The fit words on a picker's selected row.
        check([("cyan", .stepCyan), ("orange", .stepOrange)], on: fills([("control", .controlFill)], dark: dark), dark: dark)
        check([("text on accent", .onAccent)], on: fills([("accent", .accentFill)], dark: dark), dark: dark)
    }

    /// A queued message's tint lies over whatever the island shows.
    @Test(arguments: [false, true]) func textIsReadableOnTheQueuedTint(dark: Bool) {
        let theme = dark ? Theme.bismuthDark : Theme.bismuthLight
        var tint = resolve(.accentFill, dark: dark)
        tint.a = 0.15
        check([("text", Color(theme.textPrimary.toRgba())), ("quiet text", .mutedInk)],
              on: islands(dark: dark).map { ("queued tint on \($0.0)", over(tint, $0.1)) }, dark: dark)
    }

    @Test(arguments: [false, true]) func statusInksAreReadableOnTheirTints(dark: Bool) {
        for (name, ink, tint) in [("thinking", Color.thinkingInk, Color.thinkingTint), ("error", .errorInk, .errorTint),
                                  ("warn", .warnInk, .warnTint)] {
            check([(name, ink)], on: fills([("\(name) tint", tint)], dark: dark), dark: dark)
        }
        check([("warning", .warningInk), ("error", .errorInk)], on: islands(dark: dark), dark: dark)
        // The percent of a limit that is filling up, on its card.
        check([("warning", .warningInk), ("error", .errorInk)], on: fills([("card", .cardFill)], dark: dark), dark: dark)
    }

    @Test(arguments: [false, true]) func popoversAndBorderedButtonsAreReadable(dark: Bool) {
        let theme = dark ? Theme.bismuthDark : Theme.bismuthLight
        let text = ("text", Color(theme.textPrimary.toRgba()))
        check([text, ("quiet text", .mutedInk)] + Self.steps, on: [("surface", theme.surface.toRgba())], dark: dark)
        check([text], on: [("secondary surface", theme.surfaceSecondary.toRgba())], dark: dark)
    }

    /// Icons on the hover fill are graphics, not text: 3:1.
    @Test(arguments: [false, true]) func iconsShowOnTheHoverFill(dark: Bool) {
        check([("quiet", .mutedInk), ("accent", .accentFill)] + Self.steps, on: fills([("hover", .hoverFill)], dark: dark),
              dark: dark, atLeast: 3)
    }

    @Test func themesCarryTheTable() {
        func same(_ themed: Hsla?, _ color: Color, _ dark: Bool) -> Bool {
            guard let a = themed?.toRgba() else { return false }
            let b = resolve(color, dark: dark)
            return abs(a.r - b.r) < 0.002 && abs(a.g - b.g) < 0.002 && abs(a.b - b.b) < 0.002 && a.a == b.a
        }
        for dark in [false, true] {
            let theme = dark ? Theme.bismuthDark : Theme.bismuthLight
            #expect(same(theme.accent, .accentFill, dark))
            #expect(same(theme.textSecondary, .mutedInk, dark))
            #expect(same(theme.surface, .islandFill, dark))
            #expect(same(theme.surfaceSecondary, .controlFill, dark))
        }
    }
}
