import AppKit

extension FfiDockEdge {
    var horizontal: Bool { self == .top || self == .bottom }
    var inward: NSRectEdge {
        switch self {
        case .right: .minX
        case .left: .maxX
        case .top: .minY
        case .bottom: .maxY
        }
    }
}

/// The view, pointer regions, popover and drag all use these same top-left local coordinates.
/// A horizontal strip reads left to right on either edge. Only its ink changes direction.
struct EdgeDockLayout: Equatable {
    private typealias M = EdgeStripMetrics
    static let topDepth: CGFloat = 32
    static let bottomDepth = M.width
    var edge: FfiDockEdge
    var count: Int
    var size: CGSize
    var horizontal: Bool { edge.horizontal }
    var compact: Bool { edge == .top }
    // Extra width belongs equally to the two sides of a horizontal notch.
    private var anchorShift: CGFloat?

    var shift: CGFloat { anchorShift ?? (horizontal ? floor((size.width - M.stripEnd(rings: count) - M.top) / 2) : 0) }
    var centre: CGFloat { shift + (M.top + M.stripEnd(rings: count)) / 2 }

    init(edge: FfiDockEdge, count: Int, cards: [FfiEdgeCard]) {
        self.edge = edge
        self.count = count
        let width = cards.map(\.width).max() ?? 0
        let length = M.stripEnd(rings: count)
        if edge.horizontal {
            let height = cards.map { $0.bottom - $0.top }.max() ?? 0
            let depth = edge == .top ? Self.topDepth : Self.bottomDepth
            // Reserve both flared lips even for the widest open card. The
            // window never needs to move when the notch changes its span.
            let body = max(length - M.top + 2 * M.endPadding, width)
            size = CGSize(width: 2 * (ceil(body / 2) + M.top),
                          height: depth + max(48, height) + M.slack)
        } else {
            size = CGSize(width: M.width + width,
                          height: max(length, cards.map(\.bottom).max() ?? 0) + M.slack)
        }
    }

    var strip: CGRect {
        let length = M.stripEnd(rings: count) - M.top
        if horizontal {
            let depth = compact ? Self.topDepth : Self.bottomDepth
            return CGRect(x: M.top + shift, y: compact ? 0 : size.height - depth, width: length, height: depth)
        }
        return CGRect(x: edge == .left ? 0 : size.width - M.width, y: M.top + shift, width: M.width, height: length)
    }

    func ring(_ index: Int) -> CGRect {
        let start = M.ringCenterY(index) - M.pitch / 2
        if horizontal {
            return CGRect(x: start + shift, y: strip.minY,
                          width: M.pitch, height: strip.height)
        }
        return CGRect(x: strip.minX, y: start + shift, width: M.width, height: M.pitch)
    }

    func orb() -> CGRect {
        let start = M.bodyBottom(rings: count)
        if horizontal {
            return CGRect(x: start + shift, y: strip.minY, width: M.replyLength, height: strip.height)
        }
        return CGRect(x: strip.minX, y: start + shift, width: strip.width, height: M.replyLength)
    }

    private func horizontalCard(width: CGFloat, height: CGFloat) -> CGRect {
        let span = max(strip.width + 2 * M.endPadding, 2 * ceil(width / 2))
        return CGRect(x: centre - span / 2, y: edge == .top ? strip.maxY : strip.minY - height,
                      width: span, height: height)
    }

    func card(_ layout: FfiEdgeCard) -> CGRect {
        let height = layout.bottom - layout.top
        if horizontal {
            return horizontalCard(width: layout.width, height: height)
        }
        // A gap smaller than a corner leaves a kink beside the last icon.
        // Include the filled area in the card's hover bounds as well.
        let gap = strip.maxY - shift - layout.bottom
        let extra = gap > 0 && gap < M.cardCorner ? gap : 0
        return CGRect(x: edge == .left ? strip.maxX : strip.minX - layout.width,
                      y: layout.top + shift, width: layout.width, height: height + extra)
    }

    /// Bridge the route to far rows when the card grows past either end of the rail.
    func hoverArea(_ card: CGRect) -> CGRect {
        strip.union(card)
    }

    func frame(in area: NSRect, fraction: CGFloat) -> NSRect {
        // Reuse the same bounds check along either axis. A horizontal fraction grows to the right.
        let origin = edgeOrigin(right: horizontal ? area.maxY : area.maxX,
                                bottom: horizontal ? area.minX : area.minY,
                                height: horizontal ? area.width : area.height,
                                windowWidth: horizontal ? size.height : size.width,
                                windowHeight: horizontal ? size.width : size.height,
                                centreFromTop: horizontal ? size.width - centre : centre, fraction: fraction)
        let along = origin.y.rounded()
        let x = horizontal ? along : (edge == .left ? area.minX : origin.x)
        let y = horizontal ? (edge == .bottom ? area.minY : origin.x) : along
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    static let providerWidth: CGFloat = 112
    static func pickerWidth(columns: Int) -> CGFloat {
        max(352, 176 + CGFloat(columns) * (providerWidth + 4))
    }

    // Grow the transparent host around the existing strip. At a screen corner
    // only the card moves inward, so the terminal stays under the pointer.
    mutating func reserveDetails(in area: CGRect, frame: CGRect, columns: Int = 2) -> CGRect {
        let rail = screenRect(strip, in: frame)
        let width = min(max(482, Self.pickerWidth(columns: min(columns, 5))), area.width - (horizontal ? 2 * M.top : rail.width))
        let height = min(488, area.height - (horizontal ? rail.height : 2 * M.top))
        let x = horizontal ? min(area.maxX - M.top - width, max(area.minX + M.top, (rail.midX - width / 2).rounded()))
            : (edge == .left ? rail.maxX : rail.minX - width)
        let y = horizontal ? (edge == .top ? rail.minY - height : rail.maxY)
            : min(area.maxY - M.top - height, max(area.minY + M.top, (rail.midY - height / 2).rounded()))
        let card = CGRect(x: x, y: y, width: width, height: height)
        let expanded = frame.union(card.insetBy(dx: horizontal ? -M.top : 0, dy: horizontal ? 0 : -M.top))
        anchorShift = shift + (horizontal ? frame.minX - expanded.minX : expanded.maxY - frame.maxY)
        size = expanded.size
        return expanded
    }

    func detail(at index: Int, width: CGFloat, height: CGFloat) -> CGRect {
        let button = index == count ? orb() : ring(index)
        let w = min(width, size.width - (horizontal ? 2 * M.top : strip.width))
        let h = min(height, size.height - (horizontal ? strip.height : 2 * M.top))
        let x = horizontal ? min(size.width - M.top - w, max(M.top, (strip.midX - w / 2).rounded()))
            : (edge == .left ? strip.maxX : strip.minX - w)
        let y = horizontal ? (edge == .top ? strip.maxY : strip.minY - h)
            : min(size.height - M.top - h, max(M.top, (button.midY - h / 2).rounded()))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func screenRect(_ rect: CGRect, in frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + rect.minX, y: frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
}
