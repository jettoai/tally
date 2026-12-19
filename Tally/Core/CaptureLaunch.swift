import Foundation

/// The launch flags that exist so something can be LOOKED AT, and the one policy they share: a
/// launch carrying any of them never pulls the app to the front by itself.
///
/// The policy started life inside the login-item state preview, which was the flag that needed it
/// first, and that was the mistake: every other capture flag has exactly the same requirement and
/// none of them were covered, so a launch asking for a panel snapshot still got yanked forward by
/// a window restore. What is scoped to one flag here is nothing; the family is the unit.
///
/// Membership is decided by PURPOSE, one question per flag: does this exist so something can be
/// observed without taking the observer's desktop away? The ones that answer no are in
/// `interactiveKeys`, and they exist to be DRIVEN by hand instead. Driving something means being in
/// front of it, so they are not in the family. It costs nothing either way, since a plain `open`
/// activates the app regardless, but the family means something only while it is defined by purpose
/// rather than by convenience.
///
/// The `modifierKeys` are absent for a different reason: they are modifiers, inert without the flag
/// they qualify, and that flag is in the list. A launch carrying one of them alone is showing
/// nothing and has nothing to protect.
///
/// The asymmetry worth knowing when adding a flag: including one that did not need it changes
/// nothing observable, because a foreground launch is activated by macOS anyway and this only
/// suppresses the app's own second activation. LEAVING ONE OUT is the direction that breaks, and
/// it breaks silently, in the background, where nobody is watching. When unsure, include it.
enum CaptureLaunch {
    /// The login-item row's own state preview. Named because two other rules ask about it
    /// specifically (LoginItemPreview), and a second spelling of the key would put them on a
    /// different flag from this list.
    static let loginItemPreview = "TallyLoginItemPreview"

    /// The Settings window held open for a capture. Named for the same reason, and spelled HERE
    /// rather than beside the code that reads it (`SettingsCaptureLaunch`): that code reaches
    /// SwiftUI, and the classification below must stay compilable on its own, which is what lets the
    /// completeness check compile this file without the app.
    static let settingsCapture = "TallySettingsCapture"

    /// The first-run welcome window held on one screen (`WelcomeWindowController`), and the flag
    /// that opens it again on a Mac that has already seen it. Spelled here for the reason
    /// `settingsCapture` is: the window controller reads them, and this file must compile alone.
    static let welcomePreview = "TallyWelcomePreview"
    static let welcomeForce = "TallyWelcomeForce"
    /// Dev only: press the first page's install button once by itself, and write the flow's stage
    /// changes to a file (`WelcomeTrace`). For a run on a clean Mac nobody can click; neither flag is
    /// a capture, so both are interactive: the launch has to do real work.
    static let welcomeAutoInstall = "TallyWelcomeAutoInstall"
    static let welcomeTrace = "TallyWelcomeTrace"

    /// The panel's one-time nudge (`PanelHintsSection`) and the small "Add the tally command"
    /// window (`TallyCommandWindowController`), each held for a look. Spelled here for the same
    /// reason: the views read them, and this file must compile alone.
    static let panelHintPreview = "TallyPanelHintPreview"
    static let commandPreview = "TallyCommandPreview"
    /// A private build's own surface held on one named screen (Dev or demo); the public build reads nothing.
    static let overlayPreview = "TallyOverlayPreview"

