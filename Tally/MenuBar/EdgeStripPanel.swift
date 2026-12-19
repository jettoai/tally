import AppKit
import SwiftUI

/// The strip's window. The pinned strips' secondary click (right button, or control and the left
/// one) opens their menu: the one `PinnedStripMenu` builds, so the choices and the unpinning are the
/// same everywhere. A press on the transparent area never arrives here (the window server lets it
/// through), only one on the outline does.
final class EdgeStripPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onBlur: (() -> Void)?
    var onLift: ((Bool) -> Void)?
    var onDrag: ((NSPoint, EdgeStripPlacement.Grip, Bool) -> Void)?
    var layout: (() -> EdgeDockLayout)?
    private var press: NSPoint?
    private var grip: EdgeStripPlacement.Grip?
    private(set) var dragging = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Only place(_:) knows the selected display. Do not let AppKit shift the frame to
    // another screen while recomputing the visible work area during a Space change.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func resignKey() {
        super.resignKey()
        onBlur?()
    }

    func cancelDrag() {
        press = nil
        grip = nil
        guard dragging else { return }
        dragging = false
        onLift?(false)
        alphaValue = 1
        if WindowSnapshot.directory == nil { NSCursor.pop() }
    }

    func beginPress(at point: NSPoint) {
        cancelDrag()
        guard let layout = layout?(), let handle = EdgeStripPlacement.Grip(point: point, frame: frame, layout: layout) else { return }
        press = point
        grip = handle
    }

    func movePress(to point: NSPoint) {
        guard let press, let grip, dragging || hypot(point.x - press.x, point.y - press.y) >= 4 else { return }
        if !dragging {
            dragging = true
            onLift?(true)
            alphaValue = 0.9
            if WindowSnapshot.directory == nil { NSCursor.closedHand.push() }
        }
        onDrag?(point, grip, false)
    }

    func endPress(at point: NSPoint) {
        let released = dragging ? grip : nil
        cancelDrag()
        if let released { onDrag?(point, released, true) }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey?(event) == true { return }
        let secondary = event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        if secondary, let view = contentView {
            NSMenu.popUpContextMenu(PinnedStripMenu.make(), with: event, for: view)
            return
        }
        if event.type == .leftMouseDown {
            beginPress(at: convertPoint(toScreen: event.locationInWindow))
        } else if event.type == .leftMouseDragged {
            movePress(to: NSEvent.mouseLocation)
        }
        super.sendEvent(event)
        if event.type == .leftMouseUp { endPress(at: NSEvent.mouseLocation) }
    }
}

/// The hosting view of the strip: reports the pointer inside the window and accepts the first click.
final class EdgeStripTrackingHost<Content: View>: NSHostingView<Content> {
    var onPointer: ((NSPoint) -> Void)?
    private var pointerArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Preserve SwiftUI's row hover regions and scroll tracking.
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        pointerArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { onPointer?(NSEvent.mouseLocation) }
    override func mouseMoved(with event: NSEvent) { onPointer?(NSEvent.mouseLocation) }
    override func mouseExited(with event: NSEvent) { onPointer?(NSEvent.mouseLocation) }
}
