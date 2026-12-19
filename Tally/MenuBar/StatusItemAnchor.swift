import AppKit

/// The anchor half of `StatusItemController`: the decoy window the popover hangs from, how it
/// follows the real status item, and which display the surface is standing on. Moved out verbatim
/// from StatusItemController.swift when that file went past the 500-line limit (the stored state it
/// reads stays on the class, so those members are no longer `private`). The window anchor suite
/// reads this file with the controller's others as ONE source (`statusControllerFiles`).
extension StatusItemController {
    /// Ask AppKit to place the popover again, now that it knows how big it is.
    ///
    /// Fitting the popover to its display is a ONE-SHOT: NSPopover works out where it goes when it
    /// is shown, from the size it has at that moment, and every later size change resizes the window
    /// in place from the origin that fit the OLD size. This surface changes width while it is open -
    /// the card that changes the column count and the density is inside the popover itself - so a
    /// panel widened from two columns to four kept the left edge it had and walked off the right of
    /// the display, taking the last column with it, and stayed there until it was closed (measured:
    /// a status item near the right of a 2048pt display, 406pt panel at x=1471, still x=1471 once it
    /// was 1134pt wide, i.e. 557pt past the edge).
    ///
    /// Handing the positioning rect back is what makes it place itself again; it is the same rect
    /// `show(relativeTo:)` was given, so nothing about where it points changes - only whether the
    /// screen it points on can hold it. The content's own fit (`ScreenFitStack`, `PanelGeometry`)
    /// keeps it small enough for that to succeed; this is what makes the two meet.
    ///
    /// Against the DECOY, which is the anchor this popover was shown on and the only one it ever
    /// sees. Three rounds of conditions lived here - is the anchor on screen, is it on this display,
    /// is a placement owed - and all of them were asking whether it was safe to hand the anchor back
    /// to AppKit. With an anchor nothing outside this app can move, it always is.
    func fitShownPopoverToScreen() {
        guard popover.isShown, let anchorView = decoyAnchorView else { return }
        // No condition left to check. The decoy is on the display the popover is being read on by
        // construction - it is only ever moved to an anchor that is there - so handing it back is
        // always a correct placement. The guard that used to stand here existed because the rect
        // being handed back could be somewhere the surface must not go.
        popover.positioningRect = anchorView.bounds
    }

    /// Put the decoy where the status item is, and show the popover against it.
    ///
    /// Reused rather than rebuilt: a window per showing would be a new positioning view each time,
    /// and the point of this one is that it is ours and stable. `ignoresMouseEvents` because it sits
    /// over the menu bar and must never eat a click meant for the item underneath; the status bar
    /// level and `canJoinAllSpaces` so it is where the item is, on whichever Space the user is on.
    func decoyAnchorViewForShow(button: NSStatusBarButton) -> NSView? {
        guard let itemRect = anchorScreenRect(button: button) else { return nil }
        return decoyAnchorViewForShow(rect: StatusAnchor.decoyRect(for: itemRect))
    }

