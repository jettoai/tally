import CoreGraphics
import Foundation

/// Every number the two pinned strips (`PinnedCompactView`, `PinnedRingStrip`) lay out with, in one
/// place with no SwiftUI in it, so `tests/pinnedstyle` can compile it alone and assert on it.
///
/// One rule per strip: the highlight a hovered cell lights sits the same distance from the strip's
/// outer edge on all four sides and is concentric with the strip's rounding; the ink (ring, figure,
/// text) stays `edge` from the edge. The views read `layout(...)` and nothing else.
enum PinnedStripGeometry {
    struct Sides: Equatable {
        var top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat

        static func all(_ v: CGFloat) -> Sides { Sides(top: v, leading: v, bottom: v, trailing: v) }
        func isUniform(tolerance: CGFloat = 0.01) -> Bool {
            [leading, bottom, trailing].allSatisfy { abs($0 - top) <= tolerance }
        }
        static func + (a: Sides, b: Sides) -> Sides {
            Sides(top: a.top + b.top, leading: a.leading + b.leading,
                  bottom: a.bottom + b.bottom, trailing: a.trailing + b.trailing)
        }
    }

    enum Form { case labeled, rings }

    struct Layout: Equatable {
        /// Strip edge to the end cells' highlight box.
        var outerGap: Sides
        /// Highlight box to the cell's content box.
        var cellPadding: Sides
        /// How far the highlight is drawn past the box above (a rings leftover: 2, none now).
        var highlightOutset: CGFloat
        var sameProviderSeparator: CGFloat
        var otherProviderSeparator: CGFloat
        var highlightRadius: CGFloat
        /// Content box to the first ink (labeled: the ring and text sit inside their box; rings: none).
        var contentInk: Sides
    }

    static let edge: CGFloat = 8
    static let labeledContentWidth: CGFloat = 62
    static let ringDiameter: CGFloat = 28
    static let labeledRadius: CGFloat = edge + 11
    static let ringsRadius: CGFloat = edge + 14
    static let closeDiameter: CGFloat = 8
    static let closeHitSide: CGFloat = 20
    static let waitingDotDiameter: CGFloat = 5
    /// Name of the coordinate space whose origin is the window's top-left corner.
    static let space = "pinnedStrip"

    static func layout(_ form: Form, vertical: Bool) -> Layout {
        switch form {
        case .labeled:
            // The highlight is 4 from the edge all round (half of `edge`, midway to the ink), the
            // ink 8; the padding is what is left, so the strip is the size it was. A cell's content
            // is 1 wider than its ink on the right, hence the 3, and the separators take back
            // what the padding gave up along the strip.
            return Layout(outerGap: .all(4),
                          cellPadding: Sides(top: 1.5, leading: 4, bottom: 1.5, trailing: 3),
                          highlightOutset: 0,
                          sameProviderSeparator: vertical ? 7 : 5,
                          otherProviderSeparator: vertical ? 16 : 14,
                          highlightRadius: labeledRadius - 4,
                          contentInk: Sides(top: 2.5, leading: 0, bottom: 2.5, trailing: 1))
        case .rings:
            // The highlight is the 34 point cell box (a circle round the ring), 5 from the edge all
            // round: the along-strip pitch already fixes it, and the cross-strip side follows.
            return Layout(outerGap: .all(5),
                          cellPadding: .all(3),
                          highlightOutset: 0,
                          sameProviderSeparator: 0,
                          otherProviderSeparator: 9,
                          highlightRadius: ringsRadius - 5,
                          contentInk: .all(0))
        }
    }

    static func outerRadius(_ form: Form) -> CGFloat { form == .labeled ? labeledRadius : ringsRadius }

    /// Strip edge to the lit highlight, per side.
    static func highlightToEdge(_ l: Layout) -> Sides {
        l.outerGap + .all(-l.highlightOutset)
    }

    /// Strip edge to the first ink, per side.
    static func inkToEdge(_ l: Layout) -> Sides { l.outerGap + l.cellPadding + l.contentInk }

    /// The visible disc, in window coordinates: its centre on the strip's corner arc at 45 degrees.
    static func closeVisualRect(radius: CGFloat) -> CGRect {
        let origin = radius * (1 - 1 / 2.0.squareRoot()) - closeDiameter / 2
        return CGRect(x: origin, y: origin, width: closeDiameter, height: closeDiameter)
    }

    /// What answers a press as the close button, in window coordinates: a square from the window's
    /// corner, over the first cell's corner, where the button wins. The disc is inside it.
    static let closeHitRect = CGRect(x: 0, y: 0, width: closeHitSide, height: closeHitSide)
}
