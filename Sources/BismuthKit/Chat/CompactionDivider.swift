import BismuthCore
import Foundation
import MetalUI

/// The line a compaction leaves in the transcript, identified `compaction-<id>`: "Shortened" and an icon
/// (`show-summary-<id>`) that opens the summary in a bubble below (`summary-<id>`). A skipped summary has no icon: there
/// is nothing to show. Open state lives in `ChatUIState.summariesShown`, read through `@Observable`.
struct CompactionDivider: Component, @MainActor Equatable {
    let id: String
    let record: CompactionRecord
    /// The steps this compaction newly covers, not the cumulative `record.coveredSteps`.
    let steps: Int
    let ui: ChatUIState

    static func == (l: CompactionDivider, r: CompactionDivider) -> Bool {
        l.id == r.id && l.record == r.record && l.steps == r.steps && l.ui === r.ui
    }

    /// What the line says in full, to VoiceOver; shown as it is when there is no summary to open.
    static func caption(steps: Int, skipped: Bool) -> String {
        let what = skipped ? "Shortened, without a summary." : "Shortened."
        return steps == 0 ? what : "\(what) \(count(steps))"
    }

    private static func count(_ steps: Int) -> String {
        "\(steps) earlier \(steps == 1 ? "step is" : "steps are") on the task card."
    }

    var content: some ElementGroup {
        let ui = ui, id = id
        let shown = ui.summariesShown.contains(id) && !record.summarySkipped
        let caption = Self.caption(steps: steps, skipped: record.summarySkipped)
        VStack(alignment: .leading, spacing: Pixels(6)) {
            HStack(spacing: Pixels(4)) {
                Text(verbatim: record.summarySkipped ? caption : "Shortened").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityLabel(caption)
                if !record.summarySkipped {
                    IconButton(.showSummary, help: shown ? "Hide the summary" : nil, id: "show-summary-\(id)") {
                        if ui.summariesShown.contains(id) { ui.summariesShown.remove(id) } else { ui.summariesShown.insert(id) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compaction-\(id)")
            if shown {
                VStack(alignment: .leading, spacing: Pixels(8)) {
                    if steps > 0 {
                        Text(verbatim: Self.count(steps)).font(size: 11).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("summary-steps-\(id)")
                    }
                    MarkdownText(blockID: "summary-\(id)", text: record.summary, cache: ui.markdownCache).equatable()
                }
                .textSelection(.enabled)
                .padding(inset(BubbleMetrics.paddingH, BubbleMetrics.paddingV))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .center) { BubbleShape.shape(.reply, lastOfRun: true).fill(Color.bubbleFill) }
                .frame(maxWidth: Pixels(BubbleMetrics.maxWidth), alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("summary-\(id)")
                .lineSpacing(TextSpacing.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
