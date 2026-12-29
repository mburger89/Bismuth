import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import Testing

@Suite struct AppearanceStyleTests {
    private func resolve(_ color: Color, dark: Bool) -> Rgba {
        var env = EnvironmentValues()
        env.colorScheme = dark ? .dark : .light
        let r = color.resolve(in: env)
        return Rgba(r: r.red, g: r.green, b: r.blue, a: r.opacity)
    }

    private func luminance(_ c: Rgba) -> Double {
        func lin(_ v: Float) -> Double { let d = Double(v); return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    private func contrast(_ a: Rgba, _ b: Rgba) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `top` over an opaque `bottom`.
    private func over(_ top: Rgba, _ bottom: Rgba) -> Rgba {
        let a = top.a
        return Rgba(r: top.r * a + bottom.r * (1 - a), g: top.g * a + bottom.g * (1 - a), b: top.b * a + bottom.b * (1 - a))
    }

    @Test func defaultsMatchAlloy() {
        let s = AppearanceStyle.defaults
        #expect(s.gutter == 6 && s.cornerRadius == 10 && s.islandOpacity == 0.70 && s.controlOpacity == 0.60)
        #expect(s.controlBlur == .heavy && s.pillButtons)
        #expect(abs(s.windowTintOpacity - 0.95) < 1e-9)
        var off = s
        off.glass = false
        #expect(off.windowTintOpacity == 1 && !off.windowSeeThrough)
        #expect(s.titleIslandHeight == 38 && s.titleBandHeight == 50 && s.titleControlsLeading == 20)
        #expect(s.buttonCornerRadius == 999 && s.buttonPaddingHorizontal == 11 && s.buttonPaddingVertical == 4)
        #expect(s.buttonFillOpacity == 0.30 && s.buttonPressedOpacity == 0.60)
        #expect(s.titleLightsSpacer(rightEdge: 0) == 20 + 60 + 8 - 6)
    }

    @Test func paintsFoldShadeAndSheenOnlyWhileSeeThrough() {
        let s = AppearanceStyle.defaults
        var off = s
        off.glass = false
        for hex: UInt32 in [0xD3D6DD, 0x191A21, 0xFFFFFF, 0x282A36] {
            let c = Rgba(hex: hex)
            // Window: tint 0.95, black shade 0.20 over it.
            let tint = 0.95, shade = 0.20
            let wa = 1 - (1 - shade) * (1 - tint)
            let wk = Float((1 - shade) * tint / wa)
            let w = s.windowPaint(c)
            #expect(abs(Double(w.a) - wa) < 1e-6)
            #expect(abs(w.r - c.r * wk) < 1e-6 && abs(w.g - c.g * wk) < 1e-6 && abs(w.b - c.b * wk) < 1e-6)
            // Island: opacity 0.70, white sheen 0.05 over it.
            let op = 0.70, sheen = 0.05
            let ia = 1 - (1 - op) * (1 - sheen)
            let i = s.islandPaint(c)
            #expect(abs(Double(i.a) - ia) < 1e-6)
            #expect(abs(Double(i.r) - (sheen + (1 - sheen) * op * Double(c.r)) / ia) < 1e-6)
            #expect(abs(Double(i.b) - (sheen + (1 - sheen) * op * Double(c.b)) / ia) < 1e-6)
            #expect(off.windowPaint(c) == c && off.islandPaint(c) == c)
        }
    }

    @Test func tokensCarryTheDefaultPaints() {
        for dark in [false, true] {
            let window = resolve(.windowBackground, dark: dark), island = resolve(.islandFill, dark: dark)
            let wp = resolve(.windowPaint, dark: dark), ip = resolve(.islandPaint, dark: dark)
            let ew = AppearanceStyle.defaults.windowPaint(window), ei = AppearanceStyle.defaults.islandPaint(island)
            #expect(abs(wp.a - ew.a) < 0.01 && abs(wp.r - ew.r) < 0.01)
            #expect(abs(ip.a - ei.a) < 0.01 && abs(ip.r - ei.r) < 0.01)
        }
    }

    @Test func newFillsKeepTextReadable() {
        for dark in [false, true] {
            // Primary text is the theme's textPrimary: the scheme's theme, which the test environment cannot select.
            let ink = [resolve(.mutedInk, dark: dark), (dark ? Theme.bismuthDark : Theme.bismuthLight).textPrimary.toRgba()]
            for fill in [Color.islandFill, .cardFill, .controlFill] {
                let f = resolve(fill, dark: dark)
                for text in ink { #expect(contrast(text, f) >= 4.5, "dark \(dark) \(text) on \(f) = \(contrast(text, f))") }
            }
            #expect(contrast(resolve(.cardFill, dark: dark), resolve(.islandFill, dark: dark)) > 1.03)
            // The real stack over the see-through extremes: islandPaint over windowPaint over white and over black.
            for desktop in [Rgba(r: 1, g: 1, b: 1), Rgba(r: 0, g: 0, b: 0)] {
                let window = over(resolve(.windowPaint, dark: dark), desktop)
                let island = over(resolve(.islandPaint, dark: dark), window)
                for text in ink { #expect(contrast(text, island) >= 4.5, "dark \(dark) desktop \(desktop.r) \(text) on \(island) = \(contrast(text, island))") }
            }
        }
    }
}

@Suite struct SavedGlassTests {
    @Test func savedGlassReadsTheFileSynchronously() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-glass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        #expect(!SettingsStore.savedGlass(in: file), "absent: off")
        try Data(#"{"glass":false}"#.utf8).write(to: file)
        #expect(!SettingsStore.savedGlass(in: file))
        try Data(#"{"glass":true}"#.utf8).write(to: file)
        #expect(SettingsStore.savedGlass(in: file))
        try Data("not json".utf8).write(to: file)
        #expect(!SettingsStore.savedGlass(in: file), "unreadable: off")
    }
}
