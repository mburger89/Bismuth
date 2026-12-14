import MetalUI

/// How a model sits in this Mac's memory, in the words the picker shows.
public enum FitBadgeKind: String, Equatable, Sendable {
    case fits = "Fits"
    case needsLimit = "Needs higher GPU limit"
    case tooBig = "Too big"
    case offline = "Offline"
}

/// The small pill beside a model: green when it fits, amber when the GPU limit must be raised, red when it cannot run, grey offline.
struct FitBadge: Component, Equatable {
    let kind: FitBadgeKind

    var content: some ElementGroup {
        let (tint, ink): (Color, Color) = switch kind {
        case .fits: (.okTint, .okInk)
        case .needsLimit: (.warnTint, .warnInk)
        case .tooBig: (.errorTint, .errorInk)
        case .offline: (.sidebarFill, .mutedInk)
        }
        Text(verbatim: kind.rawValue).font(size: 11).foregroundColor(ink).lineLimit(1)
            .padding(inset(8, 2))
            .background(tint)
            .cornerRadius(Pixels(8))
            .accessibilityIdentifier("fit-badge")
    }
}