    /// Every flag whose launch is here to be observed. Grouped by what they put on screen.
    static let backgroundKeys: [String] = [
        // Fixtures and chrome the whole app is captured through.
        "TallyDemoData",        // fixture accounts, the README and marketing shots
        "TallyAppearance",      // pins this instance light or dark for a capture
        "TallyCardStyle",       // which glass variant, judged on screen rather than in a diff
        "TallyUsageLayout",     // which usage-tab layout to preview (ledger or tray), judged on screen
        // Surfaces held open so they can be photographed without synthesized input.
        "TallyPanelCapture",    // the pinned usage panel
        "TallyEdgeStripCapture", // the edge strip with one card held open: rest, claude, codex or pool
        "TallyPinnedDropProbe", // the pinned panel dropped at a point, then left alone for an outside sampler (Dev or demo)
        "TallyStatusMenuCapture",  // the status item's secondary-click menu
        "TallyStripMenuCapture",  // the pinned strips' secondary-click menu (B-4640)
        "TallyPopoverCapture",  // the menu bar popover
        "TallyTab",             // which of that surface's pages it opens on (SurfaceTabLaunch)
        // The Settings window, and which pane it opens on: one flag rather than two, because the
        // pane is the value it carries (SettingsCaptureLaunch).
        settingsCapture,
        "TallyTooltipPreview",  // one callout, which otherwise needs a real hover
        "TallyEmptyStatePreview",
        welcomePreview,         // the welcome window on one named screen, fixtures only (Dev or demo)
        panelHintPreview,       // the panel's tally-command invite, or nothing (`off`), held (Dev or demo)
        commandPreview,         // the "Add the tally command" window on one named screen (Dev or demo)
        overlayPreview,         // a private build's own surface on one named screen (Dev or demo)
        "TallyTokenGraphPreview",
        "TallyUpdateChip",      // the header's update nudge, with no live feed
        "TallyPickPreview",     // the pick panel, with no MCP client or request on disk
        "TallyMoveToApplicationsPreview",  // the move-to-Applications window a disk image copy shows
        // Every motion the board's live figures could use, side by side on one clock: which one a
        // quarter-second change should have is a question nobody can answer from a diff
        // (`MotionDemoWindow`).
        "TallyMotionDemo",
        // Settings held open while every pane switch is timed, then quits (SettingsTabBench).
        "TallySettingsTabBench",
        loginItemPreview,
        // Artefacts written to disk rather than shown.
        "TallyStripSnapshot",   // the menu bar strip as a standalone PNG
        "TallyWindowSnapshot",  // and whatever windows the flags above opened, then quit
        // Alerts posted to be looked at. A banner needs no focus, so taking it is pure cost.
        "TallyDryNotifyTest",
        "TallyResetHintTest",
        "TallyResetHintExpiryTest",
        "TallyLoginExpiryTest",
        "TallyUpdateLagTest",
        "TallyClearanceIdleTest",
        // The host-pressure alarm, which is a banner like the three above it and reaches it the
        // same way: the flag reports a CPU share of 97% to the watch, and three samples later the
        // machine is in alarm (`HostHealthMonitor.testCPU`). A background launch for the family's
        // own reason - a banner needs no focus, so taking one is pure cost.
        "TallyHostHealthTest",
        // The CPU alarm, a banner like the host one: the flag reports the machine as 97% busy and
        // thirty seconds later it is in alarm (`CPUAlertMonitor.testBusy`).
        "TallyCPUAlertTest",
        // The sustained-load alert command, run once with a made-up raise by a Dev build
        // (`HostHealthMonitor.init`). Nothing on screen.
        "TallyHostAlertCommandTest",
        // The error reporting probe: one message sent to Sentry, nothing on screen, so taking the
        // foreground is pure cost (`ErrorReporting.testEventFlag`).
        "TallySentryTestEvent",
    ]

