import AppKit

/// `-TallyConfirmProbe <surface>:<step>` (Dev build or demo data): opens the redeem confirmation on
/// one surface at launch, with a demo account, and writes what AppKit says about it to
/// `TallyConfirmProbe.txt` in the temporary directory. It exists because the demo's redeem button is
/// disabled and a hardware keypress would take the desktop (CaptureLaunch family).
///
/// Surfaces: `panel`, `popover`, `main`, `settings`. Steps: `hold` leaves the sheet up for a
/// screenshot; `esc` sends an Escape key event to the app's own event queue (`NSApp.sendEvent`, no
/// hardware, no other app involved); `close` closes the host the way the user would.
/// The question is the real redeem question; nothing is ever redeemed: its action only writes a line.
@MainActor
enum ConfirmProbe {
    static func runIfAsked() {
        guard DemoUsage.isActive || BuildVariant.isDev,
              let spec = UserDefaults.standard.string(forKey: "TallyConfirmProbe") else { return }
        let parts = spec.split(separator: ":").map(String.init)
        let surface = parts.first ?? "panel"
        let step = parts.count > 1 ? parts[1] : "hold"
        if surface == "main" { MainWindowController.shared.show(activating: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { run(surface: surface, step: step) }
    }

    private static var lines: [String] = []

    private static func say(_ text: String) {
        lines.append(text)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TallyConfirmProbe.txt")
        try? lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func host(_ surface: String) -> NSWindow? {
        switch surface {
        case "popover": return StatusItemController.shared?.popoverWindow
        case "main": return MainWindowController.shared.hostWindow
        case "settings": return SettingsWindowController.shared.window
        default: return PinnedPanelController.shared.window
        }
    }

    private static func run(surface: String, step: String) {
        lines = []
        say("windows: " + NSApp.windows.map { "\(type(of: $0)) visible=\($0.isVisible) \($0.frame)" }.joined(separator: " | "))
        guard let window = host(surface) else { return say("no host window for \(surface)") }
        say("surface=\(surface) step=\(step) host visible=\(window.isVisible) key=\(window.isKeyWindow) appActive=\(NSApp.isActive)")
        say("HOST windowNumber=\(window.windowNumber)")
        if step == "before" { return }
        // The real question, built the way the redeem button builds it, on a demo account that
        // has a banked reset. Only the action differs: it writes a line and spends nothing.
        let accounts = UsageStore.shared.accounts
        guard let usage = accounts.first(where: { $0.resetCreditsNextExpiry != nil }) ?? accounts.first else {
            return say("no demo account")
        }
        let label = SettingsStore.shared.displayLabel(accountID: usage.id, fallback: usage.accountLabel)
        say("account=\(usage.id)")
        let opened = CentredAlert.confirm(title: "\(label) · \(L("Use a reset"))",
                                          body: RedeemAction.confirmMessage(for: usage),
                                          confirmTitle: L("Redeem"), on: window) { ok in
            say("COMPLETION confirmed=\(ok)")
        }
        let second = CentredAlert.confirm(title: "second", body: "second", confirmTitle: "second",
                                          on: window) { _ in say("SECOND PRESS COMPLETION (must never print)") }
        say("first press opened=\(opened) second press opened=\(second)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard let sheet = window.attachedSheet else { return say("no attached sheet") }
            let parent = window.frame, child = sheet.frame
            say("sheet attached=true sheetParentIsHost=\(sheet.sheetParent === window) sheetIsKey=\(sheet.isKeyWindow) hostIsKey=\(window.isKeyWindow) appActive=\(NSApp.isActive)")
            say("sheet firstResponder=\(String(describing: sheet.firstResponder.map { type(of: $0) })) sheet frame=\(child) host frame=\(parent) inside=\(parent.contains(child))")
            say("SHEET windowNumber=\(sheet.windowNumber) frontmost-other-app=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
            switch step {
            case "esc":
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: sheet.windowNumber, context: nil,
                                             characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                             isARepeat: false, keyCode: 53)
                say("sending Escape keyDown into NSApp.sendEvent")
                if let event { NSApp.sendEvent(event) }
            case "close":
                say("closing the host")
                switch surface {
                case "panel": PinnedPanelController.shared.hide()
                case "popover": StatusItemController.shared?.closePopover()
                default: window.close()
                }
            default:
                break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                say("after step: attachedSheet=\(window.attachedSheet != nil) hostVisible=\(window.isVisible)")
            }
        }
    }
}
