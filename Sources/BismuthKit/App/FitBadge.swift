import MetalUI

/// How a model sits in this Mac's memory, in the words the picker shows.
public enum FitBadgeKind: String, Equatable, Sendable {
    case fits = "Fits"
    case needsLimit = "Needs higher GPU limit"
    case tooBig = "Too big"
    case offline = "Offline"
}

/// The words beside a model: cyan when it fits, orange when the GPU limit must be raised, red when it cannot run, grey offline.
struct FitBadge: Component, Equatable {
    let kind: FitBadgeKind

    var content: some ElementGroup {
        let ink: Color = switch kind {
        case .fits: .stepCyan
        case .needsLimit: .stepOrange
        case .tooBig: .stepRed
        case .offline: .mutedInk
        }
        Text(verbatim: kind.rawValue).font(size: 12).foregroundColor(ink).lineLimit(1)
            .accessibilityIdentifier("fit-badge")
    }
}
