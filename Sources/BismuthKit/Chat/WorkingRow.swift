import Foundation
import MetalUI

/// The row at the end of the transcript, where the reply will appear: three pulsing dots, the words and the seconds. It takes the
/// state by value and keeps its own clock, so a tick rebuilds this row alone, and the clock stops when the row goes.
struct WorkingRow: Component, @MainActor Equatable {
    let state: WorkingState
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State private var now = Date.distantPast

    static func == (a: Self, b: Self) -> Bool { a.state == b.state }

    /// Four redraws a second make the pulse; with Reduce Motion only the seconds change.
    private static let pulseInterval = 0.25
    /// One slow fade out and back.
    private static let pulsePeriod = 2.0

    /// What the clock runs by; a change starts it again.
    private struct Ticks: Equatable {
        var since: Date
        var interval: Double
    }

    var content: some ElementGroup {
        let state = state
        let still = reduceMotion
        let clock = $now
        let ticks = Ticks(since: state.since, interval: still ? 1 : Self.pulseInterval)
        // Before the clock's first tick, the wait has only begun.
        let date = max(now, state.since)
        let elapsed = date.timeIntervalSince(state.since)
        HStack(spacing: Pixels(10)) {
            HStack(spacing: Pixels(3)) {
                ForEach(0..<3, id: \.self) { dot in
                    Circle().fill(Color.mutedInk)
                        .frame(width: Pixels(5), height: Pixels(5))
                        .opacity(still ? 1 : Self.dotOpacity(elapsed - Double(dot) * Self.pulseInterval))
                }
            }
            Text(verbatim: state.words).font(size: 13).foregroundColor(.stepCyan)
            if let seconds = state.seconds(at: date) {
                Text(verbatim: "\(seconds) s").font(size: 13).foregroundColor(.stepCyan)
            }
        }
        // VoiceOver reads the words, not the count. The element is the words, as the reply's words will stand.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.words)
        .accessibilityIdentifier("working")
        .padding(inset(14, 0))
        // As tall as a one-line bubble (17 pt of text), so the first words take its place without moving anything.
        .frame(height: Pixels(2 * BubbleMetrics.paddingV + 17))
        .background(Color.bubbleFill)
        .clipShape(BubbleShape.shape(.reply, lastOfRun: true))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: ticks) {
            while !Task.isCancelled {
                clock.wrappedValue = Date()
                // To the next whole step from the start, so the count turns over on the second.
                let elapsed = max(0, -ticks.since.timeIntervalSinceNow)
                try? await Task.sleep(for: .seconds(ticks.interval - elapsed.truncatingRemainder(dividingBy: ticks.interval)))
            }
        }
    }

    private static func dotOpacity(_ elapsed: Double) -> Float {
        Float(0.65 + 0.35 * cos(2 * .pi * elapsed / pulsePeriod))
    }
}