    /// Flags that qualify another flag and show nothing on their own. Inert alone, and the flag
    /// each of them qualifies is in `backgroundKeys`, so a launch carrying one is answered by its
    /// parent.
    static let modifierKeys = ["TallyUpdateChipReady", "TallyUpdateChipBusy", "TallyTokenGraphHover",
                               // Debug builds only: drops the DEV tag from the panel header so a shot shows the
                               // width the panel has without it (PopoverHeaderView).
                               "TallyHideDevTag",
                               // Login incident fixtures only qualify TallyDemoData in a dev build.
                               "TallyLoginHealthPreview",
                               // Qualifies the preview above: its session marks start retired (B-4530).
                               "TallyLoginHealthPreviewRenewed",
                               // Qualifies TallyDemoData: two fixtures read as failed first polls.
                               "TallyDemoHardError",
                               // Qualifies TallyDemoData: Claude 4 held over past its 5h reset.
                               "TallyDemoPastReset",
                               // Qualifies TallyDemoData: one session card away from its pin (B-1540).
                               "TallyDemoPinAway",
                               // Qualifies TallyDemoData: Claude 3 signed into Claude 2's login (#6).
                               "TallyDemoSharedLogin",
                               // Qualifies TallyDemoData: one fixture shows a login renewal running.
                               "TallyDemoRenewingLogin",
                               // Qualifies TallyDemoData: Settings shows an add in flight (Debug).
                               "TallyDemoAddAccount",
                               // Qualifies TallyDemoData: Settings' Accounts pane opens with the
                               // add-account sheet up, on the phase TallyDemoAddAccount set (Debug).
                               "TallyDemoAddAccountSheet",
                               // Qualifies TallyDemoData: Settings' fallback command and its note as
                               // a Mac whose Terminal cannot find the CLI sees them (B-3745, Debug).
                               "TallyDemoCLIOffPath",
                               // Qualifies TallyDemoData: one Settings row opens renaming (Debug).
                               "TallyDemoRenaming",
                               // Qualifies TallyDemoData: one Settings row's actions menu opens (Debug).
                               "TallyDemoMenuOpen",
                               // Qualifies TallyDemoData: one Settings row stops sharing (Debug).
                               "TallyDemoStopSharing",
                               // Qualifies TallyDemoData: the fixture fleet padded to N accounts (Debug).
                               "TallyDemoAccounts",
                               // Qualifies TallyDemoData: headings draw this Mac's real launch chip (Debug).
                               "TallyDemoLaunchChip",
                               // Qualifies TallyDemoData: Codex shows the plan-weighted pair, or with
                               // `unpublished` Pro 200 beside a plan with no published multiple (B-4685, Debug).
                               "TallyDemoCodexPair",
                               // Qualifies TallyDemoData: the Claude fixtures' model windows (Debug).
                               "TallyDemoModelWindows",
                               // Qualifies TallyDemoData: no Claude fixture has a 5-hour window (Debug).
                               "TallyDemoNoSessionWindow",
                               // Qualifies TallyDemoData: the n-th fixture account wears the manual pin,
                               // and the n-th row draws as hovered, for a capture (B-4334, Debug).
                               "TallyDemoPinnedAccount",
                               "TallyDemoHoverAccount",
                               // Qualifies TallyDemoData: fixtures kept per provider (Debug).
                               "TallyDemoAccountLimit",
                               // Qualifies TallyDemoData: only the named providers' fixtures (Debug).
                               "TallyDemoProviders",
                               // Qualifies TallyDemoData: the launch model the gauge focuses (Debug).
                               "TallyDemoLaunchModel",
                               // Qualifies TallyDemoData: the fixture burn rates multiplied (Debug).
                               "TallyDemoBurnScale",
                               // Qualifies TallyDemoData: YES makes one session wait on you, NO makes
                               // none, for the dot after the menu bar rings (B-2045, Debug).
                               "TallyDemoWaiting",
                               // Qualifies TallyDemoData: the menu bar rings in four fixed states
                               // (plenty, under 20%, stale, unreadable) for a capture (B-2045, Debug).
                               "TallyDemoRingStates",
                               // Qualifies TallyDemoData: four Claude fixtures whose weekly windows have
                               // 72, 35, 12 and 0% left, one per meter state (B-2045, B-4059, Debug).
                               "TallyDemoColorLevels",
                               // Qualifies TallyStripSnapshot (demo or Dev): pins the status button to
                               // light or dark and captures the button itself (B-2045, Debug).
                               "TallyMenuBarAppearance",
                               // The pick panel with a row already circled, which is the state its
                               // apply bar exists for and the one state of it no fixture can reach:
                               // the circle rests on the row the session is already on, so a panel
                               // that has never been touched has nothing pending by construction
                               // (`pickColumnSelection`). Reaching it otherwise means synthesized
                               // clicks on somebody's desktop.
                               "TallyPickPending",
                               // Which motion the live figures use (`CardMotion.chosen`). It shows
                               // nothing on its own - a board has to be up for there to be a figure
                               // - and it qualifies whatever surface the launch is opening, the
                               // samples window included.
                               "TallyMotion",
                               // Qualifies TallyUpdateChip's busy preview: runs the real stall timer
                               // against it (`UpdaterController.previewStall`). Alone it only
                               // shortens the stall threshold of a real update, which shows nothing
                               // until an update actually hangs.
                               "TallyUpdateStallSeconds",
                               // Qualify TallyCodexUpdateCLI (Debug): the background update's
                               // pause between runs, the `--codex` it passes, and one environment
                               // pair for the helper. Without the stand-in the schedule never starts.
                               "TallyCodexUpdateEvery", "TallyCodexUpdateCodex", "TallyCodexUpdateEnv",
                               // Qualify TallySettingsCapture (Debug, Dev build or demo data), the same
                               // way TallyChipPhase does: the Integrations header's states, its Remove
                               // all question held open, and one button's hover callout held open.
                               "TallyDemoIntegrations", "TallyIntegrationsConfirm", "TallyIntegrationsTip",
                               // Qualifies TallySettingsCapture the same way (Debug, Dev build or demo
                               // data): the command line tool's failure banners, no prompt (B-3748).
                               "TallyCLIInstallPreview",
                               // Qualifies TallySettingsCapture the same way: the Command line tool row
                               // reads not installed and says a password window is coming (B-4195).
                               "TallyCLINeedsAdmin",
                               // Qualifies TallySettingsCapture the same way: the two rows Install all
                               // leaves out show their "Not part of Install all" line (B-4196).
                               "TallyShowNotInInstallAll",
                               // Qualifies TallySettingsCapture the same way: the Codex and Claude rows
                               // say Install all skips them on a Mac with no such account (B-4196).
                               "TallyShowNoAccountNote",
                               // Qualifies TallySettingsCapture the same way: the Codex no-homes banner or
                               // the Harness row's "Account homes changed." line (B-4764).
                               "TallyIntegrationsErrorPreview",
                               // Qualifies TallySettingsCapture and TallyPanelCapture (Dev build): the
                               // Codex model caption and chip read this copy of Codex's model list (B-6022).
                               "TallyCodexCatalogPath",
                               // Qualifies TallyPanelCapture the same way: the session board shows the
                               // "Ghostty is not installed" line (B-4194).
                               "TallyGhosttyMissingPreview",
                               // Qualifies TallyPanelCapture (Dev or demo data): the surface's view-options
                               // card is up when the launch opens, so it can be photographed without a click (B-4639).
                               "TallyViewOptionsOpen",
                               // Qualifies TallyPanelCapture (Dev or demo data): the pinned strips draw with the
                               // pointer over them, so the close button shows without a real hover (B-4640).
                               "TallyPinnedHoverCapture",
                               // Qualifies TallyPanelCapture (Dev or demo data): the owner-copy notice is up
                               // on a Mac that has already answered it; the answer is not saved (B-5936).
                               "TallyOwnerCopyNoticePreview",
                               // Dev or demo data: opens the redeem confirmation on one surface and
                               // reports what AppKit made of it (ConfirmProbe).
                               "TallyConfirmProbe",
                               // Qualifies the same: every cell of the pinned strips draws lit, so the
                               // highlight boxes can be measured without a real hover (B-5341).
                               "TallyPinnedCellHoverCapture",
                               // Qualify TallyMoveToApplicationsPreview (Debug, Dev build or demo data):
                               // where it copies to, a forced failure screen, and pressing Move by itself
                               // so the copy and relaunch run unattended.
                               "TallyMoveToApplicationsDest", "TallyMoveToApplicationsFail",
                               "TallyMoveToApplicationsAutoMove",
                               // Qualifies the welcome window (Dev build or demo data): opens it on a
                               // Mac that has already seen it, with real detection, no fixtures.
                               welcomeForce,
                               // Qualifies TallyWindowSnapshot (Dev build or demo data): photographs
                               // each window at the size it really has, not grown to its whole page.
                               "TallyWindowSnapshotNoGrow",
                               // Qualifies TallyWindowSnapshot (Dev build or demo data): a run of
                               // frames of the first window for that many seconds, for a clip.
                               "TallyWindowBurst"]

