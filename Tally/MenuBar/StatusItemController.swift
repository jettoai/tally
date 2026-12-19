import AppKit
import SwiftUI

/// Owns the `NSStatusItem` and its popover.
///
/// Uses raw `NSStatusItem` rather than SwiftUI `MenuBarExtra`: MenuBarExtra's label does not redraw
/// on `@Observable` changes (Apple FB13683957), so the at-a-glance percentage wouldn't update.
/// The button title is refreshed imperatively via `UsageStore.onChange`.
///
/// Left-click toggles the popover; right/control-click drops a small menu (Settings / Quit).
///
/// What is left HERE is the summoning path: the click, the popover, and the decoy anchor it hangs
/// from. What the button draws is in `StatusItemButton`, and the commands the item offers besides
/// its popover (the secondary-click menu, the pin transformation) are in `StatusItemCommands` -
/// both moved out verbatim on 2026-08-15, when this file went past the 500-line limit. The decoy's
/// placement and the display questions (`StatusItemAnchor`) followed on 2026-12-19, the stored state
/// they read staying here. The window
/// anchor suite reads all four as ONE source, because every "and nowhere else" it asserts is a
/// claim about the controller rather than about a file (tests/windowanchor/popover.swift).
@MainActor
final class StatusItemController: NSObject {
    static private(set) weak var shared: StatusItemController?

    var statusItem: NSStatusItem?
    /// What `updateButton` last put on the button; nil until the first apply.
    var lastAppliedFace: StatusItemFace?
    let popover = NSPopover()
    private var popoverHost: NSHostingController<AnyView>?
    /// The content's last reported size; applied to the popover only while it is shown or about to be.
    private var reportedPopoverSize: CGSize?
    /// The popover's own Usage / Tokens selection, kept here so the pin hand-off can read it.
    let popoverTab = SurfaceTabState()
    /// THE ANCHOR THIS POPOVER ACTUALLY HANGS FROM, and the whole of the fix.
    ///
    /// NSPopover places itself against a positioning view and keeps its own model of where that is,
    /// re-placing the surface whenever that view's window moves. The status item's window is moved by
    /// the system, not by this app: into the strip above the display when the bar hides, and onto
    /// another display entirely when the bar it was summoned on goes away (measured 2026-08-12, four
    /// separate ways). Three rounds of this file tried to correct the placement afterwards, and every
    /// one of them lost, because the model is resident and unwritable: it re-placed the surface 1.2s
    /// after a correct put-back, moved it with no size report at all, and when finally held by force
    /// it produced 25 put-backs in one session with the arrow pointing at a display the user was not
    /// looking at.
    ///
    /// So the anchor is replaced instead of the placement. This is an invisible window we own, put
    /// where the status item is, and the popover is shown against IT. Nothing outside this app can
    /// move it, so the model never has cause to re-place anything: the surface's position has exactly
    /// one writer (AppKit, as designed), and the anchor's position has exactly one writer (this file).
    /// The arrow, the transient dismissal and the placement arithmetic all stay native, which is what
    /// the previous rounds were spending correction code to fake.
    ///
    /// Verified before it was built (probe v7, 2026-08-12): a popover shows against an alpha-0 window
    /// of our own, is placed on it with its arrow chrome, and sees ZERO moves while the real status
    /// window is dragged across displays.
    var decoyAnchor: NSWindow?

    /// The view inside it, which is what `show(relativeTo:of:)` is actually given.
    var decoyAnchorView: NSView?
    var edgeHostScreen: NSScreen?

    /// WHAT THE LAST DISMISSAL SAW, kept until the click that caused it arrives and spends it.
    ///
    /// A press on the status item dismisses the popover on the mouse-down and delivers the item's
    /// action on the mouse-up, so the two halves are one click and the second has to know about the
    /// first. Spent rather than timed out: a window expires under a press that is merely HELD, and
    /// the release then reopened the popover the press had just shut (codex review of ca32b61).
    /// `TogglePress` states which of these facts decides what.
    private var lastDismissal: (at: Date, pointerOnItem: Bool, buttonDown: Bool)?

    /// Feeding the decoy is watched from the real anchor's own moves AND its own resizes. Two
    /// observers rather than one because they are two notifications, and the second one is not
    /// decoration: the item's width changes under the app's own hand - the waiting dot appears, a
    /// percentage goes from two digits to three - and a strip that grows to the LEFT of a right-hand
    /// edge posts a resize whose move notification may never come.
    var anchorObservers: [NSObjectProtocol] = []