    func decoyAnchorViewForShow(rect anchorRect: NSRect) -> NSView? {
        if decoyAnchor == nil {
            let window = NSWindow(contentRect: anchorRect, styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.alphaValue = 0
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)))
            // `.fullScreenAuxiliary` for the same reason the pinned panel carries it: without it
            // this window cannot join a full-screen Space, so a popover opened from the menu bar
            // of a full-screen app would have no anchor to be shown against at all.
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let view = NSView(frame: NSRect(origin: .zero, size: anchorRect.size))
            window.contentView = view
            decoyAnchor = window
            decoyAnchorView = view
        }
        decoyAnchor?.setFrame(anchorRect, display: false)
        decoyAnchorView?.frame = NSRect(origin: .zero, size: anchorRect.size)
        decoyAnchor?.orderFrontRegardless()
        return decoyAnchorView
    }

    /// The status item's own rectangle in screen coordinates, which is where the decoy belongs.
    func anchorScreenRect(button: NSStatusBarButton) -> CGRect? {
        guard let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// FOLLOW THE REAL ANCHOR WHILE IT IS SOMEWHERE THE SURFACE MAY GO, AND FREEZE WHEN IT IS NOT.
    ///
    /// This is the whole of the open-popover behaviour, and it replaces three rounds of correction
    /// code. Moving the decoy is a placement AppKit makes for us, correctly and natively: the bar
    /// sliding 24pt as it hides takes the popover with it and the arrow stays glued, exactly as it
    /// does today. Freezing is equally passive - nothing moves the decoy, so nothing moves the
    /// popover, and the surface simply stays where the user is reading it.
    ///
    /// The question is the one this file has asked since the third round: is the status item on the
    /// display the popover is on? An anchor in the strip above the display, or parked on another
    /// display by the system, is not somewhere this surface may follow it to.
    func feedDecoyAnchor() {
        guard popover.isShown, let button = statusItem?.button else { return }
        guard anchorMayBeFollowed, let itemRect = anchorScreenRect(button: button) else {
            return
        }
        let anchorRect = StatusAnchor.decoyRect(for: itemRect)
        guard decoyAnchor?.frame != anchorRect else { return }
        decoyAnchor?.setFrame(anchorRect, display: false)
    }

    /// Watch the REAL anchor while the popover is up, because following it is the only thing this
    /// file still does about placement. Torn down with the popover.
    ///
    /// Moves AND resizes, through the one handler: both are ways the rectangle the decoy stands in
    /// for stops being the rectangle the decoy is at, and `feedDecoyAnchor` compares the whole rect
    /// either way. Watching only moves was an assumption that one event always brings the other -
    /// true for a menu bar laid out from the right, and this file's own history is a list of times
    /// "always" was a display arrangement away from being false.
    func watchRealAnchor() {
        stopWatchingRealAnchor()
        guard popover.isShown, let window = statusItem?.button?.window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            anchorObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.feedDecoyAnchor() }
            })
        }
    }

    func stopWatchingRealAnchor() {
        for observer in anchorObservers { NotificationCenter.default.removeObserver(observer) }
        anchorObservers = []
    }

    /// Whether the real anchor is somewhere the surface may follow it to: on the display the popover
    /// is being read on.
    ///
    /// The question survives from the third round, but what it decides has changed completely. It
    /// used to gate whether AppKit was allowed to place the surface, which meant fighting a model
    /// that placed it anyway. Now it gates whether the DECOY follows the real anchor, and both
    /// answers are passive: follow, and AppKit slides the popover along natively; freeze, and nothing
    /// moves the popover because nothing is moving its anchor.
    ///
    /// Asked of the popover's own display rather than the anchor's, which is the trap the third round
    /// found: `menuBarScreen` is derived from the anchor window, so asking it whether the anchor is
    /// on it is asking whether the anchor is where the anchor is. It answered yes for a window the
    /// system had parked on another display.
    var anchorMayBeFollowed: Bool {
        guard let anchor = statusItem?.button?.window?.frame, let screen = popoverScreenFrame()
        else { return false }
        return StatusAnchor.isOnScreen(buttonWindow: anchor, screen: screen)
    }

    /// The display the popover is standing on right now, by its own frame. Nil when it is not shown
    /// or is standing on no display at all.
    func popoverScreenFrame() -> CGRect? {
        guard popover.isShown, let frame = popoverWindow?.frame else { return nil }
        return StatusAnchor.screenFrame(containing: frame, among: NSScreen.screens.map(\.frame))
    }

    /// The display the CONTENT sizes itself to fit (`ScreenFitStack`).
    ///
    /// While the popover is up that is the display it is standing on, not the one the anchor is on:
    /// those are the same display until the system parks the anchor somewhere else, and then a
    /// surface open on a 2560x1440 display would shrink itself to fit a 2048x1152 one it is nowhere
    /// near - and the shrink is a resize, which is another placement. Before it is shown there is no
    /// surface to ask, and the anchor is the best answer available: that is where it is about to
    /// open.
    func contentHostScreen() -> NSScreen? {
        guard let standing = popoverScreenFrame() else { return edgeHostScreen ?? menuBarScreen() }
        return NSScreen.screens.first { $0.frame == standing } ?? menuBarScreen()
    }

    /// The window AppKit draws the popover in. Meaningful only while it is shown: after a close the
    /// content view keeps an off-screen window attached (see `popoverContentTopLeft`).
    var popoverWindow: NSWindow? { popover.contentViewController?.view.window }

    /// The display the popover opens on, which is the one the menu bar is on.
    ///
    /// Deliberately not `button.window?.screen`: with "Automatically hide and show the menu bar"
    /// on, the status item's window sits in the strip just ABOVE its display while the bar is
    /// hidden, and AppKit then answers either nil (nothing there) or - when another display is
    /// stacked above this one - THAT display, whose size the surface has no business fitting. The
    /// popover still hangs off the bar's own screen, so read it off the point it hangs from.
    func menuBarScreen() -> NSScreen? {
        guard let window = statusItem?.button?.window else { return NSScreen.main }
        let anchor = CGPoint(x: window.frame.midX, y: window.frame.minY - 1)
        return NSScreen.screens.first { $0.frame.contains(anchor) } ?? window.screen ?? NSScreen.main
    }
}
