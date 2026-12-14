import BismuthCore
import Foundation
import MetalUI

/// The line a compaction leaves in the transcript, identified `compaction-<id>`: how many earlier steps the task card
/// now holds, and a toggle (`show-summary-<id>`) for the summary text below it (`summary-<id>`). A skipped summary has
/// no toggle: there is nothing to show. Open state lives in `ChatUIState.summariesShown`, read through `@Observable`.
struct CompactionDivider: Component, @MainActor Equatable {
    let id: String
    let record: CompactionRecord
    /// The steps this compaction newly covers, not the cumulative `record.coveredSteps`.
    let steps: Int
    let ui: ChatUIState

    static func == (l: CompactionDivider, r: CompactionDivider) -> Bool {
        l.id == r.id && l.record == r.record && l.steps == r.steps && l.ui === r.ui
    }

    /// The divider's words, without the toggle.
    static func caption(steps: Int, skipped: Bool) -> String {
        let kept = "\(steps) earlier \(steps == 1 ? "step" : "steps") kept on the task card"
        return skipped ? "Compacted · summary skipped · \(kept)" : "Compacted · \(kept)"
    }

    var content: some ElementGroup {
        let ui = ui, id = id
        let shown = ui.summariesShown.contains(id) && !record.summarySkipped
        VStack(alignment: .leading, spacing: Pixels(6)) {
            HStack(spacing: Pixels(8)) {
                Text(verbatim: Self.caption(steps: steps, skipped: record.summarySkipped)).font(size: 12).foregroundColor(.mutedInk)
                if !record.summarySkipped {
                    Text(verbatim: "·").font(size: 12).foregroundColor(.mutedInk).accessibilityHidden(true)
                    Button {
                        if ui.summariesShown.contains(id) { ui.summariesShown.remove(id) } else { ui.summariesShown.insert(id) }
                    } label: {
                        Text(verbatim: shown ? "Hide summary" : "Show summary").font(size: 12).foregroundColor(.mutedInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("show-summary-\(id)")
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compaction-\(id)")
            if shown {
                VStack(alignment: .leading, spacing: 0) {
                    MarkdownText(blockID: "summary-\(id)", text: record.summary, cache: ui.markdownCache).equatable()
                }
                .textSelection(.enabled)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("summary-\(id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset(10, 6))
    }
}
