import AppKit
import CoreGraphics
import Foundation

/// `-TallyWindowSnapshot <dir>`: write every window this launch put on screen to a PNG in `dir`,
/// then leave. The capture flag family's last mile.
///
/// WHY THE APP TAKES ITS OWN PICTURE. The other flags in the family (`-TallyPanelCapture`,
/// `-TallySettingsCapture`) exist so a surface can be photographed without synthesizing the clicks
/// that would take the pointer and the frontmost app away from whoever is using the machine
/// (~/.claude/docs/patterns/macos-app-verification.md). They put the window up; something else was
/// then expected to run `screencapture -o -l <windowID>`. That step needs Screen Recording, which is
/// a permission granted to a particular app - so on a machine where the shell driving the review has
/// not been granted it, every one of those flags stops one step short of the picture, and the answer
/// "ask the user to open System Settings" is the desktop-interrupting move they were added to avoid.
///
/// A PROCESS ALWAYS CAPTURES ITS OWN WINDOWS. `CGWindowListCreateImage` blanks other applications'
/// content without the permission and never the caller's, so this path needs no grant at all - and
/// unlike rendering the view hierarchy by hand it goes through the compositor, which is what keeps
/// the material, the transparency and the rounded corners that a panel screenshot is mostly about.
///
/// SAME SHAPE AS `-TallyStripSnapshot`, one surface up: a demo/dev-only flag carrying a path, a
/// write, and no state that outlives the launch.
enum WindowSnapshot {
    static let flagKey = "TallyWindowSnapshot"
    /// `-TallyWindowSnapshotNoGrow YES`: photograph each window at the size it really has. By
    /// default a window with a scroll view is first grown to its whole page (`growToContent`),
    /// which is right for a picture of a page and wrong for a picture of a window: a window that is
    /// one fixed size on every pane comes out as five different sizes, and a before/after pair of
    /// long panes comes out identical. Same gate as the flag it modifies (demo or dev only).
    static let noGrowKey = "TallyWindowSnapshotNoGrow"
    /// `-TallyWindowBurst <seconds>`: see `burst`. Same gate as the flag it modifies.
    static let burstKey = "TallyWindowBurst"

    /// How long the windows are given to finish laying out before the shutter.
    ///
    /// A CAPTURE LAUNCH IS NOT A STEADY STATE: the Settings window sizes itself from a content
    /// height the view reports after its first full layout, and the panel is drawn from a refresh
    /// round. Photographed at `applicationDidFinishLaunching` both are mid-flight, which is a
    /// picture of the app assembling itself rather than of the thing under review.
    /// 4s rather than 1.5: on a loaded machine (load average 24, 2026-10-10) the Settings window
    /// was photographed still at its placeholder height, cutting a 22-account pane to five rows.
    private static let settleDelay: TimeInterval = 4

    /// The `-TallyWindowSnapshot <dir>` folder (tilde expanded), nil when the flag is absent or empty.
    static var directory: URL? {
        guard let dir = UserDefaults.standard.string(forKey: flagKey), !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
    }

    /// Take the pictures, if this launch asked for them.
    static func captureIfRequested() {
        // Demo data or a dev build, like every flag in this family: it must never be reachable in a
        // release instance somebody is actually using.
        guard DemoUsage.isActive || BuildVariant.isDev, let dir = directory else { return }
        Task { @MainActor in
            let seconds = UserDefaults.standard.double(forKey: burstKey)
            if seconds > 0 { return await burst(into: dir, seconds: seconds) }
            try? await Task.sleep(for: .seconds(settleDelay))
            // A token or cost page on real data is still reading transcripts at this point; a
            // picture of its spinner is not the page. Bounded so a stuck scan still gets a shot.
            for _ in 0..<240 where TokenStatsStore.shared.isScanning {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if !UserDefaults.standard.bool(forKey: noGrowKey) { growToContent() }
            // And until no window is still changing size (bounded): a height report that lands
            // late resizes the window after the delay above.
            var frames = NSApp.windows.map(\.frame)
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                let now = NSApp.windows.map(\.frame)
                if now == frames { break }
                frames = now
            }
            write(into: dir)
        }
    }

