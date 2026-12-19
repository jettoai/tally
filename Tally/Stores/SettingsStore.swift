import Foundation
import Observation

/// User preferences, persisted to UserDefaults. Shared singleton so the popover, settings window, and
/// status item all read the same state.
@MainActor
@Observable
final class SettingsStore {
    static let shared = SettingsStore()

    /// Provider ids the user has enabled (default: all shipped providers).
    var enabledProviders: Set<String> {
        didSet { UserDefaults.standard.set(Array(enabledProviders), forKey: "enabledProviders") }
    }

    /// Per-account display-name overrides, keyed by account id.
    var accountLabels: [String: String] {
        didSet { UserDefaults.standard.set(accountLabels, forKey: "accountLabels") }
    }

    /// Nicknames of accounts the user removed in Tally, parked under provider + config home path so
    /// the same folder found again gets its name back (rules: rust/crates/core/src/accounts/labels.rs).
    var accountLabelArchive: [String: String] {
        didSet { UserDefaults.standard.set(accountLabelArchive, forKey: "accountLabelArchive") }
    }

    /// The user's custom card order (account ids). Empty = discovery order. Applied everywhere (popover,
    /// dashboard, menu bar) so drag-reordering the cards reorders the whole app consistently.
    var accountOrder: [String] {
        didSet {
            UserDefaults.standard.set(accountOrder, forKey: "accountOrder")
            UsageStore.shared.onChange?()   // keep the AppKit menu-bar order in sync
        }
    }

    /// The user's own order for the SESSION board, by project directory (`SessionBoardOrder` says
    /// why it is not by session). Empty = the board sits in the seats it took, which is where it
    /// sits until a card is dragged.
    ///
    /// KEPT WHEN THE STATE SORT TAKES OVER, never erased by it: the switch below is a changeover
    /// between two orders, and an arrangement thrown away by flipping a switch would be one the
    /// hand has to build again to get back to.
    ///
    /// Persisted, unlike the board's filter one file over: the filter is a question asked while
    /// looking ("what is actually connected to me?"), this is an arrangement somebody made and
    /// expects to find again after a restart, and after the sessions that were in it have ended.
    var sessionBoardOrder: [String] {
        didSet { SessionBoardOrder.save(sessionBoardOrder, to: .standard) }
    }

    /// WHICH OF THE BOARD'S TWO ORDERS IS GOVERNING IT: the state sort, asked afresh whenever the
    /// board is opened, or the user's own hand. On, an opening surface seats the board by what the
    /// sessions are doing at that moment (what needs somebody first) and it then holds those seats
    /// for as long as it is up (`SessionRosterStore.seatingOnOpen`); off, the board holds the seats
    /// it has and the arrangement that was dragged into them.
    ///
    /// A MODE RATHER THAN AN ACTION (2026-08-15). It was a button that sorted once, which is a
    /// control whose whole effect is over the instant it is pressed: a session that started waiting
    /// a minute later sat wherever it happened to sit, and the only way to see the board as it stood
    /// was to press again. A switch that is ON has to keep being true of every board handed over,
    /// so the sort is asked again at each opening rather than only at the one press.
    ///
    /// AND THE HAND TAKES IT BACK BY USING IT: dragging a card while this is on turns it off
    /// (`sessionsReorderGesture`), because a board that re-sorted itself out from under a drag would
    /// be answering two owners at once. Owner's ruling, and the reason the arrangement above is
    /// remembered rather than erased: the switch is how you change your mind, in either direction.
    var sessionBoardSortsByState: Bool {
        didSet {
            UserDefaults.standard.set(sessionBoardSortsByState, forKey: "sessionBoardSortsByState")
        }
    }

    /// Accounts hidden from the menu-bar strip (empty = all shown). Stored as a hidden-set so new
    /// accounts default to visible.
    var menuBarHiddenAccounts: Set<String> {
        didSet { UserDefaults.standard.set(Array(menuBarHiddenAccounts), forKey: "menuBarHiddenAccounts") }
    }

