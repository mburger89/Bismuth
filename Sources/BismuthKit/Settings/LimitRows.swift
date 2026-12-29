import BismuthWire
import MetalUI

/// One limit in a settings card: its name, when it starts again, how full it is, and a bar. VoiceOver reads it as one
/// sentence.
struct LimitRowView: Component {
    let row: LimitFigures.Row
    let id: String

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(13)) {
            // A narrow window puts the time under the name.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Pixels(12)) {
                    name
                    Spacer()
                    again
                    used.frame(minWidth: Pixels(84), alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: Pixels(2)) {
                    HStack(spacing: Pixels(12)) {
                        name
                        Spacer()
                        used
                    }
                    again
                }
            }
            if let percent = row.percent {
                LimitBar(percent: percent, level: row.level)
            }
        }
        .padding(Edges(top: Pixels(11), right: Pixels(0), bottom: Pixels(15), left: Pixels(0)))
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spoken)
        .accessibilityIdentifier(id)
    }

    private var name: some ElementGroup {
        Text(verbatim: row.name).font(size: 13).lineLimit(1)
    }

    private var again: some ElementGroup {
        Text(verbatim: row.startsAgain ?? "").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
    }

    private var used: some ElementGroup {
        Text(verbatim: row.used ?? LimitFigures.notReported).font(size: 13).lineLimit(1)
            .foregroundColor(row.used == nil ? .mutedInk : row.level == .normal ? .primary : Ring.ink(row.level))
    }
}

/// How full a limit is: accent, then amber and red as the context figures.
struct LimitBar: Component {
    let percent: Int
    let level: ContextLevel
    var height: Float = 6

    var content: some ElementGroup {
        ZStack {
            Capsule().fill(Color.track)
            LimitFill(fraction: Ring.fraction(percent)).fill(level == .normal ? Color.accentFill : Ring.ink(level))
        }
        .frame(maxWidth: .infinity)
        .frame(height: Pixels(height))
        .accessibilityHidden(true)
    }
}

private struct LimitFill: Shape {
    let fraction: Double

    func geometry(in rect: Bounds<Pixels>) -> ShapeGeometry {
        let part = Bounds(origin: rect.origin,
                          size: Size(width: Pixels(rect.size.width.value * Float(fraction)), height: rect.size.height))
        return .roundedRectangle(part, cornerRadii: Corners(all: Pixels(rect.size.height.value / 2)), style: .circular)
    }
}
