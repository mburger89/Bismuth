import MetalUI

/// The mark of a chat with nothing at work: a sleeping robot and two z's, one outline filled even-odd.
enum RobotIcon {
    /// The drawing, in its own coordinates.
    static let art = Path { p in
        func at(_ x: Float, _ y: Float) -> Point<Pixels> { Point(x: Pixels(x), y: Pixels(y)) }
        p.move(to: at(55.5, 32.75))
        p.addLine(to: at(55.5, 52.25))
        p.addLine(to: at(76.5, 52.25))
        p.addCurve(to: at(100.5, 76.25), control1: at(89.755, 52.25), control2: at(100.5, 62.995))
        p.addLine(to: at(100.5, 107.75))
        p.addCurve(to: at(76.5, 131.75), control1: at(100.5, 121.005), control2: at(89.755, 131.75))
        p.addLine(to: at(24, 131.75))
        p.addCurve(to: at(0, 107.75), control1: at(10.745, 131.75), control2: at(0, 121.005))
        p.addLine(to: at(0, 76.25))
        p.addCurve(to: at(24, 52.25), control1: at(0, 62.995), control2: at(10.745, 52.25))
        p.addLine(to: at(45, 52.25))
        p.addLine(to: at(45, 32.75))
        p.addCurve(to: at(50.25, 27.5), control1: at(45, 29.851), control2: at(47.351, 27.5))
        p.addCurve(to: at(55.5, 32.75), control1: at(53.149, 27.5), control2: at(55.5, 29.851))
        p.closeSubpath()
        p.move(to: at(76.275, 86.075))
        p.addCurve(to: at(71.963, 89.509), control1: at(75.813, 88.084), control2: at(74.024, 89.509))
        p.addCurve(to: at(67.65, 86.075), control1: at(69.901, 89.509), control2: at(68.112, 88.084))
        p.addCurve(to: at(60.986, 82.71), control1: at(66.6, 83.428), control2: at(63.739, 81.983))
        p.addCurve(to: at(56.801, 88.398), control1: at(58.405, 83.391), control2: at(56.683, 85.779))
        p.addLine(to: at(56.85, 88.925))
        p.addCurve(to: at(72.037, 100.503), control1: at(58.728, 95.764), control2: at(64.946, 100.503))
        p.addCurve(to: at(87.225, 88.925), control1: at(79.129, 100.503), control2: at(85.347, 95.764))
        p.addCurve(to: at(83.175, 82.025), control1: at(88.012, 85.901), control2: at(86.199, 82.812))
        p.addCurve(to: at(76.275, 86.075), control1: at(80.151, 81.238), control2: at(77.062, 83.051))
        p.closeSubpath()
        p.move(to: at(32.775, 86.075))
        p.addCurve(to: at(28.462, 89.509), control1: at(32.313, 88.084), control2: at(30.524, 89.509))
        p.addCurve(to: at(24.15, 86.075), control1: at(26.401, 89.509), control2: at(24.612, 88.084))
        p.addCurve(to: at(17.486, 82.71), control1: at(23.1, 83.428), control2: at(20.239, 81.983))
        p.addCurve(to: at(13.35, 88.925), control1: at(14.733, 83.436), control2: at(12.957, 86.105))
        p.addCurve(to: at(28.5, 100.369), control1: at(15.275, 95.697), control2: at(21.46, 100.369))
        p.addCurve(to: at(43.65, 88.925), control1: at(35.54, 100.369), control2: at(41.725, 95.697))
        p.addCurve(to: at(39.586, 82.261), control1: at(44.308, 85.972), control2: at(42.512, 83.028))
        p.addCurve(to: at(32.775, 86.075), control1: at(36.659, 81.494), control2: at(33.65, 83.179))
        p.closeSubpath()
        p.move(to: at(108.133, 29.29))
        p.addLine(to: at(99.566, 37.5))
        p.addLine(to: at(104.5, 37.5))
        p.addCurve(to: at(109.75, 42.75), control1: at(107.399, 37.5), control2: at(109.75, 39.851))
        p.addCurve(to: at(104.5, 48), control1: at(109.75, 45.649), control2: at(107.399, 48))
        p.addLine(to: at(86.5, 48))
        p.addCurve(to: at(82.867, 38.96), control1: at(81.769, 48), control2: at(79.452, 42.233))
        p.addLine(to: at(91.434, 30.75))
        p.addLine(to: at(86.5, 30.75))
        p.addCurve(to: at(81.25, 25.5), control1: at(83.601, 30.75), control2: at(81.25, 28.399))
        p.addCurve(to: at(86.5, 20.25), control1: at(81.25, 22.601), control2: at(83.601, 20.25))
        p.addLine(to: at(104.5, 20.25))
        p.addCurve(to: at(108.133, 29.29), control1: at(109.231, 20.25), control2: at(111.548, 26.017))
        p.closeSubpath()
        p.move(to: at(151.866, 8.802))
        p.addLine(to: at(134.454, 27.75))
        p.addLine(to: at(148, 27.75))
        p.addCurve(to: at(153.25, 33), control1: at(150.899, 27.75), control2: at(153.25, 30.101))
        p.addCurve(to: at(148, 38.25), control1: at(153.25, 35.899), control2: at(150.899, 38.25))
        p.addLine(to: at(122.5, 38.25))
        p.addCurve(to: at(118.634, 29.448), control1: at(117.929, 38.25), control2: at(115.541, 32.814))
        p.addLine(to: at(136.046, 10.5))
        p.addLine(to: at(122.5, 10.5))
        p.addCurve(to: at(117.25, 5.25), control1: at(119.601, 10.5), control2: at(117.25, 8.149))
        p.addCurve(to: at(122.5, 0), control1: at(117.25, 2.351), control2: at(119.601, 0))
        p.addLine(to: at(148, 0))
        p.addCurve(to: at(151.866, 8.802), control1: at(152.571, 0), control2: at(154.959, 5.436))
        p.closeSubpath()
    }
    static let artSize = Size(width: Pixels(153.26), height: Pixels(131.75))
    /// How high the drawing is in a row, in points.
    static let height: Float = 14.5
    /// The side of the square it is laid out in. Frames are rounded to whole points, so the square is a whole, even
    /// number that holds the drawing with a margin and centres exactly in the 14 point mark box.
    static let side: Float = 18

    /// Made once for all rows.
    static let sleeping: Icon = {
        // The view box is the square in the drawing's units.
        let box = side * artSize.height.value / height
        let moved = art.offsetBy(dx: Pixels((box - artSize.width.value) / 2), dy: Pixels((box - artSize.height.value) / 2))
        return Icon(viewBox: Size(width: Pixels(box), height: Pixels(box)),
                    layers: [Icon.Layer(moved, paint: .fill(FillStyle(eoFill: true)))])
    }()
}
