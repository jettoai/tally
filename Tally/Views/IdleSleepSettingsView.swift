import SwiftUI

/// Localize through the idle-sleep string table (`IdleSleep.xcstrings`): the feature's own words
/// live in a catalog of their own so the Launch page, the board and the terminal prompt share one
/// small file. The key is the English text, as everywhere else in the app.
func LI(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), table: "IdleSleep", bundle: AppLocale.bundle)
}

/// The Launch page's idle-sleep block: one switch (off = shadow mode), the two idle thresholds and
/// the PM-window exclusion, all written to `~/.tally/idle-sleep.json` where the supervisors read
/// them. Nothing here ends a window; the supervisors decide, and with the switch off they only log.
struct IdleSleepSettingsView: View {
    @Bindable var store: IdleSleepStore

    private static let lineChoices = [6, 12, 24, 48, 72]
    private static let mainChoices = [12, 24, 48, 72, 168]

    var body: some View {
        let config = store.config
        SettingsToggleRow(
            title: LI("Sleep idle windows"),
            subtitle: config.enabled
                ? LI("Idle windows end their Claude Code and wait for Enter to resume.")
                : LI("Shadow: Tally only records what it would put to sleep."),
            icon: "moon.zzz",
            info: LI("A window with no conversation for the hours set below ends its Claude Code process and stays in its terminal pane. Press Enter in the pane to resume the same conversation. Windows with background work, an open dialog or an unsent draft never sleep. While this is off, Tally only writes what it would have done to ~/.tally/idle-sleep-shadow.log."),
            isOn: Binding(get: { config.enabled }, set: { value in store.update(.enabled(value)) }))
        SettingsDivider()
        hoursRow(title: LI("Parallel lines"),
                 subtitle: LI("Hours without a conversation before a worktree window sleeps."),
                 icon: "arrow.triangle.branch", choices: Self.lineChoices,
                 hours: Binding(get: { config.lineHours }, set: { value in store.update(.lineHours(value)) }))
        SettingsDivider()
        hoursRow(title: LI("Main windows"),
                 subtitle: LI("Hours without a conversation before a main checkout window sleeps."),
                 icon: "rectangle", choices: Self.mainChoices,
                 hours: Binding(get: { config.mainHours }, set: { value in store.update(.mainHours(value)) }))
        SettingsDivider()
        SettingsToggleRow(
            title: LI("Keep the PM window awake"),
            subtitle: LI("The window in your Claude home folder never sleeps."),
            icon: "person.crop.square",
            isOn: Binding(get: { config.excludePM }, set: { value in store.update(.excludePM(value)) }))
            .onAppear { store.reload() }
    }

    /// The preset hours, plus the stored value when it is not one of them: a hand-edited 36 must
    /// show as 36 rather than as a picker with nothing selected.
    private func hoursRow(title: String, subtitle: String, icon: String, choices: [Int],
                          hours selection: Binding<Int>) -> some View {
        let value = selection.wrappedValue
        let options = choices.contains(value) ? choices : (choices + [value]).sorted()
        return SettingsRow(title: title, subtitle: subtitle, icon: icon) {
            Picker("", selection: selection) {
                ForEach(options, id: \.self) { hours in
                    Text(String(localized: "\(hours) h", table: "IdleSleep", bundle: AppLocale.bundle)).tag(hours)
                }
            }
            .labelsHidden()
        }
    }
}
