// Added by compare.sh to its temporary copy of MetalUI, the same for both sides. Nothing calls it while a time is taken.
import MetalUICore

extension Window {
    /// How far the scroller under `point` is scrolled, in points; nil when nothing there scrolls.
    public func speedRunScrollOffset(at point: Point<Pixels>) -> Double? {
        guard let box = lastHitboxes.last(where: { $0.scroll != nil && $0.bounds.contains(point) }) else { return nil }
        return stateTable.stored(box.id, as: ScrollState.self)?.offset ?? 0
    }
}
