import Foundation
import UserNotifications

/// Posts and withdraws the "this window needs you" notification. Every decision (which waits count,
/// how long one must stand, when it is taken back) is Rust's (`SessionWaitNotifier`, notify.rs); this
/// only polls it on a beat and turns its answers into notifications, and a click into a jump to the window.
@MainActor
final class SessionWaitNotifierLoop {
    static let shared = SessionWaitNotifierLoop()
    nonisolated static let categoryID = "ai.jetto.tally.sessionWait"
    nonisolated static let directoryKey = "directory"
    nonisolated static let childPidKey = "childPid"
    /// Only for routing: a click on the body jumps to the window.
    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: categoryID, actions: [], intentIdentifiers: [])
    }
    private static var systemEnabled: Bool { WaitReminderPreferences.enabled(WaitReminderPreferences.systemKey) }
    private static var previewEnabled: Bool { WaitReminderPreferences.enabled(WaitReminderPreferences.previewKey) }
    private var task: Task<Void, Never>?

    private init() {}

    func start() {
        guard task == nil, !DemoUsage.isActive, WindowSnapshot.directory == nil else { return }
        WaitReminderPreferences.migrate()
        let notifier = SessionWaitNotifier(nowMs: Self.nowMs())
        // Separate delivery cursors keep the quiet strip preview independent of the
        // system notification's hold time, permission dialog and withdrawal.
        let preview = SessionWaitNotifier(nowMs: Self.nowMs())
        let path = Self.spoolPath
        let hold = notifyDefaultHoldMs()
        task = Task { @MainActor in
            while !Task.isCancelled {
                let showPreview = Self.previewEnabled && EdgeStripController.shared.isVisible
                let sendSystem = Self.systemEnabled
                if sendSystem || showPreview {
                    let (actions, hints) = await Task.detached {
                        let now = Self.nowMs()
                        return (sendSystem ? notifier.poll(spoolPath: path, nowMs: now, holdMs: hold) : [],
                                showPreview ? preview.poll(spoolPath: path, nowMs: now, holdMs: 0) : [])
                    }.value
                    if Self.previewEnabled, !hints.isEmpty { EdgeStripController.shared.receiveWaits(hints) }
                    for action in actions { await Self.apply(action) }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    static func removeWaitNotifications() async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let ids = delivered.filter { $0.request.content.categoryIdentifier == categoryID }.map { $0.request.identifier }
        if !systemEnabled { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    /// A click on the notification: bring up the window's terminal, the same call a session card makes.
    static func jump(directory: String?, childPid: Int?) async {
        let handover = TerminalJump.prepare()
        if !(await TerminalJump.jump(directory: directory, childPid: childPid, from: handover)) {
            TerminalJumpNotice.shared.jumpFailed()
        }
    }

    private nonisolated static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static var spoolPath: String {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "TallySessionWaitSpool") { return path }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tally/events/spool.jsonl").path
    }

    private static func apply(_ action: FfiNotifyAction) async {
        let center = UNUserNotificationCenter.current()
        switch action {
        case .withdraw(let id):
            center.removeDeliveredNotifications(withIdentifiers: [id])
            center.removePendingNotificationRequests(withIdentifiers: [id])
        case .post(let id, let kind, let project, let directory, let childPid):
            guard systemEnabled, (try? await center.requestAuthorization(options: [.alert, .sound])) == true,
                  systemEnabled else { return }
            let content = UNMutableNotificationContent()
            content.title = project.map { String(format: L("%@ needs you"), $0) } ?? L("A window needs you")
            content.body = kind == "question" ? L("A question is waiting") : L("A permission prompt is waiting")
            content.sound = .default
            content.categoryIdentifier = categoryID
            content.threadIdentifier = categoryID
            content.userInfo = [directoryKey: directory ?? "", childPidKey: childPid.map { String($0) } ?? ""]
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            if !systemEnabled { center.removeDeliveredNotifications(withIdentifiers: [id]) }
        }
    }
}