    /// The override that hands the pick claim back to a build that has stood down
    /// (`pickMayBeClaimed`). Named for the same reason `loginItemPreview` is: the panel's gate asks
    /// about this flag specifically, and a second spelling of the key would gate on a different flag
    /// from the one classified here.
    static let pickClaimOverride = "TallyPickClaim"

    /// HOW LONG THAT OVERRIDE LASTS, counted from the launch that carried it.
    ///
    /// THE INCIDENT (2026-08-10, twice in one day): a dev instance started to test one thing and
    /// then left running answered a real `/tally-account`, both times because nobody closes a
    /// window they have stopped thinking about. An override with no end is a stand-down that lasts
    /// exactly as long as somebody's attention does. Thirty minutes outlasts a session of driving
    /// the picker by hand and expires well inside an afternoon: too short costs a developer one
    /// relaunch of a build they are sitting in front of, too long costs somebody else's
    /// conversation, silently. Asked as arithmetic when a request knocks (`pickMayBeClaimed`)
    /// rather than by a timer that switches the flag off, so nothing has to fire and nothing has
    /// to be cancelled, and a build that slept for an hour is answered like one that was busy.
    static let pickClaimOverrideLifetime: TimeInterval = 30 * 60

    /// Flags that exist so something can be DRIVEN by hand rather than looked at, which is the other
    /// answer to the family's one question. Driving something means being in front of it, so these
    /// are not the family, and that is a statement about purpose rather than about cost (a plain
    /// `open` activates either way).
    ///
    /// Three of them point a chain at a stand-in binary: probe, verdict, chip, click, renewal, and
    /// the morning message the early-start schedule sends. The fourth hands a stood-down build back
    /// a capability instead of substituting anything, and it is here on the same test: a developer
    /// answering the pick panel to see what a real request does is working the app, not observing
    /// it.
    ///
    /// The stand-ins are also the one bucket that can UNLOCK behaviour rather than just redirect it:
    /// early start refuses to run at all on a build nobody installed unless its stand-in is set
    /// (`EarlyStartStore.mayRun`), because the thing it would otherwise spend is a real
    /// subscription's window.
    ///
    /// The first two were missed by a scan for `forKey:`, because both reach the defaults through a
    /// named constant instead. That is why the completeness check now scans for the LITERALS rather
    /// than for any particular way of looking one up.
    ///
    /// `TallyPingURL` is a stand-in of the same kind: it points the anonymous usage ping at a local
    /// server (`UsagePing.urlOverrideKey`, tests/usageping), and a Debug build sends nothing without it.
    /// `TallyCodexUpdateCLI` is another: it points the background Codex update at a scratch `tally`
    /// (CodexUpdateSchedule.swift), and a build nobody installed runs no schedule without it.
    /// `TallyClaudeUsageCLI` points the Claude usage read at a scratch `claude` (Debug only).
    /// `TallySessionWaitSpool` points the session-wait spool at a scratch file (`SessionWaitNotifier`,
    /// Debug only), the same way `TallyPingURL` points the ping at a local server.
    static let interactiveKeys = ["TallyRenewLoginCLI", "TallyLoginStatusCLI", "TallyEarlyStartCLI",
                                  pickClaimOverride, "TallyRenewLoginTest", "TallyPingURL",
                                  "TallyCodexUpdateCLI", "TallyClaudeUsageCLI", "TallySessionWaitSpool",
                                  welcomeAutoInstall, welcomeTrace]

