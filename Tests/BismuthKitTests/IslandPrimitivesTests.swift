@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct IslandPrimitivesTests {
    private static let island = (identifier: "test.island", size: Size(width: Pixels(200), height: Pixels(80)))

    private func window(reduceTransparency: Bool = false, style: AppearanceStyle = .defaults,
                        _ root: @escaping @MainActor () -> some Element) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(400), height: Pixels(300)), content: root)
        if reduceTransparency { w.setReduceTransparency(true) }
        w.tick(); w.tick()
        return w
    }

    /// Whether the last frame draws a rect of this colour (within rounding) and no smaller than `minWidth`.
    private func draws(_ w: TestWindow, _ c: Rgba, minWidth: Float = 50) -> Bool {
        w.allRects.contains { r in
            let h = r.background
            let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
            let near = abs(b.r - c.r) < 0.01 && abs(b.g - c.g) < 0.01 && abs(b.b - c.b) < 0.01 && abs(b.a - c.a) < 0.01
            return r.bounds.size.width >= minWidth && near
        }
    }

    private struct BackdropRoot: Component {
        let style: AppearanceStyle
        var content: some ElementGroup { WindowBackdropView(style: style).equatable() }
    }

    private func fixture(_ style: AppearanceStyle) -> some Element {
        VStack(spacing: 10) {
            Text("island content").frame(width: Self.island.size.width, height: Self.island.size.height)
                .island(style: style, identifier: Self.island.identifier)
            Text("bar").padding(10).frame(width: Self.island.size.width)
                .glassControl(style: style, cornerRadius: 10)
        }
    }

    private let islandSolid = Rgba(hex: 0xFFFFFF)
    private let controlSolid = Rgba(hex: 0xE3E6EC)

    @Test func backdropsDrawSolidUnderReduceTransparencyAndGlassOff() throws {
        let on = AppearanceStyle.defaults
        #expect(GlassLook.resolve(style: on, reduceTransparency: false, glassEnabled: true) == .glass(.regular, thickMaterial: true))
        #expect(GlassLook.resolve(style: on, reduceTransparency: true, glassEnabled: true) == .solid)
        #expect(GlassLook.resolve(style: on, reduceTransparency: false, glassEnabled: false) == .solid)
        var off = on
        off.glass = false
        #expect(GlassLook.resolve(style: off, reduceTransparency: false, glassEnabled: true) == .solid)

        let reduced = try window(reduceTransparency: true) { fixture(on) }
        #expect(draws(reduced, islandSolid), "island draws islandFill solid under Reduce Transparency")
        #expect(draws(reduced, controlSolid), "glass bar draws controlFill solid under Reduce Transparency")

        let glassOff = try window { fixture(off) }
        #expect(draws(glassOff, islandSolid), "island draws islandFill solid with glass off")
        #expect(draws(glassOff, controlSolid), "glass bar draws controlFill solid with glass off")

        let glassOn = try window { fixture(on) }
        #expect(!draws(glassOn, islandSolid), "a see-through island is not drawn opaque")
    }

    @Test func islandClipsItsContentAndNamesItsBackdrop() throws {
        let wide = try window {
            VStack {
                Color.red.frame(width: Pixels(500), height: Pixels(20))
                    .frame(width: Self.island.size.width, alignment: .leading)
                    .island(style: .defaults, identifier: Self.island.identifier)
            }
        }
        let frame = try wide.element(identifier: Self.island.identifier).frame
        #expect(abs(Float(frame.size.width.value) - 200) < 1)
        #expect(Float(frame.size.height.value) >= 20)
        let red = wide.allRects.filter { let h = $0.background; let c = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba(); return c.r > 0.8 && c.g < 0.5 && c.b < 0.5 }
        #expect(!red.isEmpty)
        #expect(red.allSatisfy { $0.contentMask.size.width <= Float(frame.size.width.value) + 0.5 },
                "content wider than the island is clipped to its frame")
    }

    @Test func backdropsAreSkippedWhileTheStyleHolds() {
        let a = AppearanceStyle.defaults
        var b = a
        b.cornerRadius = 12
        let island = IslandBackdrop(style: a, identifier: "x"), sameIsland = IslandBackdrop(style: a, identifier: "x")
        #expect(island == sameIsland)
        #expect(IslandBackdrop(style: a, identifier: "x") != IslandBackdrop(style: b, identifier: "x"))
        #expect(IslandBackdrop(style: a, identifier: "x") != IslandBackdrop(style: a, identifier: "y"))
        let glass = GlassBackdrop(style: a, cornerRadius: 10), sameGlass = GlassBackdrop(style: a, cornerRadius: 10)
        #expect(glass == sameGlass)
        #expect(GlassBackdrop(style: a, cornerRadius: 10) != GlassBackdrop(style: b, cornerRadius: 10))
        #expect(GlassBackdrop(style: a, cornerRadius: 10) != GlassBackdrop(style: a, cornerRadius: 8))
        let backdrop = WindowBackdropView(style: a), sameBackdrop = WindowBackdropView(style: a)
        #expect(backdrop == sameBackdrop)
        #expect(WindowBackdropView(style: a) != WindowBackdropView(style: b))
    }

    @Test func pillButtonUsesTheStyle() throws {
        let style = AppearanceStyle.defaults
        let w = try window {
            Button("Go") {}.buttonStyle(PillButtonStyle(style: style)).accessibilityIdentifier("pill")
        }
        let bare = try window { Text("Go").accessibilityIdentifier("bare") }
        let label = try bare.element(identifier: "bare").frame
        let pill = try w.element(identifier: "pill").frame
        let h = Float(style.buttonPaddingHorizontal), v = Float(style.buttonPaddingVertical)
        #expect(abs(Float(pill.size.width.value) - Float(label.size.width.value) - 2 * h) < 1.5)
        #expect(abs(Float(pill.size.height.value) - Float(label.size.height.value) - 2 * v) < 1.5)
        #expect(style.buttonPaddingHorizontal == 11 && style.buttonPaddingVertical == 4)
        let capsule = w.allRects.contains { r in
            r.cornerRadii.topLeft > 0 && abs(r.cornerRadii.topLeft - min(r.bounds.size.width, r.bounds.size.height) / 2) < 0.5
        }
        #expect(capsule, "buttonCornerRadius (999) clamps to a capsule")
    }

    @Test func windowBackdropPaintsOpaqueUnderReduceTransparency() throws {
        let reduced = try window(reduceTransparency: true) { VStack(spacing: 0) { BackdropRoot(style: .defaults) }.frame(maxWidth: .infinity, maxHeight: .infinity) }
        #expect(draws(reduced, Rgba(hex: 0xD3D6DD), minWidth: 300))
        var off = AppearanceStyle.defaults
        off.glass = false
        let solid = try window { VStack(spacing: 0) { BackdropRoot(style: off) }.frame(maxWidth: .infinity, maxHeight: .infinity) }
        #expect(draws(solid, Rgba(hex: 0xD3D6DD), minWidth: 300))
    }
}
