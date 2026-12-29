import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

@MainActor @Observable
private final class TintHost: ChatHost {
    var log = ChatLog()
    var isGenerating = true
    var queue = MessageQueue()
    var cardState = TaskCardState()
    let ui = ChatUIState()

    func send(_ text: String) {}
    func stop() {}
    func rerunLast() {}
    func edit(_ userBlockID: String, newText: String) {}
}

/// A queued message's bubble has a light tint of its outline, in each of its states.
@MainActor
@Suite struct QueuedTintTests {
    private func sameHue(_ a: MUIHsla, _ b: Rgba) -> Bool {
        let got = Hsla(h: a.h, s: a.s, l: a.l, a: a.a).toRgba()
        return abs(got.r - b.r) < 0.02 && abs(got.g - b.g) < 0.02 && abs(got.b - b.b) < 0.02
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func theBubbleIsTintedToItsShape(dark: Bool) async throws {
        let host = TintHost()
        host.log.appendUser("go")
        let queued = host.queue.add(text: "queued", images: [], holder: .window)
        let steering = host.queue.add(text: "steering", images: [], holder: .window)
        _ = host.queue.markSteering(steering)
        let taken = host.queue.add(text: "taken", images: [], holder: .window)
        _ = host.queue.markTaken(taken, by: .window, label: "iPhone")
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600)), colorScheme: dark ? .dark : .light) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .theme(dark ? .bismuthDark : .bismuthLight)
        }
        window.recordsDrawnText = true
        try await window.runUntil { (try? window.element(label: "taken")) != nil }
        window.tick()
        var env = EnvironmentValues()
        env.colorScheme = dark ? .dark : .light
        let resolved = Color.accentFill.resolve(in: env)
        let accent = Rgba(r: resolved.red, g: resolved.green, b: resolved.blue, a: 1)
        // A bubble that can be clicked is a button; a taken one is its text, out to the padding.
        var bubbles = try [queued, steering].map { try window.element(identifier: "queue-text-\($0)").frame }
        let words = try window.element(label: "taken").frame
        bubbles.append(Bounds(origin: Point(x: words.minX - Pixels(BubbleMetrics.paddingH), y: words.minY - Pixels(BubbleMetrics.paddingV)),
                              size: Size(width: words.size.width + Pixels(2 * BubbleMetrics.paddingH),
                                         height: words.size.height + Pixels(2 * BubbleMetrics.paddingV))))
        for (name, bubble) in zip(["queued", "steering", "taken"], bubbles) {
            let fills = window.allRects.filter {
                abs($0.bounds.origin.x - bubble.minX.value) < 1 && abs($0.bounds.origin.y - bubble.minY.value) < 1
                    && abs($0.bounds.size.width - bubble.size.width.value) < 1 && abs($0.bounds.size.height - bubble.size.height.value) < 1
                    && sameHue($0.background, accent)
            }
            #expect(fills.contains { abs($0.background.a - 0.15) < 0.01 }, "\(name): \(fills.map(\.background.a))")
        }
    }
}
