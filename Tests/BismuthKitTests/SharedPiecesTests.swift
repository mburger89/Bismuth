import AppKit
@testable import BismuthKit
import BismuthWire
import Foundation
import MetalUI
import MetalUITesting
import Testing

@Suite struct HelpIconTests {
    /// Pairs that share a picture on purpose: the same thing said in two places.
    private static let shared: [Set<HelpIcon>] = [
        [.add, .addFile], [.markSafe, .permissions, .permissionsTab], [.again, .answerAgain],
        [.leavesThisMac, .agentsTab],
        [.newChat, .editTask], [.remove, .takeOff],
    ]

    @Test func everyIconHasWordsAndAPicture() {
        for icon in HelpIcon.allCases {
            #expect(!icon.words.isEmpty, "\(icon)")
            #expect(NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil) != nil, "\(icon): \(icon.symbol)")
        }
    }

    @Test func noTwoIconsShareASymbolByAccident() {
        for (symbol, icons) in Dictionary(grouping: HelpIcon.allCases, by: \.symbol) where icons.count > 1 {
            #expect(Self.shared.contains { Set(icons).isSubset(of: $0) }, "\(symbol): \(icons)")
        }
    }
}

@Suite struct BubbleShapeTests {
    @Test func theLastOfARunHasASmallCornerNearTheSender() {
        let big = Pixels(18), small = Pixels(5)
        #expect(BubbleShape.radii(.sent, lastOfRun: true)
            == RectangleCornerRadii(topLeading: big, bottomLeading: big, bottomTrailing: small, topTrailing: big))
        #expect(BubbleShape.radii(.reply, lastOfRun: true)
            == RectangleCornerRadii(topLeading: big, bottomLeading: small, bottomTrailing: big, topTrailing: big))
        let round = RectangleCornerRadii(topLeading: big, bottomLeading: big, bottomTrailing: big, topTrailing: big)
        #expect(BubbleShape.radii(.sent, lastOfRun: false) == round)
        #expect(BubbleShape.radii(.reply, lastOfRun: false) == round)
    }
}

@MainActor private final class Clicks { var count = 0 }

@MainActor
@Suite struct IconButtonTests {
    private func window(_ root: @escaping @MainActor () -> some Element) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(200), height: Pixels(200)), content: root)
        w.tick(); w.tick()
        return w
    }

    private func draws(_ w: TestWindow, _ c: Rgba) -> Bool {
        w.allRects.contains { r in
            let h = r.background
            let b = Hsla(h: h.h, s: h.s, l: h.l, a: h.a).toRgba()
            return abs(b.r - c.r) < 0.01 && abs(b.g - c.g) < 0.01 && abs(b.b - c.b) < 0.01 && abs(b.a - c.a) < 0.01
        }
    }

    @Test func itIsASquareNamedByItsHelpWords() throws {
        let clicks = Clicks()
        let w = try window { VStack { IconButton(.remove, id: "x") { clicks.count += 1 } } }
        let button = try w.element(identifier: "x")
        #expect(button.label == "Remove" && button.hint == "Remove")
        #expect(button.frame.size == Size(width: Pixels(28), height: Pixels(28)))
        try w.click(button)
        #expect(clicks.count == 1)
    }

    @Test func aRowCanSayItsOwnWordsAndAskForASmallerButton() throws {
        let w = try window { VStack { IconButton(.again, help: "Restart calendar", id: "x", size: 20) {} } }
        let button = try w.element(identifier: "x")
        #expect(button.label == "Restart calendar" && button.hint == "Restart calendar")
        #expect(button.frame.size == Size(width: Pixels(20), height: Pixels(20)))
    }

    @Test func pointingAtItFillsItUntilThePointerLeaves() throws {
        let hover = Rgba(hex: 0xCFD3DB)
        let w = try window { VStack { IconButton(.edit, id: "x") {} } }
        #expect(!draws(w, hover))
        try w.hover(w.element(identifier: "x"))
        w.tick(); w.tick()
        #expect(draws(w, hover))
        w.exitPointer()
        w.tick(); w.tick()
        #expect(!draws(w, hover))
    }

    private struct Parent: Component, Equatable {
        nonisolated static func == (a: Parent, b: Parent) -> Bool { true }
        let builds: Clicks
        var content: some ElementGroup {
            builds.count += 1
            return VStack { IconButton(.edit, id: "x") {} }
        }
    }

    @Test func pointingAtItDoesNotRebuildWhatHoldsIt() throws {
        let builds = Clicks()
        let w = try window { VStack { Parent(builds: builds).equatable() } }
        let button = try w.element(identifier: "x")
        let before = builds.count
        #expect(before > 0)
        try w.hover(button)
        w.tick(); w.tick()
        #expect(draws(w, Rgba(hex: 0xCFD3DB)), "the pointer is on it")
        w.exitPointer()
        w.tick(); w.tick()
        #expect(builds.count == before)
    }

    @Test func aDisabledOneDoesNothingAndDoesNotFill() throws {
        let clicks = Clicks()
        let w = try window { VStack { IconButton(.edit, id: "x", isDisabled: true) { clicks.count += 1 } } }
        let button = try w.element(identifier: "x")
        #expect(!button.isEnabled)
        try w.click(button)
        try w.hover(button)
        w.tick(); w.tick()
        #expect(clicks.count < 1 && !draws(w, Rgba(hex: 0xCFD3DB)))
    }
}

@MainActor
@Suite struct RingTests {
    @Test func theArcInkFollowsTheLevel() {
        #expect(Ring.ink(.normal) == .mutedInk)
        #expect(Ring.ink(.amber) == .warningInk)
        #expect(Ring.ink(.red) == .errorInk)
    }

    private func drawn(_ percent: Int) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(100), height: Pixels(100))) {
            VStack { Ring(percent: percent, level: .normal) }
        }
        w.tick(); w.tick()
        return w
    }

    /// The track is a stroked rect; the arc is the one raster on top of it.
    @Test func itDrawsATrackAndAnArc() throws {
        let empty = try drawn(0), half = try drawn(50)
        #expect(empty.allImages.isEmpty)
        #expect(half.allImages.count == 1, "the arc")
        #expect(half.allRects.contains { $0.bounds.size.width == $0.bounds.size.height && $0.borderWidths.top > 0 }, "the track")
        #expect(Ring.fraction(-5) == 0 && Ring.fraction(19) == 0.19 && Ring.fraction(140) == 1)
    }
}
