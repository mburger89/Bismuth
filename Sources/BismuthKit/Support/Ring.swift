import BismuthWire
import MetalUI

/// How full something is: a track circle with an arc from the top, clockwise. 14 points across.
struct Ring: Component {
    let percent: Int
    let level: ContextLevel
    /// Replaces the level's ink, with a faint track of the same ink (a chat's "working" mark).
    let ink: Color?

    init(percent: Int, level: ContextLevel, ink: Color? = nil) {
        self.percent = percent
        self.level = level
        self.ink = ink
    }

    /// Quiet, then amber from 70%, then red from 85%.
    static func ink(_ level: ContextLevel) -> Color {
        switch level {
        case .normal: .mutedInk
        case .amber: .warningInk
        case .red: .errorInk
        }
    }

    static func fraction(_ percent: Int) -> Double { Double(min(max(percent, 0), 100)) / 100 }

    var content: some ElementGroup {
        ZStack {
            Circle().stroke(ink?.opacity(0.28) ?? Color.track, lineWidth: Pixels(2)).frame(width: Pixels(12), height: Pixels(12))
            Circle().trim(from: 0, to: Self.fraction(percent))
                .stroke(ink ?? Self.ink(level), lineWidth: Pixels(2))
                .frame(width: Pixels(12), height: Pixels(12))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: Pixels(14), height: Pixels(14))
    }
}
