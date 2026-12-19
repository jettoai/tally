import Foundation

/// Posts one notification per stretch in which the account set as Claude in Chrome's is not
/// connected: again only after it recovered and dropped once more. Driven by the CLI's knock and by
/// the refresh loop; reads the signal the CLI writes (Tally/Core/ChromeSettingSignal.swift). Never
/// changes the setting.
@MainActor
final class ChromeSettingNotifier {
    static let shared = ChromeSettingNotifier()
    private let memory = ChromeSettingNotifyMemory(defaults: .standard)
    private init() {}

    /// Registered once, for the life of the process.
    func install() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(chromeSettingGapChangedNotification), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let accounts = UsageStore.shared.lastPublishedAccounts
                // A build nobody installed alerts nothing; before the first publish there are no
                // account names yet, and that refresh pass reads the signal itself.
                guard !BuildVariant.isUnshipped, !accounts.isEmpty else { return }
                ChromeSettingNotifier.shared.evaluate(accounts: accounts)
            }
        }
    }

    func evaluate(accounts: [AccountUsage]) {
        let setting = LaunchPolicyStore.shared.chromeAccount
        // A new choice is noted here rather than in the store so the store stays free of the app.
        memory.choose(setting, now: Date())
        // Nothing to report without a setting: do not touch the file.
        guard let setting, !setting.isEmpty else { return }
        let name = accounts.first { $0.id == setting }?.accountLabel ?? setting
        Task {
            // Off the main thread: even this tiny file's open() has hung the app (TALLY-BJ).
            let signal = await Task.detached(priority: .utility) { readChromeSettingGapSignal() }.value
            // Claim only after the await, with no suspension inside, so two overlapping passes
            // post once and a choice changed meanwhile is not reported.
            guard LaunchPolicyStore.shared.chromeAccount == setting, let signal,
                  memory.claim(setting: setting, signal: signal) else { return }
            let alert = chromeSettingGapAlert(name: name, localize: L)
            _ = await SystemAlert.post(title: alert.title, body: alert.body, at: signal.at)
        }
    }
}
