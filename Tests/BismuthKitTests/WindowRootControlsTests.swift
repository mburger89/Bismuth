@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// What the window roots give every control (the accent, help from the keyboard), and what the buttons add to it.
@MainActor
@Suite struct WindowRootControlsTests {
    private static func accent(_ dark: Bool) -> UInt32 { dark ? 0xBD93F9 : 0x644AC9 }

    private func sameColour(_ a: MUIHsla, _ hex: UInt32) -> Bool {
        let want = Rgba(hex: hex), got = Hsla(h: a.h, s: a.s, l: a.l, a: a.a).toRgba()
        return abs(want.r - got.r) < 0.02 && abs(want.g - got.g) < 0.02 && abs(want.b - got.b) < 0.02 && got.a > 0.98
    }

    private func fills(_ w: TestWindow, _ hex: UInt32, inside frame: Bounds<Pixels>) -> [MUIRect] {
        w.allRects.filter { r in
            let b = r.bounds
            return b.origin.x >= frame.minX.value - 1 && b.origin.y >= frame.minY.value - 1
                && b.origin.x + b.size.width <= frame.maxX.value + 1 && b.origin.y + b.size.height <= frame.maxY.value + 1
                && sameColour(r.background, hex)
        }
    }

    @Test(arguments: [false, true])
    func theSelectedSegmentTakesTheAccentWithItsOwnInk(dark: Bool) async throws {
        try await withFixture(withModels: false) { f in
            f.app.requestedSettingsTab = .permissions
            let w = try TestWindow(size: Size(width: Pixels(840), height: Pixels(720)), colorScheme: dark ? .dark : .light) {
                VStack(spacing: 0) { settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {})) }
                    .theme(dark ? .bismuthDark : .bismuthLight)
            }
            w.recordsDrawnText = true
            try await w.runUntil { (try? w.element(label: "Ask first")) != nil }
            w.tick()
            let segment = try w.element(label: "Ask first")
            #expect(!fills(w, Self.accent(dark), inside: segment.frame).isEmpty)
            let ink = w.drawnTextColors(in: segment).map { $0.toRgba() }
            #expect(!ink.isEmpty)
            #expect(ink.allSatisfy { dark ? $0.r + $0.g + $0.b < 0.1 : $0.r + $0.g + $0.b > 2.9 }, "\(ink)")
        }
    }

    private func buttons() throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(300), height: Pixels(120))) {
            VStack(spacing: 0) {
                HStack(spacing: Pixels(16)) {
                    IconButton(.addFile, id: "round", size: 32, cornerRadius: 16) {}
                    IconButton(.copy, id: "copy") {}
                }
                .padding(Pixels(20))
                .windowRoot()
            }
        }
        w.recordsDrawnText = true
        w.tick()
        return w
    }

    @Test func tabbingToAnIconShowsItsWords() throws {
        let w = try buttons()
        #expect(try !w.allDrawnText.contains("Copy"))
        w.typeKey(.tab)
        w.typeKey(.tab)
        w.advance(by: 1.5)
        w.tick()
        #expect(try w.allDrawnText.contains("Copy"))
    }

    @Test func theFocusRingFollowsTheButtonsCorners() throws {
        let w = try buttons()
        w.typeKey(.tab)
        w.tick()
        let ring = w.allRects.filter { $0.borderWidths.top == 2 }
        #expect(ring.count == 1)
        #expect(ring.first?.cornerRadii.topLeft == 16)
    }

    /// On an accent fill the ring is drawn in the accent's own ink.
    @Test func theRingOnAnAccentButtonIsNotTheAccent() throws {
        let w = try TestWindow(size: Size(width: Pixels(100), height: Pixels(80))) {
            VStack(spacing: 0) {
                IconButton(.send, id: "send", size: 30, ink: .onAccent, fill: .accentFill, cornerRadius: 15) {}
                    .padding(Pixels(20)).windowRoot().theme(.bismuthLight)
            }
        }
        w.typeKey(.tab)
        w.tick()
        let ring = try #require(w.allRects.first { $0.borderWidths.top == 2 })
        #expect(sameColour(ring.borderColor, 0xFFFFFF))
    }
}
