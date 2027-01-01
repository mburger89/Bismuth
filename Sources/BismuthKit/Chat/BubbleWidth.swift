import MetalUI

/// How wide a bubble gets.
enum BubbleMetrics {
    /// A bubble may always be this wide, where the column is.
    static let leastLimit: Float = 520
    /// Past that it takes this share of the column.
    static let share: Float = 0.75
    static let paddingH: Float = 14
    static let paddingV: Float = 10
    /// Where two rows of one bubble meet, each has this much fill past its text and they overlap by `joinOverlap`, which
    /// leaves a paragraph's space (10) between the texts and no seam where a row ends between two pixels. A one-line part
    /// is so at least twice the corner radius tall: MetalUI draws a shorter one with that corner as a path, on the CPU.
    static let joinPadding: Float = 9
    static let joinOverlap: Float = 8

    /// The widest a bubble gets in a column `column` wide.
    static func limit(column: Float) -> Float { max(share * column, min(leastLimit, column)) }
}

/// Offers its content no more than the bubble limit of the width it is offered, on one side of it.
///
/// It answers the whole width, never the content's: a parent that offers its answer back must get the same limit.
/// `Hashable`, so MetalUI can match an unchanged row that holds it.
struct BubbleWidthLayout: ProposalLayout, Hashable {
    /// Room for buttons beside the bubble, added to its limit.
    var extra: Float = 0
    /// Room kept free on the other side, however narrow the column.
    var reserve: Float = 0
    var trailing = false

    private func offer(_ column: Double?) -> Double? {
        guard let column else { return nil }
        guard column.isFinite else { return Double(BubbleMetrics.leastLimit + extra) }
        let limit = Double(BubbleMetrics.limit(column: Float(column)) + extra)
        return max(0, min(column - Double(reserve), limit))
    }

    func sizeThatFits(proposal: ProposedSize, subviews: MeasurementSubviews) -> LayoutMeasurement {
        let offered = ProposedSize(width: offer(proposal.width), height: proposal.height)
        var answer = subviews.first?.sizeThatFits(offered) ?? LayoutMeasurement(size: SizeD(width: 0, height: 0))
        if let column = proposal.width, column.isFinite {
            answer.size.width = column
        } else {
            answer.size.width = min(answer.size.width, Double(BubbleMetrics.leastLimit + extra))
        }
        return answer
    }

    func placeSubviews(in bounds: LayoutRect, proposal: ProposedSize, subviews: PlacementSubviews) {
        let column = proposal.width.map { $0.isFinite ? bounds.width : $0 }
        let offered = ProposedSize(width: offer(column), height: proposal.height)
        for subview in subviews {
            subview.place(at: Point(x: trailing ? bounds.x + bounds.width : bounds.x, y: bounds.y),
                          anchor: trailing ? .topTrailing : .topLeading, proposal: offered)
        }
    }
}

extension ElementGroup {
    /// At most as wide as a bubble. The view must be offered the whole column; see ``BubbleWidthLayout``.
    func bubbleWidth(extra: Float = 0, reserve: Float = 0, trailing: Bool = false)
        -> ProposalLayoutContainer<BubbleWidthLayout, LegacyContent<Self>> {
        BubbleWidthLayout(extra: extra, reserve: reserve, trailing: trailing) { self }
    }
}
