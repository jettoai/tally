import AppKit
import os

/// The one window class for every titled window whose title strip the user drags (Settings, Tally
/// command, Welcome, the dashboard). It moves itself: `isMovable` is false, so the native drag never
/// starts, and a press in the title strip is tracked here (`sendEvent`) with a fixed grab point.
///
/// WHY: on macOS 27.2.1 the native title-bar drag is handed to the window server, which loses the
/// gesture when the pointer crosses to another display (AppKit logs "Window move completed without
/// beginning") and the window ends up hundreds of points from the cursor. The geometry and the
/// session live in `TitleBarDragGeometry.swift`; this file is the event wiring. NOT `performDrag`:
/// that is the same native hand-off. Known cost: no edge-snap tiling or Spaces switch while dragging.
///
/// Position memory: a window that names a frame (`restoreFrame(named:)`) is saved ONCE when a drag
/// ends, rather than on every frame write the way `setFrameAutosaveName` does.
@MainActor
class TitleBarDragWindow: NSWindow {
    private static let log = Logger(subsystem: "ai.jetto.tally", category: "TitleBarDrag")

    /// For a strip with controls in it (the dashboard header): a press starts a move only on a
    /// `DragOrTapArea` that has no click of its own, and never on one that has. False = the whole
    /// strip below the standard buttons is a grab area.
    var grabsOnlyMarkedAreas = false

    private var frameName: String?
    private var session: TitleBarDragSession?

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        isMovable = false
        // A window that cannot be moved natively is not re-seated by the system when displays change,
        // so a display change ends any carry and puts the window back on a screen itself.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endDrag(save: false)
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { if self?.isVisible == true { self?.clampOnScreen() } }
                }
            }
        }
    }

    /// Put the window back where `name` last saw it, and keep saving to that name when a drag ends.
    /// The old `setFrameAutosaveName` keys are the same keys, so saved positions carry over.
    func restoreFrame(named name: String) {
        frameName = name
        setFrameUsingName(name, force: true)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            endDrag(save: true)
            if event.clickCount == 1, !event.modifierFlags.contains(.control), startsDrag(at: event.locationInWindow) {
                session = TitleBarDragSession(startMouse: NSEvent.mouseLocation, startOrigin: frame.origin)
            }
            super.sendEvent(event)
        case .leftMouseDragged:
            guard var drag = session else { return super.sendEvent(event) }
            guard NSEvent.pressedMouseButtons & 1 != 0 else {
                endDrag(save: true)
                return super.sendEvent(event)
            }
            let wasActive = drag.active
            guard let origin = drag.move(to: NSEvent.mouseLocation) else { return super.sendEvent(event) }
            session = drag
            if !wasActive {
                // The dashboard re-reads its height cap on every move; hold that until the release.
                PanelDrag.begin()
                Self.log.notice("TitleBarDrag begin frame=\(NSStringFromRect(self.frame), privacy: .public)")
            }
            setFrameOrigin(origin)
        case .leftMouseUp:
            endDrag(save: true)
            super.sendEvent(event)
        default:
            super.sendEvent(event)
        }
    }

    override func resignKey() {
        endDrag(save: NSEvent.pressedMouseButtons & 1 == 0)
        super.resignKey()
    }

    override func close() {
        endDrag(save: NSEvent.pressedMouseButtons & 1 == 0)
        super.close()
    }

    /// While the app carries the window, AppKit's clamp to the one display it is on would stop it at
    /// the edge of a display above or beside; the strip only has to stay on SOME display.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        guard session?.active == true else { return super.constrainFrameRect(frameRect, to: screen) }
        return TitleBarDrag.constrained(frameRect, stripHeight: frame.height - contentLayoutRect.maxY,
                                        screens: NSScreen.screens.map(\.visibleFrame))
    }

    /// Ends the carry. Idempotent: the release, losing key and closing can all arrive for one drag
    /// and only the first one saves.
    private func endDrag(save: Bool) {
        guard let drag = session else { return }
        session = nil
        guard drag.active else { return }
        if save, let frameName { saveFrame(usingName: frameName) }
        let off = drag.deviation(frameOrigin: frame.origin)
        Self.log.notice("TitleBarDrag end steps=\(drag.steps) frame=\(NSStringFromRect(self.frame), privacy: .public) deviation=\(off.width, format: .fixed(precision: 1)),\(off.height, format: .fixed(precision: 1)) saved=\(save && self.frameName != nil)")
    }

    private func startsDrag(at point: NSPoint) -> Bool {
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { standardWindowButton($0) }
            .map { $0.convert($0.bounds, to: nil) }
        return TitleBarDrag.startsDrag(point: point, windowSize: frame.size, contentTop: contentLayoutRect.maxY,
                                       excluded: buttons, markers: grabsOnlyMarkedAreas ? markers() : nil)
    }

    /// The live bounds of every marked area, read at press time so a tab that widened (language,
    /// update badge, countdown) is already accounted for. Empty until the header has been laid out,
    /// which makes the press an ordinary one.
    private func markers() -> TitleBarDrag.Markers {
        var found = TitleBarDrag.Markers(grab: [], tap: [])
        func walk(_ view: NSView) {
            if let area = view as? DragOrTapArea.HandleView, !area.isHiddenOrHasHiddenAncestor {
                let rect = area.convert(area.bounds, to: nil)
                if area.onTap == nil { found.grab.append(rect) } else { found.tap.append(rect) }
            }
            view.subviews.forEach(walk)
        }
        if let root = contentView { walk(root) }
        return found
    }
}
