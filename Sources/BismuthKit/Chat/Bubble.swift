import MetalUI

/// Which side of the chat a bubble is on.
enum BubbleSide { case sent, reply }

struct BubbleShape {
    static let corner: Float = 18
    /// The corner nearest the sender, on the last bubble of a run.
    static let tail: Float = 5

    /// A bubble drawn in several rows has square corners where a row joins the one above or below.
    static func radii(_ side: BubbleSide, lastOfRun: Bool, joinedAbove: Bool = false,
                      joinedBelow: Bool = false) -> RectangleCornerRadii {
        let big = Pixels(corner), small = Pixels(lastOfRun ? tail : corner), square = Pixels(0)
        let top = joinedAbove ? square : big
        let leading = joinedBelow ? square : side == .reply ? small : big
        let trailing = joinedBelow ? square : side == .sent ? small : big
        return RectangleCornerRadii(topLeading: top, bottomLeading: leading, bottomTrailing: trailing, topTrailing: top)
    }

    @MainActor static func shape(_ side: BubbleSide, lastOfRun: Bool, joinedAbove: Bool = false,
                                 joinedBelow: Bool = false) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(cornerRadii: radii(side, lastOfRun: lastOfRun, joinedAbove: joinedAbove, joinedBelow: joinedBelow),
                               style: .circular)
    }
}
