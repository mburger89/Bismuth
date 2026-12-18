import BismuthCore
import BismuthWire
import Foundation
import MetalUI

/// The line under the prompt box: the chosen model, the window's fill and the last reply's speed. Its own skippable
/// component: it takes the status as a value, so it redraws only when a shown figure changes, never on a keystroke.
struct StatusLine<Host: ChatHost>: Component, @MainActor Equatable {
    let host: Host
    let status: ChatStatus
    let style: AppearanceStyle

    /// The ink of the context figure: muted, then amber from 70%, then red from 85%.
    static func ink(_ level: ContextLevel) -> Color {
        switch level {
        case .normal: .mutedInk
        case .amber: .warningInk
        case .red: .errorInk
        }
    }

    var content: some ElementGroup {
        let host = host, status = status
        let separator = ChatStatus.separator
        HStack(spacing: Pixels(0)) {
            // The model name gives way first: priority 0 against the figures' 1.
            Button { host.openModelPicker() } label: {
                Text(status.modelName ?? "Choose a model").lineLimit(1)
            }
            .buttonStyle(.plain)
            .layoutPriority(0)
            .accessibilityIdentifier("status-model")
            if let context = status.contextBarText, let percent = status.contextPercent, let level = status.contextLevel {
                Text(separator).lineLimit(1).layoutPriority(1).accessibilityHidden(true)
                HStack(spacing: Pixels(0)) {
                    Text("Ctx ").lineLimit(1)
                    Text(context).lineLimit(1).foregroundColor(Self.ink(level))
                }
                .layoutPriority(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Context \(percent)%")
                .accessibilityIdentifier("status-context")
            }
            if let speed = status.speedText {
                Text(separator).lineLimit(1).layoutPriority(1).accessibilityHidden(true)
                Text(speed).lineLimit(1).layoutPriority(1)
                    .accessibilityIdentifier("status-speed")
            }
        }
        .font(.system(size: 12))
        .foregroundColor(.mutedInk)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("status-line")
    }

    static func == (a: Self, b: Self) -> Bool { a.host === b.host && a.status == b.status && a.style == b.style }
}
