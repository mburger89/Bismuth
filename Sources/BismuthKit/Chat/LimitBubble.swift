import MetalUI

/// The reply that a reached limit turned down: which limit, and when it starts again. VoiceOver reads it as one text.
struct LimitBubble: Component, @MainActor Equatable {
    let notice: LimitNotice
    var lastOfRun = true

    var content: some ElementGroup {
        let notice = notice, lastOfRun = lastOfRun
        VStack(alignment: .leading, spacing: Pixels(6)) {
            Text(verbatim: notice.title).font(size: 14).foregroundColor(.errorInk).lineSpacing(TextSpacing.prose)
            if let detail = notice.detail {
                Text(verbatim: detail).font(size: 13).lineSpacing(TextSpacing.detail)
            }
        }
        .padding(inset(BubbleMetrics.paddingH, 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .center) { BubbleShape.shape(.reply, lastOfRun: lastOfRun).fill(Color.bubbleFill) }
        .frame(maxWidth: Pixels(BubbleMetrics.maxWidth), alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([notice.title, notice.detail].compactMap(\.self).joined(separator: ". "))
        .accessibilityIdentifier("block-\(notice.noticeID)")
    }
}