    /// `-TallyWindowBurst <seconds>` (with `-TallyWindowSnapshot <dir>`): instead of one picture, one
    /// PNG of the first window that shows up every 0.15 s (`frame-0001.png`, ...) for that long, then
    /// quit; ffmpeg turns the frames into a clip. A tick on which that window is gone (the pinned
    /// strip after Unpin) writes a blank frame of its last size, so the clip shows it vanishing.
    @MainActor private static func burst(into dir: URL, seconds: Double) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var number: Int?
        var last: NSBitmapImageRep?
        var n = 0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let window = NSApp.windows.first { number == nil ? $0.isVisible && $0.frame.width > 1
                && CGWindowID(exactly: $0.windowNumber) != nil : $0.windowNumber == number }
            if let window, number == nil { number = window.windowNumber }
            var rep: NSBitmapImageRep?
            if let window, window.isVisible, let id = CGWindowID(exactly: window.windowNumber) {
                rep = CGWindowListCreateImage(.null, .optionIncludingWindow, id,
                                              [.boundsIgnoreFraming, .bestResolution])
                    .map(NSBitmapImageRep.init(cgImage:))
                last = rep
            } else if let last {
                rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: last.pixelsWide,
                                       pixelsHigh: last.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)
            }
            if let data = rep?.representation(using: .png, properties: [:]) {
                n += 1
                try? data.write(to: dir.appendingPathComponent(String(format: "frame-%04d.png", n)))
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        FileHandle.standardError.write(Data("burst: \(n) frames in \(dir.path)\n".utf8))
        NSApp.terminate(nil)
    }

    /// One PNG per window, named after the window's title (the untitled ones - the pinned panel is
    /// one - fall back to their number, which is what tells two of them apart).
    @MainActor private static func write(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for window in NSApp.windows where window.isVisible && window.frame.width > 1 {
            // NOT EVERY `windowNumber` IS A `CGWindowID`. AppKit hands the status item's own windows
            // numbers at and above 2^32 (4294967296 and its multiples, measured here 2026-08-20)
            // while a CGWindowID is 32 bits, so the ordinary conversion TRAPS - a crash with no
            // picture and no reason printed, on the first capture this flag ever took. `exactly` is
            // the one that answers instead, and the windows it answers nothing for are the menu bar
            // items, which are `-TallyStripSnapshot`'s subject rather than this one's.
            guard let id = CGWindowID(exactly: window.windowNumber) else { continue }
            let title = window.title.isEmpty ? "window-\(window.windowNumber)"
                : window.title.replacingOccurrences(of: "/", with: "-")
            // Through the compositor. `boundsIgnoreFraming` keeps the shot to the window itself
            // rather than to the shadow around it, which is what leaves the corners transparent
            // instead of sitting on a grey halo.
            let composited = CGWindowListCreateImage(.null, .optionIncludingWindow, id,
                                                     [.boundsIgnoreFraming, .bestResolution])
                .map(NSBitmapImageRep.init(cgImage:))
            // THE COMPOSITOR SOMETIMES HANDS BACK A FULLY TRANSPARENT IMAGE of a window that is on
            // screen (a tall Settings window, 2026-09-27; not reproduced by screen, height or
            // off-screen placement). Then the window draws itself instead: no material or rounded
            // corners, but a picture rather than an empty file.
            let rep: NSBitmapImageRep
            // A window hanging past the screen edge comes back cut to the part on screen (a
            // 22-account Settings window, 2026-10-10): draw it whole instead.
            let whole = Int(window.frame.height * window.backingScaleFactor) - 2
            if let composited, !isBlank(composited), composited.pixelsHigh >= whole {
                rep = composited
            } else if let drawn = selfDrawn(window) {
                rep = drawn
                FileHandle.standardError.write(Data(
                    "snapshot: compositor image of \"\(title)\" was blank, drew the window instead\n".utf8))
            } else { continue }
            let file = dir.appendingPathComponent("\(title).png")
            guard let data = rep.representation(using: .png, properties: [:]) else { continue }
            try? data.write(to: file)
            FileHandle.standardError.write(Data("snapshot: \(file.path)\n".utf8))
        }
        // The launch existed to take these; nothing else it could do afterwards is wanted, and a
        // capture instance left running is a second Tally in the menu bar the user did not ask for.
        NSApp.terminate(nil)
    }

    /// A background launch can leave a window at its minimum height with its content scrolled out of
    /// sight (the Settings height report never arrived, 2026-10-10, old builds alike). Before the
    /// shutter, each window with a scroll view is grown to that scroll view's content, past the
    /// screen if the page is taller than it (a capture is of the whole page; the part off screen
    /// is drawn by `selfDrawn`); the launch quits right after, so nothing else ever sees the frame.
    @MainActor private static func growToContent() {
        for window in NSApp.windows where window.isVisible && window.styleMask.contains(.titled) {
            guard let scroll = tallestScrollView(in: window.contentView),
                  let content = scroll.documentView else { continue }
            // The titlebar strip as `SettingsWindowController.applyFixedSize` measures it: with a
            // full-size content view the scroll view spans the whole frame, so frame minus scroll
            // read 0 and the shot came out one titlebar short.
            let chrome = window.frame.height - window.contentLayoutRect.height
            let wanted = content.frame.height + chrome
            guard wanted > window.frame.height + 1 else { continue }
            var frame = window.frame
            frame.origin.y -= wanted - frame.height
            frame.size.height = wanted
            window.setFrame(frame, display: true)
        }
    }

    // The sidebar and the detail pane each hold a scroll view, and the sidebar's is the short one:
    // the tallest page in the window is the one the window must grow to.
    @MainActor private static func tallestScrollView(in view: NSView?) -> NSScrollView? {
        var scrolls: [NSScrollView] = []
        func collect(_ view: NSView) {
            if let scroll = view as? NSScrollView { scrolls.append(scroll) }
            view.subviews.forEach(collect)
        }
        if let view { collect(view) }
        return scrolls.filter { $0.documentView != nil }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    /// Every sampled pixel fully transparent. A grid rather than every pixel: a real window has
    /// opaque content across most of its area, so a sparse sample cannot miss it.
    private static func isBlank(_ rep: NSBitmapImageRep) -> Bool {
        for y in stride(from: 0, to: rep.pixelsHigh, by: 16) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 16)
            where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 { return false }
        }
        return true
    }

    /// The window drawn by AppKit rather than the compositor. The content view's superview is the
    /// frame view, so the title bar comes along with the content.
    @MainActor private static func selfDrawn(_ window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}
