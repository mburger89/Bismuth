import MetalUI

/// The row above the prompt box while a compaction runs: the word, then a thin determinate bar. It takes the progress by
/// value, so it re-runs only when the (coarse) progress moves, and a keystroke leaves it alone.
struct CompactingBar: Component, @MainActor Equatable {
    let progress: Double

    var content: some ElementGroup {
        let progress = progress
        HStack(spacing: Pixels(8)) {
            Text("Compacting").foregroundColor(.mutedInk)
            ProgressView(value: progress)
                .accessibilityIdentifier("compacting-bar")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compacting")
    }

    static func == (a: Self, b: Self) -> Bool { a.progress == b.progress }
}