    /// Accounts the user switched off entirely: not polled, no card, no menu-bar segment, skipped
    /// by the `tally` CLI (excluded from the snapshot). Stored as a disabled-set so new accounts
    /// default to on.
    var disabledAccounts: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(disabledAccounts), forKey: "disabledAccounts")
            UsageStore.shared.onChange?()
        }
    }

    /// Show meters as used vs remaining.
    var displayMode: DisplayMode {
        didSet {
            UserDefaults.standard.set(displayMode.rawValue, forKey: "displayMode")
            // The menu-bar strip is AppKit - it only repaints on `onChange`, not via SwiftUI
            // observation, so toggling used/remaining must nudge it or it keeps the old direction.
            UsageStore.shared.onChange?()
            // The status line reads the mode from the snapshot; republish (no refetch).
            UsageStore.shared.republishSnapshot()
        }
    }

    /// One menu-bar segment per account, or one per provider summing its accounts (see
    /// `MenuBarLayout`).
    var menuBarLayout: MenuBarLayout {
        didSet {
            UserDefaults.standard.set(menuBarLayout.rawValue, forKey: "menuBarLayout")
            // The strip is AppKit - it repaints on `onChange`, not through SwiftUI observation.
            UsageStore.shared.onChange?()
        }
    }

    /// Adds a thinner inner ring (the 5-hour window) to each menu-bar ring. Off by default.
    var menuBarShowSession: Bool {
        didSet {
            UserDefaults.standard.set(menuBarShowSession, forKey: "menuBarShowSession")
            UsageStore.shared.onChange?()
        }
    }

    /// Show every model-scoped window, or just the highest-tier headline (default).
    var showAllModels: Bool {
        didSet { UserDefaults.standard.set(showAllModels, forKey: "showAllModels") }
    }

    /// Minutes between background refreshes.
    var refreshIntervalMinutes: Int {
        didSet {
            UserDefaults.standard.set(refreshIntervalMinutes, forKey: "refreshIntervalMinutes")
            UsageStore.shared.rescheduleRefresh()
        }
    }

    /// UI language override; nil follows the system locale.
    var languageOverride: String? {
        didSet { AppLocale.override = languageOverride }
    }

    /// Whether the usage panel is pinned as an always-on-top floating window (vs the transient popover).
    /// The window's position is persisted separately by AppKit's frame autosave.
    var isUsagePanelPinned: Bool {
        didSet { UserDefaults.standard.set(isUsagePanelPinned, forKey: "isUsagePanelPinned") }
    }

    /// The pinned panel draws a behind-window glass (desktop vibrancy) base instead of a solid one.
    /// The fleet gauge (cross-account weekly pool + pace forecast) above the cards.
    var showFleetGauge: Bool {
        didSet { UserDefaults.standard.set(showFleetGauge, forKey: "showFleetGauge") }
    }

    /// The usage advisor strip (the "do I need another account?" verdict line under the fleet
    /// gauge). Its own switch, independent of the fleet gauge, so either can show alone.
    var showAdvisor: Bool {
        didSet { UserDefaults.standard.set(showAdvisor, forKey: "showAdvisor") }
    }

    /// Which window the advisor row's second line reads its acct/wk figure over: one of
    /// `UsageAdvisor.displayWindows`, cycled by clicking that line.
    ///
    /// A VIEW SETTING AND ONLY THAT. The conclusion on the first line stays on its own rule whatever
    /// this says: a recommendation that changed with the reader's zoom level would be a different
    /// piece of advice per click. What this moves is the figure, which answers "is this month's
    /// average still what I am doing THIS week".
    ///
    /// Remembered because it is an opinion about how the reader reads, not about this session.
    var advisorWindowDays: Double {
        didSet { UserDefaults.standard.set(advisorWindowDays, forKey: "advisorWindowDays") }
    }

    /// Notify when the whole machine's CPU stays above the line for half a minute, naming the
    /// project behind it (CPUAlertLogic.swift, which reads the same key). On by default.
    var cpuAlertEnabled: Bool {
        didSet { UserDefaults.standard.set(cpuAlertEnabled, forKey: CPUAlertLogic.enabledKey) }
    }

    /// Notify when any one process holds 80% of a core for 15 minutes, and again when it calms
    /// down (ProcessCPUWatchLogic.swift, which reads the same key). On by default.
    var processCPUAlertEnabled: Bool {
        didSet { UserDefaults.standard.set(processCPUAlertEnabled, forKey: ProcessCPUWatchLogic.enabledKey) }
    }

    /// Banners for sustained system load or low free memory; health reporting stays active.
    var hostHealthAlertEnabled: Bool {
        didSet { UserDefaults.standard.set(hostHealthAlertEnabled, forKey: HostHealthLogic.alertEnabledKey) }
    }

    /// Providers whose account cards are folded away behind their fleet gauge (clicking the gauge
    /// row toggles it). A view gesture, not a Settings item: the collapse only takes effect while
    /// that provider's gauge is actually on screen, so cards can never become unreachable.
    var collapsedProviders: Set<String> {
        didSet { UserDefaults.standard.set(collapsedProviders.sorted(), forKey: "collapsedProviders") }
    }

    /// Both entry points call this one - the chevron on the provider's gauge row and the section
    /// heading down in the cards - and the rule itself is pure (`PanelSections.toggling`), so the
    /// two surfaces read one state rather than keeping two.
    func toggleCollapsed(_ providerID: String) {
        collapsedProviders = PanelSections.toggling(providerID, in: collapsedProviders)
    }

    /// Status line renders the full quota line (bars + resets) even when wrapping a custom
    /// status line - for people who drop their own quota rendering and rely on Tally's.
    /// Off = the minimal signal, which never disturbs a layout someone else designed.
    var statuslineFullQuota: Bool {
        didSet {
            UserDefaults.standard.set(statuslineFullQuota, forKey: "statuslineFullQuota")
            // The CLI learns this from the snapshot; republish (no refetch) so it's immediate.
            UsageStore.shared.republishSnapshot()
        }
    }

    /// Fixed to the Detailed panel (B-4059): the panel no longer offers a density. Still a read, so
    /// every view that branches on it, the private overlay's included, keeps compiling unchanged; the
    /// `panelDensity` key an older build stored is simply never read again.
    var panelDensity: PanelDensity { .list }

    /// How the pinned panel is drawn (see `PinnedStyle`) and which way a strip runs. A fresh install
    /// starts on the edge strip; anyone already running keeps what they have. Stored under `pinnedForm` and
    /// `pinnedAxis`; the single `pinnedStyle` key older builds wrote is read once (see `init`) and
    /// then left alone, so a downgrade still finds the choice it understands.
    var pinnedStyle: PinnedStyle {
        didSet { UserDefaults.standard.set(pinnedStyle.rawValue, forKey: "pinnedForm") }
    }
    var pinnedAxis: PinnedAxis {
        didSet { UserDefaults.standard.set(pinnedAxis.rawValue, forKey: "pinnedAxis") }
    }

    var isPanelTranslucent: Bool {
        didSet { UserDefaults.standard.set(isPanelTranslucent, forKey: "isPanelTranslucent") }
    }

    /// Cards in one continuous grid or split into a section per provider. Defaults to on: an install
    /// that never chose sees its providers apart (2026-09-28). With a single provider the grouped
    /// layout draws no headings (`PanelSections`), so the default costs that install nothing.
    var groupByProvider: Bool {
        didSet { UserDefaults.standard.set(groupByProvider, forKey: "groupByProvider") }
    }

    private init() {
        let defaults = UserDefaults.standard
        enabledProviders = defaults.stringArray(forKey: "enabledProviders").map(Set.init)
            ?? Set(ProviderCatalog.descriptors.map(\.id))
        accountLabels = (defaults.dictionary(forKey: "accountLabels") as? [String: String]) ?? [:]
        accountLabelArchive = (defaults.dictionary(forKey: "accountLabelArchive") as? [String: String]) ?? [:]
        accountOrder = defaults.stringArray(forKey: "accountOrder") ?? []
        // Held in a local as well because the switch below is read off it, and a property cannot be
        // read back until every one of them has a value.
        let arrangement = SessionBoardOrder.load(from: defaults)
        sessionBoardOrder = arrangement
        // NEVER CHOSEN IS READ OFF THE BOARD ITSELF. A machine that already has an arrangement was
        // dragged by hand while the state sort was a button, so it starts with the switch off and
        // finds that arrangement exactly where it left it; one that has none starts with it on,
        // which is what its board did at every launch before the switch existed. Either way the
        // first draw after an update is the order the user last saw, which is the only reading that
        // does not move a board behind somebody's back.
        sessionBoardSortsByState = defaults.object(forKey: "sessionBoardSortsByState") as? Bool
            ?? arrangement.isEmpty
        menuBarHiddenAccounts = Set(defaults.stringArray(forKey: "menuBarHiddenAccounts") ?? [])
        disabledAccounts = Set(defaults.stringArray(forKey: "disabledAccounts") ?? [])
        displayMode = DisplayMode(rawValue: defaults.string(forKey: "displayMode") ?? "") ?? .remaining
        // POOLED IS THE DEFAULT (owner ruling, 2026-08-12): the bar is asked "how much is left",
        // and one figure per provider answers it at a glance where N marks ask the reader to add
        // up. `nil` here is "never chosen", not "chose accounts" - this key is written only by the
        // Display pane's picker (property observers do not run during init), so flipping the
        // fallback moves everyone who never expressed a preference and nobody who did.
        menuBarLayout = MenuBarLayout(rawValue: defaults.string(forKey: "menuBarLayout") ?? "")
            ?? .pooled
        // `bool(forKey:)` reads an unset key as false and also parses a `-menuBarShowSession YES` launch argument.
        menuBarShowSession = defaults.bool(forKey: "menuBarShowSession")
        showAllModels = defaults.object(forKey: "showAllModels") as? Bool ?? false
        // Default 5 minutes: a public-friendly default - each poll spawns the provider CLIs, so
        // faster ticks trade background CPU for freshness. Users can go down to 1 min (reads run
        // under the CLIs' own first-party identity, which gets the generous rate-limit bucket).
        let interval = defaults.integer(forKey: "refreshIntervalMinutes")
        // Clamp to the picker's options so a legacy 30/60 value can't leave the picker blank.
        // Default to the fastest poll: the target user runs several paid accounts hard, where a
        // 5-hour window moves percentage points per minute and stale numbers mislead smart pick
        // (Albert's call, 2026-07-20). Overlap is guarded by isRefreshing, and users can still
        // slow it down to 2/5/15.
        refreshIntervalMinutes = [1, 2, 5, 15].contains(interval) ? interval : 1
        languageOverride = AppLocale.override
        // Read before anything below writes `pinnedForm`, and before AppDelegate's `recordLaunch()`.
        let storedForm = defaults.string(forKey: "pinnedForm")
        let legacyForm = defaults.string(forKey: "pinnedStyle")
        let hadLaunched = LaunchAtLoginDefault.hasLaunchedBefore()
        let fresh = PinnedStyle.isFreshInstall(form: storedForm, legacy: legacyForm, hasLaunchedBefore: hadLaunched)
        // `bool(forKey:)` for a present key keeps parsing a `-isUsagePanelPinned YES` launch argument (a string).
        let initialPin = PinnedStyle.initialPin(
            stored: defaults.object(forKey: "isUsagePanelPinned") == nil ? nil : defaults.bool(forKey: "isUsagePanelPinned"),
            freshInstall: fresh)
        isUsagePanelPinned = initialPin
        // Property observers do not run in init: store it once, or a fresh install's second launch (now
        // "launched before", key still absent) would read false and drop the strip.
        defaults.set(initialPin, forKey: "isUsagePanelPinned")
        showFleetGauge = defaults.object(forKey: "showFleetGauge") as? Bool ?? true
        showAdvisor = defaults.object(forKey: "showAdvisor") as? Bool ?? true
        // Anything that is not one of the offered windows reads as the default (the full lookback),
        // which covers a missing key, a build that offered a window this one no longer does, and a
        // hand-edited plist.
        let storedWindow = defaults.object(forKey: "advisorWindowDays") as? Double ?? 0
        advisorWindowDays = UsageAdvisor.displayWindows.contains(storedWindow)
            ? storedWindow : UsageAdvisor.lookbackDays
        cpuAlertEnabled = CPUAlertLogic.isEnabled(defaults)
        processCPUAlertEnabled = ProcessCPUWatchLogic.isEnabled(defaults)
        let hostAlerts = HostHealthLogic.alertsEnabled(defaults)
        hostHealthAlertEnabled = hostAlerts
        // Property observers do not run in init. Seed once, preserving earlier CPU-alert opt-outs.
        defaults.set(hostAlerts, forKey: HostHealthLogic.alertEnabledKey)
        collapsedProviders = Set(defaults.stringArray(forKey: "collapsedProviders") ?? [])
        statuslineFullQuota = defaults.bool(forKey: "statuslineFullQuota")
        let pin = PinnedStyle.resolve(form: storedForm,
                                      axis: defaults.string(forKey: "pinnedAxis"),
                                      legacy: legacyForm,
                                      hasLaunchedBefore: hadLaunched)
        pinnedStyle = pin.0
        pinnedAxis = pin.1
        // Property observers do not run in init: write the migrated choice once so the next launch reads the new keys.
        defaults.set(pin.0.rawValue, forKey: "pinnedForm")
        defaults.set(pin.1.rawValue, forKey: "pinnedAxis")
        isPanelTranslucent = defaults.object(forKey: "isPanelTranslucent") as? Bool ?? true
        groupByProvider = defaults.object(forKey: "groupByProvider") as? Bool ?? true
        defaults.removeObject(forKey: "gaugeFocus")  // retired picker: the panel always shows the weekly total
        // The launch policy file leaves out the pin of an account that is switched off. Wired here, and
        // the app touches this store before it starts anything that publishes (AppDelegate).
        LaunchPolicyStore.shared.accountIsSwitchedOff = { SettingsStore.shared.isSwitchedOff($0, providerID: $1) }
    }

    func isEnabled(_ providerID: String) -> Bool { enabledProviders.contains(providerID) }

    func setEnabled(_ providerID: String, _ on: Bool) {
        if on { enabledProviders.insert(providerID) } else { enabledProviders.remove(providerID) }
    }

    func isAccountEnabled(_ accountID: String) -> Bool { !disabledAccounts.contains(accountID) }

    /// The account, or its whole provider, is switched off: one answer for the policy file and the snapshot.
    func isSwitchedOff(_ accountID: String, providerID: String) -> Bool {
        !isAccountEnabled(accountID) || !isEnabled(providerID)
    }

    func setAccountEnabled(_ accountID: String, _ on: Bool) {
        if on { disabledAccounts.remove(accountID) } else { disabledAccounts.insert(accountID) }
    }

    /// Reorder ONE provider's accounts: the provider's slots in the global order keep their
    /// positions, only which account occupies which slot changes - so reordering Claude 1/2 never
    /// shuffles them relative to Codex.
    func applyProviderOrder(orderedProviderIDs: [String], allIDs: [String]) {
        var iterator = orderedProviderIDs.makeIterator()
        let providerSet = Set(orderedProviderIDs)
        accountOrder = orderedAccountIDs(allIDs).map {
            providerSet.contains($0) ? (iterator.next() ?? $0) : $0
        }
    }

    func isShownInMenuBar(_ accountID: String) -> Bool { !menuBarHiddenAccounts.contains(accountID) }

    func setShownInMenuBar(_ accountID: String, _ shown: Bool) {
        if shown { menuBarHiddenAccounts.remove(accountID) } else { menuBarHiddenAccounts.insert(accountID) }
    }

    /// Sort account ids by the saved custom order; ids not in the order keep their input order at the end.
    func orderedAccountIDs(_ ids: [String]) -> [String] {
        let rank = Dictionary(accountOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.enumerated().sorted { lhs, rhs in
            let lr = rank[lhs.element] ?? Int.max
            let rr = rank[rhs.element] ?? Int.max
            return lr == rr ? lhs.offset < rhs.offset : lr < rr
        }.map(\.element)
    }

    /// Drag-reorder: move `dragged` past `target` - after it when moving forward, before it when
    /// moving backward (always inserting AT the target's index made a forward drag onto the adjacent
    /// card a no-op). Returns whether the order actually changed, so the caller can gate haptics.
    @discardableResult
    func moveAccount(_ dragged: String, onto target: String, allIDs: [String]) -> Bool {
        let current = orderedAccountIDs(allIDs)
        guard dragged != target,
              let from = current.firstIndex(of: dragged),
              let to = current.firstIndex(of: target) else { return false }
        var order = current
        order.remove(at: from)
        guard let adjusted = order.firstIndex(of: target) else { return false }
        order.insert(dragged, at: min(from < to ? adjusted + 1 : adjusted, order.count))
        guard order != current else { return false }
        accountOrder = order
        return true
    }

    /// Drag-reorder INSIDE one provider's section (the grouped layout). Same reading as
    /// `moveAccount` - past the target when moving forward, before it when moving backward - but the
    /// result is written back through `applyProviderOrder`: the provider's slots in the global order
    /// keep their positions and only which sibling sits in which slot changes.
    ///
    /// A global move is wrong here twice over. It shifts the other providers' entries, and because
    /// the sections are ordered by each provider's FIRST appearance in the global order, a move past
    /// a foreign entry can swap two whole sections: `[Claude1, Codex1, Claude2, Codex2]` with
    /// Claude1 dropped on Claude2 became `[Codex1, Claude2, Claude1, Codex2]`, which put Codex's
    /// section above Claude's and silently rewrote the flat order the user would see again the
    /// moment grouping went back off (Codex review, 2026-08-02).
    ///
    /// A target from another provider returns false: sections own their cards, so a foreign card is
    /// no seat. That rule lives here rather than at the gesture, so it cannot be forgotten by a
    /// second caller.
    @discardableResult
    func moveAccountWithinProvider(_ dragged: String, onto target: String,
                                   siblingIDs: [String], allIDs: [String]) -> Bool {
        let siblings = Set(siblingIDs)
        guard siblings.contains(dragged), siblings.contains(target) else { return false }
        let current = orderedAccountIDs(allIDs).filter(siblings.contains)
        guard let from = current.firstIndex(of: dragged),
              let to = current.firstIndex(of: target) else { return false }
        var members = current
        members.remove(at: from)
        guard let adjusted = members.firstIndex(of: target) else { return false }
        members.insert(dragged, at: min(from < to ? adjusted + 1 : adjusted, members.count))
        guard members != current else { return false }
        applyProviderOrder(orderedProviderIDs: members, allIDs: allIDs)
        return true
    }

    /// Forget everything this store remembers about ONE account - the user removed it (its config
    /// home went to the Trash, see RemoveAccountAction).
    ///
    /// All four collections in one pass, through the value that names them together
    /// (`AccountSettingsTraces`), because an account id is derived from its config home's name: a
    /// later `~/.claude3` IS `claude:.claude3` again, and would inherit whatever this forgot.
    ///
    /// The nickname alone is parked rather than dropped (`accountLabelArchive`): it comes back if
    /// the same config home is found again, and only then.
    func forgetAccount(_ accountID: String, providerID: String, home: String, defaultLabel: String) {
        accountLabelArchive = accountLabelArchiveOnRemoval(
            archive: accountLabelArchive, providerId: providerID, home: home,
            label: accountLabels[accountID], defaultLabel: defaultLabel)
        let next = AccountSettingsTraces(labels: accountLabels, order: accountOrder,
                                         menuBarHidden: menuBarHiddenAccounts,
                                         disabled: disabledAccounts).forgetting(accountID)
        accountLabels = next.labels
        accountOrder = next.order
        menuBarHiddenAccounts = next.menuBarHidden
        disabledAccounts = next.disabled
    }

    /// Give a rediscovered account its parked nickname back when it has none (an account found at
    /// the same config home as one the user removed). Run on every adopted discovery set.
    func restoreArchivedLabels(for accounts: [ProviderAccount]) {
        guard !accountLabelArchive.isEmpty else { return }
        for account in accounts {
            guard let home = account.launchHome else { continue }
            let restored = accountLabelRestoreOnDiscovery(
                archive: accountLabelArchive, providerId: account.providerID, home: home,
                current: accountLabels[account.id])
            if restored.archive != accountLabelArchive { accountLabelArchive = restored.archive }
            if let label = restored.label { accountLabels[account.id] = label }
        }
    }

    /// The effective display label for an account (override or the provider default).
    func displayLabel(accountID: String, fallback: String) -> String {
        let override = accountLabels[accountID]?.trimmingCharacters(in: .whitespaces)
        return (override?.isEmpty == false) ? override! : fallback
    }
}
