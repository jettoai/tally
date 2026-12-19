import AppKit
import Observation
import UniformTypeIdentifiers

/// Only apps with a known reconnect path. An existing session always uses its real owner.
enum DesktopTerminal: String, CaseIterable {
    case herdr = "dev.herdr.app"
    case ghostty = "com.mitchellh.ghostty"
    case warp = "dev.warp.Warp-Stable"
    case iterm = "com.googlecode.iterm2"
    case terminal = "com.apple.Terminal"

    var name: String {
        switch self {
        case .herdr: "Herdr"
        case .ghostty: "Ghostty"
        case .warp: "Warp"
        case .iterm: "iTerm2"
        case .terminal: "Terminal"
        }
    }

    @MainActor var url: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawValue)
    }

    /// macOS chooses handlers by document type. Ignore editors registered for shell scripts.
    @MainActor static var system: Self? {
        guard let type = UTType(filenameExtension: "command"),
              let url = NSWorkspace.shared.urlForApplication(toOpen: type),
              let id = Bundle(url: url)?.bundleIdentifier else { return nil }
        return Self(rawValue: id)
    }
}

@MainActor @Observable
final class TerminalPreference {
    static let shared = TerminalPreference()
    static let key = "reconnectTerminal"
    private var recent: DesktopTerminal?
    @ObservationIgnored private var observer: NSObjectProtocol?

    /// Remember one supported app in memory. No window titles, usage history or persistent tracking.
    func install() {
        guard observer == nil else { return }
        remember(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        if recent == nil { recent = Self.frontmostVisibleTerminal() }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { notification in
            let id = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { TerminalPreference.shared.remember(id) }
        }
    }

    /// Seed the activation history once, even when another app is covering the terminal.
    /// WindowServer lists windows front to back. We only need their layer and owner PID.
    private static func frontmostVisibleTerminal() -> DesktopTerminal? {
        let apps = NSWorkspace.shared.runningApplications.reduce(into: [pid_t: DesktopTerminal]()) { result, app in
            if let id = app.bundleIdentifier, let terminal = DesktopTerminal(rawValue: id) {
                result[app.processIdentifier] = terminal
            }
        }
        guard !apps.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            if let pid = window[kCGWindowOwnerPID as String] as? pid_t, let terminal = apps[pid] { return terminal }
        }
        return nil
    }

    private func remember(_ id: String?) {
        if let id, let terminal = DesktopTerminal(rawValue: id), terminal != recent {
            recent = terminal
        }
    }

    func preferred(_ choice: String, front: String?, available: [DesktopTerminal]) -> DesktopTerminal? {
        let current = front.flatMap(DesktopTerminal.init(rawValue:))
        let last = recent.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0.rawValue).isEmpty ? nil : $0 }
        let selected = terminalHostPreferred(preference: choice, previous: (current ?? last)?.rawValue,
                                             system: DesktopTerminal.system?.rawValue, available: available.map(\.rawValue))
        return selected.flatMap(DesktopTerminal.init(rawValue:))
    }

    /// Open only in the app the user selected. Never let LaunchServices pick another handler.
    static func open(_ document: String, with terminal: DesktopTerminal) async -> Bool {
        let file = URL(fileURLWithPath: document)
        do {
            guard terminal != .herdr, let url = terminal.url else { throw CocoaError(.fileNoSuchFile) }
            let app = try await NSWorkspace.shared.open([file], withApplicationAt: url, configuration: .init())
            guard app.bundleIdentifier == terminal.rawValue else { throw CocoaError(.fileReadUnknown) }
            // The command removes itself when executed. Clean up an unopened request too.
            Task.detached {
                try? await Task.sleep(for: .seconds(60))
                try? FileManager.default.removeItem(at: file)
            }
            return true
        } catch {
            Task.detached { try? FileManager.default.removeItem(at: file) }
            return false
        }
    }
}
