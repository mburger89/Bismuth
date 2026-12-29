// Adapted from Alloy BlockChrome.swift at ff5563e
import MetalUI

/// The frame of a notice in the transcript: the kind's icon and the words, on its tint. The words are identified
/// `block-header-<id>`.
struct BlockChrome: Component {
    let kind: BlockKind
    let title: String
    let id: String

    var content: some ElementGroup {
        let style = BlockStyle.style(kind)
        HStack(spacing: Pixels(8)) {
            Image(systemName: style.icon).font(.system(size: 12)).foregroundColor(style.ink).accessibilityHidden(true)
            Text(verbatim: title).font(size: 12).lineSpacing(TextSpacing.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("block-header-\(id)")
        // The notice keeps the height it had with a body under its words.
        .padding(Edges(top: Pixels(10), right: Pixels(14), bottom: Pixels(16), left: Pixels(14)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.tint)
        .cornerRadius(Pixels(18))
        .bubbleWidth()
    }
}
