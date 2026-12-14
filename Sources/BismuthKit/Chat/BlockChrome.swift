// Adapted from Alloy BlockChrome.swift at ff5563e
import MetalUI

/// The shared frame of a transcript block: a header row (kind icon, title, summary) over an optional body, on the
/// kind's tint. Clicking the header toggles `collapsed` when one is given; the body shows while expanded. The header
/// is identified `block-header-<id>`.
struct BlockChrome<Pinned: ElementGroup, Body: ElementGroup>: Component {
    let kind: BlockKind
    let title: String
    let summary: String
    /// A badge at the header's trailing edge (a tool's status); empty for none.
    let chip: String
    let chipInk: Color
    let chipTint: Color?
    /// Shows the red `Unsandboxed` chip before the status chip.
    let unsandboxed: Bool
    let collapsed: Binding<Bool>?
    let id: String
    /// Shown under the header whether or not the block is collapsed.
    let pinned: Pinned
    let body: Body

    init(kind: BlockKind, title: String, summary: String = "", chip: String = "", chipInk: Color = .mutedInk, chipTint: Color? = nil,
         unsandboxed: Bool = false,
         collapsed: Binding<Bool>? = nil, id: String, @ElementBuilder pinned: () -> Pinned, @ElementBuilder body: () -> Body) {
        self.kind = kind; self.title = title; self.summary = summary
        self.chip = chip; self.chipInk = chipInk; self.chipTint = chipTint
        self.unsandboxed = unsandboxed
        self.collapsed = collapsed; self.id = id; self.pinned = pinned(); self.body = body()
    }

    var content: some ElementGroup {
        let style = BlockStyle.style(kind)
        let collapsed = collapsed
        let isCollapsed = collapsed?.wrappedValue ?? false
        VStack(alignment: .leading, spacing: Pixels(6)) {
            HStack(spacing: Pixels(8)) {
                if collapsed != nil {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10)).foregroundColor(.mutedInk).accessibilityHidden(true)
                }
                Image(systemName: style.icon).font(.system(size: 12)).foregroundColor(style.ink).accessibilityHidden(true)
                Text(verbatim: title).font(size: 12)
                if !summary.isEmpty {
                    Text(verbatim: summary).font(size: 12).foregroundColor(.mutedInk)
                }
                Spacer()
                if unsandboxed {
                    Text(verbatim: "Unsandboxed").font(size: 11).foregroundColor(.errorInk).padding(inset(6, 2))
                        .background(Color.errorTint).cornerRadius(Pixels(6))
                        .accessibilityIdentifier("tool.unsandboxed")
                }
                if !chip.isEmpty {
                    Text(verbatim: chip).font(size: 11).foregroundColor(chipInk).padding(inset(6, 2))
                        .background(chipTint ?? .clear).cornerRadius(Pixels(6))
                        .accessibilityIdentifier("block-chip-\(id)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onTapGesture { if let collapsed { collapsed.wrappedValue.toggle() } }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("block-header-\(id)")
            pinned
            if !isCollapsed {
                body
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset(10, 8))
        .background(style.tint)
        .cornerRadius(Pixels(8))
    }
}

extension BlockChrome where Pinned == EmptyGroup {
    init(kind: BlockKind, title: String, summary: String = "", chip: String = "", chipInk: Color = .mutedInk, chipTint: Color? = nil,
         unsandboxed: Bool = false,
         collapsed: Binding<Bool>? = nil, id: String, @ElementBuilder body: () -> Body) {
        self.init(kind: kind, title: title, summary: summary, chip: chip, chipInk: chipInk, chipTint: chipTint,
                  unsandboxed: unsandboxed, collapsed: collapsed, id: id, pinned: { EmptyGroup() }, body: body)
    }
}
