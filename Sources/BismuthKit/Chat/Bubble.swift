import MetalUI

/// Which side of the chat a bubble is on.
enum BubbleSide { case sent, reply }

struct BubbleShape {
    static let corner: Float = 18
    /// The corner nearest the sender, on the last bubble of a run.
    static let tail: Float = 5

    static func radii(_ side: BubbleSide, lastOfRun: Bool) -> RectangleCornerRadii {
        let big = Pixels(corner), small = Pixels(lastOfRun ? tail : corner)
        return RectangleCornerRadii(topLeading: big, bottomLeading: side == .reply ? small : big,
                                    bottomTrailing: side == .sent ? small : big, topTrailing: big)
    }

    @MainActor static func shape(_ side: BubbleSide, lastOfRun: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(cornerRadii: radii(side, lastOfRun: lastOfRun), style: .circular)
    }
}