    /// Every launch flag this app has, in exactly one bucket each. The completeness check compares
    /// this against the flags actually spelled in the source, so a new one cannot be added without
    /// somebody deciding which bucket it is in.
    static var allFlagKeys: [String] { backgroundKeys + modifierKeys + interactiveKeys }

    /// Whether a launch carrying exactly these flags may pull the app forward on its own.
    ///
    /// One answer for the whole launch, asked by every startup path that shows a window without
    /// anybody having clicked anything. Phrased over the set rather than over any single flag so
    /// that a launch combining several (a demo panel capture in dark mode is three) is answered
    /// once, the same way.
    static func mayTakeForeground(activeKeys: Set<String>) -> Bool {
        activeKeys.isDisjoint(with: backgroundKeys)
    }

    /// Whether a surface being raised right now may take the foreground.
    ///
    /// `prompted` = somebody asked for it just now and is waiting on it: a click, or a command they
    /// typed that will not finish until they answer. Those always come forward, whatever the launch
    /// was for, because being in front of the person who asked IS the surface working. Everything
    /// unprompted asks the family instead.
    ///
    /// The two go through one function so that "which of these is this?" is a decision with a name
    /// rather than a default argument somebody remembers to override. The pick panel has one of
    /// each: the picker a CLI is blocked on, and the same panel raised by a launch flag for a look.
    static func mayTakeForeground(prompted: Bool, activeKeys: Set<String>) -> Bool {
        prompted || mayTakeForeground(activeKeys: activeKeys)
    }

