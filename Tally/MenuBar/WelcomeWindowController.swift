import AppKit
import SwiftUI

/// Hosts the first-run welcome window (WelcomeView) in a plain NSWindow whose size is the
/// `SurfaceSizer`'s alone, like the dashboard window: the view reports the size of the screen in
/// front and the sizer writes it a run-loop turn later, top edge held. This controller never writes
/// a frame and never makes the hosting view the window's contentView (as the contentView of a
/// full-size-content window it resizes the window itself, a second size authority: B-1253). The
/// first version did both and the window stayed at its starting 420pt on macOS 15 (B-4829).
@MainActor
final class WelcomeWindowController {
    static let shared = WelcomeWindowController()

    /// The one bit this window stores: it has been shown, so it never opens by itself again.
    private nonisolated static let seenKey = "welcomeWindowShown"

    /// `-TallyWelcomePreview <screen>` and `-TallyWelcomeForce YES`: Dev builds and demo data only,
    /// like every flag in the capture family, so a release launch cannot be talked into either.
    private static var flagsHonoured: Bool { BuildVariant.isDev || DemoUsage.isActive }
    private static var previewName: String? {
        guard previewFlagCarried else { return nil }
        return UserDefaults.standard.string(forKey: CaptureLaunch.welcomePreview)
    }
    private static var previewFlagCarried: Bool {
        flagsHonoured && CaptureLaunch.carries(CaptureLaunch.welcomePreview)
    }
    /// `-TallyWelcomeAutoInstall YES`: Dev builds only, never demo data (a demo must not install anything).
    private static var autoInstall: Bool {
        BuildVariant.isDev && CaptureLaunch.carries(CaptureLaunch.welcomeAutoInstall)
    }
    private static var forced: Bool {
        flagsHonoured && CaptureLaunch.carries(CaptureLaunch.welcomeForce)
    }

    private(set) var window: NSWindow?
    private var sizer: SurfaceSizer?
    private let store = WelcomeStore.shared

    var isWindowVisible: Bool { window?.isVisible == true }

    /// Called once per launch, after the other windows had their chance to come back.
    /// `hadLaunchedBefore` is read by the caller BEFORE the login-item default records this launch.
    func showAtLaunchIfNeeded(restoredWindow: Bool, hadLaunchedBefore: Bool, activating: Bool) {
        let seen = UserDefaults.standard.bool(forKey: Self.seenKey)
        let mayRecord = CaptureLaunch.launchMayRecordWindowState
        guard WelcomeFlow.shouldShow(seen: seen, hadLaunchedBefore: hadLaunchedBefore,
                                     restoredWindow: restoredWindow, mayRecordWindowState: mayRecord,
                                     forced: Self.forced, preview: Self.previewFlagCarried) else { return }
        if WelcomeFlow.shouldRecordSeen(forced: Self.forced, preview: Self.previewFlagCarried,
                                        mayRecordWindowState: mayRecord) {
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        }
        show(activating: activating)
    }

    /// The menu's "Welcome": always opens, always from the top (a fresh detection pass).
    func show(activating: Bool = true) {
        StatusItemController.shared?.closePopover()
        if window == nil { makeWindow() }
        store.begin(previewName: Self.previewName, autoInstall: Self.autoInstall)
        let opening = window?.isVisible != true
        if opening {
            // Placed once the size has arrived: centring around the placeholder would grow the window
            // away from where it was centred.
            sizer?.whenSized { window in
                window.centerOnPointerScreen()
                window.clampOnScreen()
            }
        } else if window?.summonShouldFollowPointer == true {
            window?.centerOnPointerScreen()
            window?.clampOnScreen()
        }
        ActivationPolicy.promote()
        if activating {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFront(nil)
        }
        if opening {
            // An unordered window is not laid out, so the measurement can only come after ordering:
            // flush it in the same turn, before the first frame is drawn at the placeholder size.
            window?.layoutIfNeeded()
            sizer?.sizeNow()
        }
    }

    private func makeWindow() {
        store.closeWindow = { [weak self] in self?.window?.close() }
        let window = Self.makeWindow()
        window.title = String(localized: "Welcome", bundle: AppLocale.bundle)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        // No autosave name: it opens centred on the pointer's screen every time.
        sizer = SurfaceSizer(window: window, host: .window, autosaveName: nil) { [store] sizer in
            let report = sizer.onContentSize   // captures the sizer weakly; `sizer` itself must not be held here
            return WelcomeView(store: store, onContentSize: { size in
                WelcomeTrace.note("size content=\(Int(size.width))x\(Int(size.height))")
                report(size)
            })
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                if let size = window?.frame.size { WelcomeTrace.note("size frame=\(Int(size.width))x\(Int(size.height))") }
            }
        }
        ActivationPolicy.track(window)
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.store.windowClosed() } }
        self.window = window
    }

    private static func makeWindow() -> TitleBarDragWindow {
        let rect = NSRect(x: 0, y: 0, width: 560, height: 420)   // replaced by the first measurement
        let style: NSWindow.StyleMask = [.titled, .closable, .fullSizeContentView]
        #if DEBUG
        // A background capture launch never has a key window, which draws the prominent button
        // grey; a Debug capture reports itself key so the shot shows what the user will see.
        if previewFlagCarried || forced {
            return WelcomeCaptureWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        }
        #endif
        return TitleBarDragWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
    }
}

#if DEBUG
private final class WelcomeCaptureWindow: TitleBarDragWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasActiveControls() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func hasKeyAppearance() -> Bool { true }
}
#endif
