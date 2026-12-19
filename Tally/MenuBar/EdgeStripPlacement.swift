import AppKit

/// Remember the chosen display, not the temporary fallback while it is unplugged.
@MainActor
final class EdgeStripPlacement {
    private static let key = "edgeStripPosition"
    private var preferred: String?
    private(set) var edge: FfiDockEdge = .right
    private static let edges: [String: FfiDockEdge] = ["left": .left, "right": .right, "top": .top, "bottom": .bottom]
    private(set) var fraction: CGFloat = 0.5
    private var onChange: (() -> Void)?
    private var capturing = false

    private func identifier(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    var screen: NSScreen? {
        if let preferred, let match = NSScreen.screens.first(where: { identifier($0) == preferred }) {
            return match
        }
        return NSScreen.screens.first
    }

    func begin(capture: Bool, onChange: @escaping () -> Void) {
        guard self.onChange == nil else { return }
        self.onChange = onChange
        capturing = capture
        if capturing {
            // A demo can resume its preview at a given location without reading or saving a live pin.
            let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            if let position = args[Self.key] as? [String: Any] {
                restore(position)
            }
        } else {
            restore(UserDefaults.standard.dictionary(forKey: Self.key) ?? [:])
            if preferred == nil, let screen = NSScreen.pointerScreen ?? NSScreen.main {
                preferred = identifier(screen)
                save()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func restore(_ saved: [String: Any]) {
        preferred = saved["display"] as? String
        edge = Self.edges[saved["edge"] as? String ?? ""] ?? .right
        fraction = (saved["fraction"] as? NSNumber)?.doubleValue
            ?? (saved["fraction"] as? String).flatMap(Double.init) ?? 0.5
    }

    func end() {
        NotificationCenter.default.removeObserver(self)
        onChange = nil
    }

    @objc private func displaysChanged() { onChange?() }

    /// Keep the same ring under the pointer when the row turns into a column.
    struct Grip {
        let along: CGFloat
        let across: CGFloat

        init?(point: NSPoint, frame: NSRect, layout: EdgeDockLayout) {
            let local = NSPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
            let strip = layout.strip
            guard strip.insetBy(dx: -0.5, dy: -0.5).contains(local) else { return nil }
            along = (layout.horizontal ? local.x : local.y) - layout.centre
            across = layout.horizontal ? (local.y - strip.minY) / strip.height : (local.x - strip.minX) / strip.width
        }

        func fraction(at point: NSPoint, in area: NSRect, layout: EdgeDockLayout) -> CGFloat {
            if layout.horizontal { return (point.x - along - area.minX) / area.width }
            return (point.y + along - area.minY) / area.height
        }

        func freeFrame(at point: NSPoint, layout: EdgeDockLayout) -> NSRect {
            let strip = layout.strip
            let x = layout.horizontal ? layout.centre + along : strip.minX + strip.width * across
            let y = layout.horizontal ? strip.minY + strip.height * across : layout.centre + along
            return NSRect(x: (point.x - x).rounded(), y: (point.y + y - layout.size.height).rounded(),
                          width: layout.size.width, height: layout.size.height)
        }
    }

    /// Preview only. Neither the preferred screen nor the saved edge changes until mouse-up.
    func target(at point: NSPoint, previous: FfiDockEdge, release: Bool) -> (screen: NSScreen, edge: FfiDockEdge?)? {
        guard let target = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? screen
        else { return nil }
        let area = target.visibleFrame
        guard area.width > 0, area.height > 0 else { return nil }
        let edge = edgeSnap(x: point.x - area.minX, y: point.y - area.minY, width: area.width,
                            height: area.height, previous: previous, release: release)
        return (target, edge)
    }

    func drop(on target: NSScreen, edge: FfiDockEdge, fraction: CGFloat) {
        preferred = identifier(target)
        self.edge = edge
        self.fraction = min(1, max(0, fraction))
        onChange?()
        save()
    }

    private func save() {
        guard !capturing, let preferred, let name = Self.edges.first(where: { $0.value == edge })?.key else { return }
        UserDefaults.standard.set(["display": preferred, "edge": name, "fraction": fraction], forKey: Self.key)
    }
}