    /// This launch's answer for anything unprompted.
    static var launchMayTakeForeground: Bool { mayTakeForeground(activeKeys: activeKeys()) }

    /// Whether a launch carrying exactly these flags may write the user's own WINDOW STATE: which
    /// windows were open, for the next launch to restore.
    ///
    /// The same family question with a second consequence, and it is spelled separately because the
    /// two callers mean different things by the answer - one is about this launch's frontmost app,
    /// the other about what the NEXT launch will do - and a divergence between them has to be
    /// visible rather than silent.
    ///
    /// A LAUNCH THAT EXISTS TO BE LOOKED AT MAY NOT LEAVE A WINDOW BEHIND. The flags here are how a
    /// screenshot is taken, and taking one must not change the app the user goes back to: a capture
    /// that opened a window and recorded it as open makes the next ordinary launch put that window
    /// up uninvited. `-TallyPanelCapture` has always said this in its own words (it deliberately does
    /// not go through `setPinned`, which would write the pin into the shared defaults); this is that
    /// same rule for the window that has an ordinary restore flag rather than a pin. It is not
    /// hypothetical for a RELEASE bundle either: the demo-data flag opens this family on any build,
    /// so the domain being written is the real app's (codex review of 3d70880).
    static func mayRecordWindowState(activeKeys: Set<String>) -> Bool {
        mayTakeForeground(activeKeys: activeKeys)
    }

    /// This launch's answer about the user's window state.
    static var launchMayRecordWindowState: Bool { mayRecordWindowState(activeKeys: activeKeys()) }

    /// Which of the family this launch carries.
    static func activeKeys(in defaults: UserDefaults = .standard) -> Set<String> {
        Set(backgroundKeys.filter { carries($0, in: defaults) })
    }

    /// Whether this launch carries one named flag, in whatever shape its value arrived (`isActive`).
    /// For the flags asked about one at a time rather than as a set: the family is answered over the
    /// whole launch, an override is answered about itself.
    static func carries(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        isActive(rawValue: defaults.object(forKey: key))
    }

    /// Whether a flag was carried, from whatever the defaults hold for it.
    ///
    /// Presence is the switch, because the family has no single value shape: `-TallyPanelCapture
    /// YES` is a boolean, `-TallyTooltipPreview fleet` names a target, `-TallyUpdateChip 0.15.0`
    /// carries a version, `-TallyStripSnapshot <path>` carries a path. What they share is being
    /// there. An explicit falsy value is still honoured, so a flag can be switched off in a saved
    /// command without deleting it, which is how these commands are actually edited.
    static func isActive(rawValue: Any?) -> Bool {
        switch rawValue {
        case let text as String: return !falsy.contains(text.lowercased())
        case let number as NSNumber: return number.boolValue
        case nil: return false
        default: return true
        }
    }

    private static let falsy: Set<String> = ["", "no", "false", "0", "off"]
}
