import SwiftUI

/// Material 3 Expressive's "cookie": a circle with soft scalloped lobes. The album art sits in one,
/// and the lobes drift around the edge as the song plays (the art itself stays upright).
struct Cookie: Shape {
    var lobes: Int = 12
    /// How deep the scallops cut, as a share of the radius.
    var depth: CGFloat = 0.075
    /// Turns the scallops, in radians.
    var rotation: Double = 0

    var animatableData: Double {
        get { rotation }
        set { rotation = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let steps = 240
        var path = Path()
        for step in 0...steps {
            let theta = Double(step) / Double(steps) * 2 * .pi
            let r = radius * (1 - depth / 2 + depth / 2 * CGFloat(cos(Double(lobes) * (theta - rotation))))
            let point = CGPoint(x: center.x + r * CGFloat(cos(theta)), y: center.y + r * CGFloat(sin(theta)))
            step == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }
}
