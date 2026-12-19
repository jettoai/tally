import SwiftUI

/// One contour in coordinates along the edge and inward from the display.
/// A closed card collapses onto the flat face, never onto a square strip.
struct EdgeOutline: Shape {
    var edge: FfiDockEdge
    var rings: Int
    var shift: CGFloat
    var reach: CGFloat
    var first: CGFloat
    var last: CGFloat
    private var above: CGFloat = 0
    private var below: CGFloat = 0

    private typealias M = EdgeStripMetrics
    private var depth: CGFloat { edge == .top ? EdgeDockLayout.topDepth : M.width }
    private var lip: CGFloat { min(M.top, depth * 0.4) }
    private var radius: CGFloat { min(M.cardCorner, depth - lip) }

    init(edge: FfiDockEdge, rings: Int, shift: CGFloat = 0, card: CGRect? = nil) {
        self.edge = edge
        self.rings = rings
        reach = 0
        self.shift = shift
        first = M.top + shift
        last = M.stripEnd(rings: rings) + shift
        if edge.horizontal {
            // The whole notch grows from the display edge. Its sides stay
            // parallel through the icon row and the content on every frame.
            if let card {
                reach = card.height
                first = min(first, card.minX)
                last = max(last, card.maxX)
            }
            return
        }
        if let card {
            reach = card.width
            // An extension beyond either end grows with the reach. Weighting
            // that distance like a row would reveal the full height instantly.
            above = max(0, first - card.minY)
            below = max(0, card.maxY - last)
            first = card.minY + above
            last = card.maxY - below
        } else {
            first += radius
            last -= radius
        }
    }

    typealias Pair = AnimatablePair<CGFloat, CGFloat>
    var animatableData: AnimatablePair<CGFloat, AnimatablePair<Pair, Pair>> {
        // A closed side strip has no active row. Weight both endpoints by
        // the extension so a reveal starts at the selected row, while an
        // already open card can glide directly to another row.
        get {
            let weight = edge.horizontal ? 1 : reach
            return AnimatablePair(reach, AnimatablePair(Pair(first * weight, last * weight), Pair(above, below)))
        }
        set {
            reach = newValue.first
            above = newValue.second.second.first
            below = newValue.second.second.second
            let weight = edge.horizontal ? 1 : reach
            first = weight > 0 ? newValue.second.first.first / weight : M.top + shift + radius
            last = weight > 0 ? newValue.second.first.second / weight : M.stripEnd(rings: rings) + shift - radius
        }
    }

    func path(in rect: CGRect) -> Path {
        let start = M.top + shift, end = M.stripEnd(rings: rings) + shift
        // Cubic approximation of a quarter circle, 4/3 * tan(pi/8).
        let k: CGFloat = 0.5522847498
        let front = depth + reach

        func point(_ along: CGFloat, _ inset: CGFloat) -> CGPoint {
            switch edge {
            case .top: CGPoint(x: rect.minX + along, y: rect.minY + inset)
            case .bottom: CGPoint(x: rect.minX + along, y: rect.maxY - inset)
            case .left: CGPoint(x: rect.minX + inset, y: rect.minY + along)
            case .right: CGPoint(x: rect.maxX - inset, y: rect.minY + along)
            }
        }

        func root(_ base: CGFloat, _ sign: CGFloat) -> [CGPoint] {
            let corner = radius + (M.cardCorner - radius) * min(1, reach / 48)
            func p(_ along: CGFloat, _ inward: CGFloat) -> CGPoint { point(base + sign * along, inward) }
            return [
                p(-lip, 0), p(-lip * (1 - k), 0), p(0, lip * (1 - k)), p(0, lip),
                p(0, front - corner), p(0, front - corner * (1 - k)), p(corner * (1 - k), front), p(corner, front)
            ]
        }

        // Vertical docks keep the card attached to the hovered row.
        func side(_ base: CGFloat, _ tip: CGFloat, _ sign: CGFloat) -> [CGPoint] {
            // At either flush end, slide the original corner out intact.
            // Interior rows gradually make room for a second turn. Always
            // measure the corners against the full height of the card.
            let offset = max(0, (tip - base) * sign)
            let carry = reach > 0 ? max(0, 1 - offset / min(radius, reach)) : 0
            let corner = min(radius, (last - first) / 2, reach / 2 + radius * carry)
            let remaining = max(0, 1 - reach / (2 * radius))
            let delta = offset + max(0, radius - offset) * remaining * remaining * (1 - carry)
            let depth = min(self.depth, front - corner)
            let shoulder = min(radius, max(0, depth - lip))
            // Keep the run of the S-curve when the two edges approach the same
            // height. Rotate the shared tangent towards the face instead of
            // collapsing both turns into a one-pixel step.
            // Keep the reply curve on its side of the neighbouring meter's centre.
            let jointLimit = min(radius, M.pitch / 2 + max(0, M.bodyBottom(rings: rings) + shift - first))
            let joint = min(jointLimit, reach / 2, max(0, front - corner - depth))
            let bend = min(1, delta / max(1, shoulder + joint))
            // Ease into the common tangent. For a short offset the control
            // points on both sides of the inflection are collinear, giving
            // zero curvature there. A long offset ends in two quarter turns.
            let t = max(0, (bend - 0.35) / 0.65)
            let turn = t * t * (3 - 2 * t)
            let flat = k * (1 - k) * (1 - turn)
            func p(_ along: CGFloat, _ inward: CGFloat) -> CGPoint { point(base + sign * along, inward) }
            let s = shoulder * bend
            let j = joint * bend
            return [
                p(-lip, 0), p(-lip * (1 - k), 0), p(0, lip * (1 - k)), p(0, lip),
                p(0, depth - shoulder), p(0, depth - shoulder * (1 - k)), p(s * (1 - k), depth - flat * shoulder), p(s, depth),
                p(delta - j, depth), p(delta - j * (1 - k), depth + flat * joint), p(delta, depth + joint * (1 - k)), p(delta, depth + joint),
                p(delta, front - corner), p(delta, front - corner * (1 - k)), p(delta + corner * (1 - k), front), p(delta + corner, front)
            ]
        }

        var path = Path()
        func append(_ points: [CGPoint]) {
            for i in stride(from: 0, to: points.count, by: 4) {
                if path.isEmpty { path.move(to: points[i]) } else { path.addLine(to: points[i]) }
                path.addCurve(to: points[i + 3], control1: points[i + 1], control2: points[i + 2])
            }
        }
        if edge.horizontal {
            append(root(first, 1))
            append(root(last, -1).reversed())
        } else {
            append(side(start - above, first - above, 1))
            // Grow the root with an overheight card instead of bending back
            // around the last icon. The lip stays inside the reserved slack.
            append(side(end + below, last + below, -1).reversed())
        }
        path.closeSubpath()
        return path
    }
}
