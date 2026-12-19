import CoreGraphics

/// Pure geometry for dragging a window by its title strip (`TitleBarDragWindow`), kept free of AppKit
/// so `tests/run-titlebardrag-tests.sh` can assert it without a window or a pointer.
///
/// Why the app drags windows itself: on macOS 27.2.1 the native title-bar drag hands the gesture to
/// the window server, which loses it across displays ("Window move completed without beginning",
/// "no client initiated window drag trait gesture") and the window lands hundreds of points from the
/// cursor. A fixed grab point cannot drift: the origin is always the press-time origin plus the
/// pointer's travel since the press, whichever display the pointer is over.
enum TitleBarDrag {
    /// Travel (radial, points) a press must exceed before the window starts to move; below it the
    /// press is still a click or the first half of a double-click.
    static let threshold: CGFloat = 3

    /// Where the grab may start inside a band that also holds controls: a press must land in a grab
    /// rect and in no tap rect (a control wins over the surface it sits on).
    struct Markers: Equatable {
        var grab: [CGRect]
        var tap: [CGRect]
    }

    /// Whether a press at `point` (window coordinates, y up) starts a move: inside the title strip
    /// (the part above `contentTop`), outside every excluded rect (the standard buttons), and, for a
    /// strip with controls in it, on a grab marker and off every tap marker.
    static func startsDrag(point: CGPoint, windowSize: CGSize, contentTop: CGFloat,
                           excluded: [CGRect], markers: Markers?) -> Bool {
        guard point.x >= 0, point.x < windowSize.width,
              point.y > contentTop, point.y <= windowSize.height else { return false }
        if excluded.contains(where: { $0.contains(point) }) { return false }
        guard let markers else { return true }
        if markers.tap.contains(where: { $0.contains(point) }) { return false }
        return markers.grab.contains { $0.contains(point) }
    }

    static func origin(startOrigin: CGPoint, startMouse: CGPoint, mouse: CGPoint) -> CGPoint {
        CGPoint(x: startOrigin.x + (mouse.x - startMouse.x), y: startOrigin.y + (mouse.y - startMouse.y))
    }

    /// How much of the strip must stay on a display when a window is pushed off every one.
    static let grabWidth: CGFloat = 80

    /// The frame to accept while the app is carrying a window. AppKit's own constraint clamps a
    /// frame to the single display the window is on, which stops a window at the edge of a display
    /// stacked above or beside it (measured: `in={{2793, 819}} out={{2793, 472}}`). The only thing
    /// to protect is a strip the user can still grab, so: unchanged while the strip (the top
    /// `stripHeight` of `rect`) touches any of `screens` (visible frames, global coordinates);
    /// otherwise shifted the least that puts it back on the nearest one, `grabWidth` of it inside.
    static func constrained(_ rect: CGRect, stripHeight: CGFloat, screens: [CGRect]) -> CGRect {
        let strip = CGRect(x: rect.minX, y: rect.maxY - stripHeight, width: rect.width, height: stripHeight)
        guard !screens.isEmpty, !screens.contains(where: { $0.intersects(strip) }) else { return rect }
        func gap(_ s: CGRect) -> CGFloat {
            hypot(max(0, strip.minX - s.maxX, s.minX - strip.maxX), max(0, strip.minY - s.maxY, s.minY - strip.maxY))
        }
        let target = screens.min { gap($0) < gap($1) }!
        let grab = min(grabWidth, rect.width)
        var out = rect
        if strip.minX > target.maxX - grab { out.origin.x += target.maxX - grab - strip.minX }
        else if strip.maxX < target.minX + grab { out.origin.x += target.minX + grab - strip.maxX }
        if strip.maxY > target.maxY { out.origin.y += target.maxY - strip.maxY }
        else if strip.minY < target.minY { out.origin.y += target.minY - strip.minY }
        return out
    }
}

/// One press-to-release carry. A value type so the whole life of a drag (not started, started,
/// crossing displays, ended) is a sequence of calls a test can make.
struct TitleBarDragSession {
    let startMouse: CGPoint
    let startOrigin: CGPoint
    private(set) var active = false
    private(set) var lastMouse: CGPoint
    private(set) var steps = 0

    init(startMouse: CGPoint, startOrigin: CGPoint) {
        self.startMouse = startMouse
        self.startOrigin = startOrigin
        lastMouse = startMouse
    }

    /// The origin to write for a pointer at `mouse` (global coordinates), or nil while the press has
    /// not travelled past the threshold. Once started it never goes back to nil: a hand that returns
    /// to the press point is still carrying the window.
    mutating func move(to mouse: CGPoint) -> CGPoint? {
        if !active {
            guard PointerIntent.dragOrTap(from: startMouse, to: mouse, threshold: TitleBarDrag.threshold) == .drag
            else { return nil }
            active = true
        }
        lastMouse = mouse
        steps += 1
        return TitleBarDrag.origin(startOrigin: startOrigin, startMouse: startMouse, mouse: mouse)
    }

    /// How far, per axis, the pointer sits from where it was relative to the window at the press,
    /// given the window's origin now. 0 means the window is exactly where the grab point says.
    func deviation(frameOrigin: CGPoint) -> CGSize {
        CGSize(width: abs((lastMouse.x - frameOrigin.x) - (startMouse.x - startOrigin.x)),
               height: abs((lastMouse.y - frameOrigin.y) - (startMouse.y - startOrigin.y)))
    }
}
