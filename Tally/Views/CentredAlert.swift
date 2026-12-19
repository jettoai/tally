import AppKit
import SwiftUI

/// The one way Tally asks a modal question, shared by every surface that has to ask one.
///
/// An AppKit alert in its OWN window rather than SwiftUI's `.alert`: presenting one inside the
/// borderless pinned panel forces the host window opaque for the duration, turning the transparent
/// rounded corners square (2026-07-19). NSAlert leaves the panel untouched.
@MainActor
enum CentredAlert {
    /// Run an alert centred on the window the user actually clicked in (panel or popover), falling
    /// back to the screen under the pointer, never on some other monitor's main screen. The
    /// activation also covers the notification paths, where the app may have nothing on screen.
    ///
    /// THE ACTIVATION STAYS UNCONDITIONAL HERE, and that is a difference from the popover's summon
    /// rather than an oversight (both were looked at on 2026-08-15). The popover asks a question the
    /// user can answer by looking, so it must not disturb anything to be read; an alert is a question
    /// that BLOCKS - a modal run loop is already started - and it may be raised by a path with
    /// nothing of ours on screen at all, so an app that failed to come forward would be an app
    /// waiting on an answer to a question nobody was shown. The known cost is the popover's symptom
    /// in miniature: while another Tally window is open it is the key one, so it comes forward with
    /// the alert. It is momentary and the user asked for the alert, which is why it is priced
    /// differently from a glance at the menu bar.
    static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        alert.layout()
        let mouse = NSEvent.mouseLocation
        let anchor = NSApp.windows.first { $0.isVisible && $0.frame.contains(mouse) }?.frame
            ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }?.visibleFrame
        if let anchor {
            let window = alert.window
            let size = window.frame.size
            let origin = NSPoint(x: anchor.midX - size.width / 2,
                                 y: anchor.midY - size.height / 2)
            window.setFrameOrigin(origin)
            // runModal re-centres the alert window as it shows, clobbering the origin above
            // (live multi-monitor incident 2026-07-20). Re-assert it from inside the modal
            // run loop, right after the show.
            RunLoop.main.perform(inModes: [.modalPanel]) {
                // A RunLoop.main callout always executes on the main thread; the closure just
                // isn't annotated, so tell the compiler rather than hop actors.
                MainActor.assumeIsolated {
                    window.setFrameOrigin(origin)
                }
            }
        }
        return alert.runModal()
    }

    /// A yes/no, destructive by default. True means the user chose to go ahead. Pass
    /// `destructive: false` for a plain consent that destroys nothing.
    static func confirm(title: String, body: String, confirmTitle: String,
                        destructive: Bool = true) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: confirmTitle).hasDestructiveAction = destructive
        alert.addButton(withTitle: L("Cancel"))
        return run(alert) == .alertFirstButtonReturn
    }

    /// One button and a dismissal, in the same centred window.
    static func notice(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("OK"))
        _ = run(alert)
    }
}

// MARK: - Sheets attached to the window the user pressed in

extension CentredAlert {
    /// One live question per window. A second press on the same window is refused before AppKit
    /// sees it (AppKit would queue a second sheet and run its action later, unasked).
    private struct Live { let id = UUID(); let alert: NSAlert; let window: NSWindow; let tag: String? }

    /// Told when a sheet goes up on a window and when it comes down, so a host that dismisses
    /// itself on losing focus (the transient popover) can hold still while a question is open.
    static var sheetState: ((NSWindow, Bool) -> Void)?
    private static var live: [ObjectIdentifier: Live] = [:]
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// A yes/no as a sheet on `window`: only that window is blocked, and Esc cancels it.
    /// `completion` runs once with true only when the first button was pressed while this same
    /// request was still the live one and the window is still on screen. A refused request (no
    /// window, hidden, already asking) and every cancel, close or hide never produce a true.
    /// Returns false when the sheet was refused, in which case `completion` is not called.
    /// `tag` names the question so a later `cancel(on:tag:)` withdraws only this one.
    @discardableResult
    static func confirm(title: String, body: String, confirmTitle: String,
                        destructive: Bool = true, on window: NSWindow?, tag: String? = nil,
                        completion: @escaping (Bool) -> Void) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        let confirmButton = alert.addButton(withTitle: confirmTitle)
        confirmButton.hasDestructiveAction = destructive
        // A destructive question must not be answered by a stray Return.
        if destructive { confirmButton.keyEquivalent = "" }
        let cancelButton = alert.addButton(withTitle: L("Cancel"))
        // AppKit binds Esc by matching the SYSTEM's word for Cancel, which an app language that
        // differs from the system's never matches; say it outright.
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.keyEquivalentModifierMask = []
        return present(alert, on: window, tag: tag) { completion($0 == .alertFirstButtonReturn) }
    }

    /// A one-button notice as a sheet on `window`. When the window cannot carry one (it closed, or
    /// another question is up) it falls back to the standalone notice: a notice is never stacked
    /// on a question, and never silently dropped either.
    static func notice(title: String, body: String, on window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("OK"))
        if !present(alert, on: window, tag: nil, completion: { _ in }) {
            notice(title: title, body: body)
        }
    }

    /// Whether `window` can carry a sheet right now.
    static func canHost(_ window: NSWindow?) -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              live[ObjectIdentifier(window)] == nil else { return false }
        return true
    }

    private static func present(_ alert: NSAlert, on window: NSWindow?, tag: String?,
                                completion: @escaping (NSApplication.ModalResponse) -> Void) -> Bool {
        guard let window, canHost(window) else { return false }
        let key = ObjectIdentifier(window)
        let request = Live(alert: alert, window: window, tag: tag)
        live[key] = request
        sheetState?(window, true)
        // Closing the window is a no.
        closeObservers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil
        ) { [weak window] _ in
            MainActor.assumeIsolated { cancel(on: window) }
        }
        alert.beginSheetModal(for: window) { [weak window] response in
            MainActor.assumeIsolated {
                // A stale callback (the request was cancelled and the window asked again) is
                // dropped; so is an answer given to a window that is no longer on screen.
                guard live[key]?.id == request.id else { return }
                end(key)
                guard let window, window.isVisible else { return }
                completion(response)
            }
        }
        return true
    }

    /// Withdraw the question on `window`, if one is up. No answer is delivered. With a `tag`, only
    /// a question carrying that tag is withdrawn; whatever else the window asks now stays.
    static func cancel(on window: NSWindow?, tag: String? = nil) {
        guard let window else { return }
        let key = ObjectIdentifier(window)
        guard let request = live[key], tag == nil || request.tag == tag else { return }
        end(key)
        window.endSheet(request.alert.window, returnCode: .abort)
    }

    private static func end(_ key: ObjectIdentifier) {
        if let window = live[key]?.window { sheetState?(window, false) }
        live[key] = nil
        if let observer = closeObservers.removeValue(forKey: key) {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// The window a control currently lives in, read by a zero-size background view. The control
/// keeps this instead of reaching for the key window, which is whichever window happens to be
/// frontmost and not necessarily the one that was pressed.
final class HostWindowBox {
    weak var window: NSWindow?
}

struct HostWindowReader: NSViewRepresentable {
    let box: HostWindowBox
    func makeNSView(context: Context) -> NSView { Reader(box: box) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Reader: NSView {
        let box: HostWindowBox
        init(box: HostWindowBox) {
            self.box = box
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { box.window = window }
    }
}