    /// Whether the transient popover is on screen. Read by the updater before it restarts the app
    /// into a new version: the popover is a surface the user opened to read something, and taking
    /// it away mid-read is the interruption the idle bar exists to avoid.
    var isPopoverShown: Bool { popover.isShown }

    func install() {
        Self.shared = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(handleClick)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.imagePosition = .imageLeading
        statusItem = item

        popover.behavior = .transient
        // A transient popover closes the moment it loses key, which is exactly what a sheet taking
        // key does to it. While a question is up on it the popover holds still; any real close
        // (item pressed again, another Tally window, pinning) withdraws the question first.
        CentredAlert.sheetState = { [weak self] window, up in
            guard let self, window === self.popoverWindow else { return }
            self.popover.behavior = up ? .applicationDefined : .transient
        }
        // Show instantly instead of playing NSPopover's expand/scale animation - that animation (not
        // the content) is the "laggy on expand" feel; other menu-bar apps just appear.
        popover.animates = false
        // No arrow: the panel hangs straight under the menu bar. `shouldHideAnchor` is a private
        // NSPopover key (no public API hides the arrow), so it is set only when the popover
        // answers its setter. If a future macOS drops it, this is skipped and the popover keeps
        // its arrow rather than raising an undefined-key exception.
        if popover.responds(to: Selector(("setShouldHideAnchor:"))) {
            popover.setValue(true, forKey: "shouldHideAnchor")
        }
        // `sizingOptions = []` (not `.preferredContentSize`, not the default `.standardBounds`) so the
        // host installs NO Auto Layout constraints - we set the popover's contentSize manually via
        // `sizeThatFits`. Two size authorities (SwiftUI constraints + manual sizing) recurse the layout
        // engine into a stack-overflow crash.
        let host = NSHostingController(
            rootView: AnyView(PopoverRootView(store: UsageStore.shared, settings: SettingsStore.shared,
                                      onContentSize: { [weak self] size in
                                          self?.applyPopoverSize(size)
                                      },
                                      // The screen the content has to fit inside, which is the one
                                      // the surface is actually on (see `contentHostScreen`).
                                      hostScreen: { [weak self] in self?.contentHostScreen() },
                                      tabState: popoverTab, host: .popover)
                // The same backdrop as the pinned panel: behind-window glass on, solid off.
                // Square, because NSPopover clips the content to its own rounded shape.
                .background(PanelBackdrop(settings: SettingsStore.shared, cornerRadius: nil, skin: true))))
        host.sizingOptions = []
        popoverHost = host
        popover.contentViewController = host

        // A transient popover is dismissed by clicking outside it, which never passes through this
        // file, so the close notification is where the decoy is put away and the moment is written
        // down for the toggle (`noteDismissal`).
        _ = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification,
                                                   object: popover, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                CentredAlert.cancel(on: self?.popoverWindow)
                self?.noteDismissal()
                self?.retireDecoyAnchor()
            }
        }

        UsageStore.shared.onChange = { [weak self] in self?.updateButtonSoon() }
        // The blocked dot is the one thing on this button that does not come from the quota
        // snapshot, so it needs its own reason to redraw: a session that starts waiting while
        // every window is closed is exactly the case the dot exists for (SessionRosterStore.swift
        // states how it hears about that with nothing open).
        SessionRosterStore.shared.onChange = { [weak self] in self?.updateButton() }
        // A private build's mark (OverlayApp.statusItemNote) has its own reason to redraw too.
        OverlayApp.statusItemChanged = { [weak self] in self?.updateButton() }
        // Which order the board is in is the user's switch, and the roster READS it rather than
        // holding a copy: the setting is the one answer (`SettingsStore.sessionBoardSortsByState`),
        // and the store is compiled into an assertion harness that has no settings around it.
        SessionRosterStore.shared.sortsByState = { SettingsStore.shared.sessionBoardSortsByState }
        SessionRosterStore.shared.panelModel.savedOrder = { SettingsStore.shared.sessionBoardOrder }
        SessionRosterStore.shared.panelModel.accountIDs = { UsageStore.shared.accounts.map(\.id) }
        SessionRosterStore.shared.install()
        updateButton()

        // Restore the pinned floating panel if it was pinned when the app last quit.
        if SettingsStore.shared.isUsagePanelPinned {
            PinnedPanelController.shared.show(atTopLeft: nil)
        }
    }

    @objc private func handleClick() {
        guard let button = statusItem?.button else { return }
        // Spent here, once, for whatever kind of click this turns out to be: a dismissal left
        // unspent by a right-click would still be sitting there for the next left one.
        let dismissedByThisClick = consumeDismissalOfThisClick()
        let event = NSApp.currentEvent
        let isSecondary = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if isSecondary {
            showMenu(from: button)
        } else {
            togglePopover(button: button, afterDismissal: dismissedByThisClick)
        }
    }

    private func togglePopover(button: NSStatusBarButton, afterDismissal: Bool) {
        // While pinned, the floating panel is the usage view; a status-item click just surfaces it
        // rather than opening a competing popover.
        // The edge strip is a quick look, not the surface a click on the item would summon: with it
        // up, the item opens the full panel like an unpinned one does.
        if SettingsStore.shared.isUsagePanelPinned, SettingsStore.shared.pinnedStyle != .edge {
            // TO THE DISPLAY THIS CLICK CAME FROM, which the item's own rectangle is what states.
            // Raising it where it was left is not an answer to a summon made from another screen.
            PinnedPanelController.shared.summon(onScreenOf: anchorScreenRect(button: button))
            return
        }
        if popover.isShown {
            popover.performClose(nil)
        } else if afterDismissal {
            // THE CLICK THAT CLOSED IT IS NOT A CLICK THAT OPENS IT. The popover hangs off a decoy
            // now, so the status item is OUTSIDE it and a transient popover dismisses itself on the
            // mouse-down; the action below arrives on the mouse-up and would open it straight back,
            // which reads as a flicker and an item that cannot be toggled shut. While the anchor was
            // the item's own window, NSPopover exempted clicks in it and this could not happen.
        } else {
            // ANCHOR FIRST, FOREGROUND SECOND, and the order is the fix. The anchor has to be the
            // fact the click carried - which display the user pressed the item on - and coming
            // forward is a thing that can CHANGE that fact: activating an app moves the key window
            // to the front, and with a Tally window open on another display the menu bar (and the
            // status item's own window with it) can follow it there. Read afterwards, the item's
            // rectangle is then the one on the display nobody clicked on.
            // AN UNPINNED PANEL IS A LOOK, NOT A SURFACE THE USER CHOSE: a capture launch puts one up
            // without pinning (CaptureLaunch), and the summon is where it gives way, so a click on the
            // item ends with exactly one surface, the one that dismisses itself. Pinned never gets here.
            if !SettingsStore.shared.isUsagePanelPinned { PinnedPanelController.shared.hide() }
            guard let anchorView = decoyAnchorViewForShow(button: button) else { return }
            takeForegroundForPopover()
            applyReportedPopoverSize()
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            // The real anchor is watched only to feed the decoy from it.
            watchRealAnchor()
            watchOutsidePresses()
            let window = popoverWindow
            window?.makeKey()
            // Nothing should start focused, the same clear `PinnedPanelController.show` makes on its
            // way in. The tab switch keeps focus through a surface going quiet so a keyboard user
            // comes back to it, and from inside a reused view a close looks exactly like that:
            // without this, the ring and the arrow keys come back with a popover merely reopened.
            window?.makeFirstResponder(nil)
        }
    }

    /// `-TallyPopoverCapture YES` (demo or dev builds only): open the popover at launch so it can be
    /// photographed without a synthesized click. Shown, never activated: the capture family must
    /// not take the foreground, so this skips `takeForegroundForPopover` and the click watchers.
    func showPopoverForCaptureIfAsked() {
        guard DemoUsage.isActive || BuildVariant.isDev, CaptureLaunch.carries("TallyPopoverCapture"),
              let button = statusItem?.button else { return }
        // Delayed for the reason the status menu capture is: the button has no window at first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            guard let anchorView = decoyAnchorViewForShow(button: button) else { return }
            applyReportedPopoverSize()
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        }
    }

    /// Open the usage surface for an app reopen, never closing it: a second reopen leaves an open
    /// popover alone. False when the status item is not on screen, so the caller can fall back.
    func openUsageSurfaceOnReopen() -> Bool {
        guard let button = statusItem?.button,
              button.window?.occlusionState.contains(.visible) == true else { return false }
        if !popover.isShown { togglePopover(button: button, afterDismissal: false) }
        return true
    }

    /// COME FORWARD FOR THE POPOVER ONLY WHEN NOTHING OF OURS COMES WITH IT.
    ///
    /// Activating is what a popover needs to be typed into - Esc closes it, an account rename has a
    /// text field - and for a menu-bar app with nothing else on screen it costs nothing: there is no
    /// other window of ours for the window server to raise. With a Settings or dashboard window open
    /// it costs exactly the symptom reported on 2026-08-15: glancing at the menu bar dragged a window
    /// the user had left on another display, behind another app, back over the top of it (measured
    /// off the window server's own front-to-back order: Settings went from behind the terminal to in
    /// front of it on one press, and back to leaving it alone once this path stopped activating).
    ///
    /// SO THE CONDITION IS THE PRICE, not a manner. A cheaper-looking fix was tried first and is
    /// recorded here because it looks right: make our own invisible anchor the key window and let
    /// activation raise THAT. It does not work - with the decoy made key first, the same press still
    /// pulled Settings in front of the terminal (measured the same day, same probe) - so "activation
    /// only fronts the key window" is not a lever this app can pull, whatever the reason.
    ///
    /// The case that gives up the foreground is the one where the user has a Tally window open, and
    /// what it gives up is real: the popover opens without the app becoming active, so a keystroke
    /// goes to whatever they were typing in until they click the popover (which activates the app
    /// the ordinary way). That is the right side of the trade - the popover is a thing you look at,
    /// and the window it was moving belongs to something the user was doing.
    private func takeForegroundForPopover() {
        guard !SettingsWindowController.shared.isWindowVisible,
              !MainWindowController.shared.isWindowVisible else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Whether the click being handled right now is the one that dismissed the popover, SPENDING the
    /// dismissal either way: it can be answered yes at most once, so nothing left over can swallow a
    /// later click.
    private func consumeDismissalOfThisClick() -> Bool {
        guard let dismissal = lastDismissal else { return false }
        lastDismissal = nil
        return TogglePress.suppressesOpen(pointerWasOnItem: dismissal.pointerOnItem,
                                          buttonWasDown: dismissal.buttonDown,
                                          elapsed: Date().timeIntervalSince(dismissal.at))
    }

    /// Record what the dismissal happening right now looks like. Read AT THE CLOSE because that is
    /// when the click is still in flight: a moment later the button may be up and the pointer moved,
    /// and neither fact can be recovered afterwards.
    private func noteDismissal() {
        let onItem = statusItem?.button
            .flatMap { anchorScreenRect(button: $0) }?
            .contains(NSEvent.mouseLocation) ?? false
        lastDismissal = (Date(), onItem, NSEvent.pressedMouseButtons & 1 == 1)
    }

    /// Dismiss the popover when another Tally window takes the stage: that window steals key and
    /// promotes the activation policy, which defeats the transient popover's own click-outside
    /// dismissal and leaves it stuck on screen. No-op when closed, so callers need no condition.
    /// (Its callers are the two window controllers' `show`, which is where the stage is taken.)
    func closePopover() {
        popover.performClose(nil)
    }

    /// Size the popover to the content's measured size (reported by `PopoverRootView.onContentSize`),
    /// deferred a run-loop turn so it never resizes from inside the SwiftUI update that reported it.
    ///
    /// The measured size goes through verbatim, and that is load-bearing. NSPopover re-derives its
    /// anchor from whatever contentSize it is handed, while the window it draws is sized by SwiftUI's
    /// own layout: a cap never shrinks the popover, it only anchors it as if it were smaller, and the
    /// surface jumps a frame after the content changed. Both old caps fired on layouts the user can
    /// pick (four columns is 1108pt wide by design; one column with a full fleet is taller than the
    /// screen), which is why the jump appeared only after a column change. Fitting the screen belongs
    /// to the content that reports the size, never to a size reported back wrong - the content does
    /// it one layout pass earlier, in `ScreenFitStack`, so what arrives here already fits.
    ///
    /// ONLY AN OPEN POPOVER IS WRITTEN TO. A closed popover keeps its SwiftUI content attached to an
    /// off-screen window that still reports every change, and a contentSize write makes AppKit lay
    /// that content out synchronously, which nobody is looking at. So a report made while it is closed
    /// is only remembered, and `popover.show` is preceded by `applyReportedPopoverSize()`, the same
    /// remember-then-flush shape `SurfaceSizer` uses (`reported` and `sizeNow()`).
    ///
    /// This is not what cured B-6049 (a main thread near 100% after a first remote machine was added);
    /// that was the Usage page's scroll content not being pinned to `scrollContentWidth`
    /// (`PopoverRootView`). It is the backstop for the next time some content reports a size that
    /// never settles: that costs power, and no longer a popover that will not open.
    private func applyPopoverSize(_ size: CGSize) {
        reportedPopoverSize = size
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.applyReportedPopoverSize()
        }
    }

    /// Write the last reported size into the popover. The ONLY place `popover.contentSize` is set.
    private func applyReportedPopoverSize() {
        guard let size = reportedPopoverSize, size.width.isFinite, size.height.isFinite,
              size.width > 1, size.height > 1 else { return }
        // A report that is the size the popover already is has nothing to apply, and applying it
        // anyway would hand the anchor back to AppKit for a resize that isn't one. Layout reports
        // the same size on plenty of changes that are not resizes at all - switching the gauges
        // between used and remaining is one - so this is where most reposition requests stop.
        //
        // Nothing else needs saying here any more. A resize is a placement, and this one is
        // made against the decoy, which is exactly where the surface belongs: the write below is
        // the whole of it.
        guard ResizeAnchor.needsResize(from: popover.contentSize, to: size) else {
            return
        }
        // NSPopover animates contentSize changes with a springy bounce; for in-place content
        // changes (collapsing a provider's cards) the bounce reads as the popover "jumping".
        // Suppress the animation just for the resize - show/close keep theirs.
        let animated = popover.animates
        popover.animates = false
        popover.contentSize = size
        fitShownPopoverToScreen()
        popover.animates = animated
    }

    /// A PRESS IN ANOTHER APP, which the transient behaviour never hears about when the popover
    /// opened without the app coming forward (`takeForegroundForPopover` stands down while a Tally
    /// window is on screen, on any Space): nothing of ours resigns active or key, so the popover
    /// stayed up over whatever the user clicked (reported 2026-09-28). The same watch
    /// `ViewOptionsCard.watchForPresses` keeps for its card. Presses on our own windows, the item
    /// included, are not delivered here and keep their existing paths.
    private var outsidePressMonitor: Any?

    private func watchOutsidePresses() {
        stopWatchingOutsidePresses()
        outsidePressMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // A question open on the popover is answered in the popover, not by clicking away.
                guard self?.popoverWindow?.attachedSheet == nil else { return }
                self?.popover.performClose(nil)
            }
        }
    }

    private func stopWatchingOutsidePresses() {
        if let outsidePressMonitor { NSEvent.removeMonitor(outsidePressMonitor) }
        outsidePressMonitor = nil
    }

    /// Put the decoy away with the popover, so nothing of ours is left over the menu bar.
    private func retireDecoyAnchor() {
        stopWatchingRealAnchor()
        stopWatchingOutsidePresses()
        decoyAnchor?.orderOut(nil)
        edgeHostScreen = nil
        popoverTab.detailProvider = nil
        popoverTab.detailAccount = nil
    }

    func openEdgeDetail(providerID: String, accountID: String?, anchor: NSRect, inward: NSRectEdge) {
        if popover.isShown {
            guard popoverWindow?.attachedSheet == nil else { return }
            popover.close()
        }
        popoverTab.tab = .usage
        popoverTab.detailProvider = providerID
        popoverTab.detailAccount = accountID ?? (SettingsStore.shared.groupByProvider ? nil :
            UsageStore.shared.orderedAccounts.first { $0.providerID == providerID }?.id)
        popoverTab.detailRequest = UUID()
        edgeHostScreen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }
        guard let view = decoyAnchorViewForShow(rect: anchor) else { return }
        let capturing = DemoUsage.isActive && WindowSnapshot.directory != nil
        if !capturing { takeForegroundForPopover() }
        applyReportedPopoverSize()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: inward)
        guard !capturing else { return }
        watchOutsidePresses()
        popoverWindow?.makeKey()
        popoverWindow?.makeFirstResponder(nil)
    }
}
