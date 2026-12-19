import SwiftUI
import UserNotifications

// What a private build adds to the app. The public build adds nothing.
#if !TALLY_OVERLAY
enum OverlayApp {
    @MainActor static func edgeLoadRing(index: Int, count: Int) -> EdgeRing? { nil }
    @MainActor static func edgeLoadViewing(_ viewing: Bool) {}
    /// A detail section a private build hosts for one of its own rings, and its height; nil leaves the section to the strip.
    @MainActor static func edgeDetailHeight(for id: String) -> CGFloat? { nil }
    @MainActor static func edgeDetail(for id: String, dismiss: @escaping () -> Void) -> AnyView? { nil }
    @MainActor static func didFinishLaunching() {}
    @MainActor static func panelAppeared() {}
    @MainActor static func panelDisappeared() {}
    /// Notification categories a private build registers, and the handler for their buttons (true when
    /// the notification was one of its own). `userInfo` is the alert's string entries, so a button can
    /// act on the item its own alert named rather than on whichever alert came last.
    @MainActor static var notificationCategories: [UNNotificationCategory] { [] }
    nonisolated static func handleNotification(category: String, action: String, userInfo: [String: String]) -> Bool { false }
    /// A line a private build adds to the menu-bar item's hover; non-nil also puts a small mark
    /// beside the strip.
    @MainActor static var statusItemNote: String? { nil }
    /// The SF Symbol name of that mark; a private build can swap it when the note changes meaning.
    @MainActor static var statusItemNoteSymbol: String { "cup.and.saucer.fill" }
    /// Set by the status item; a private build calls it when its note changes.
    @MainActor static var statusItemChanged: (() -> Void)?
    /// What a private build says in place of the public GitHub download pointer when the build has
    /// no update feed; non-nil also drops the link beside the version. Nil keeps the public wording.
    @MainActor static var noUpdateNote: String? { nil }
    /// What a private build says in the first-run welcome window's opening sentence; nil keeps the public wording.
    @MainActor static var welcomeSubtitle: String? { nil }
}

extension PopoverRootView {
    /// A strip a private build shows under the advisor row.
    @ViewBuilder var overlayStrip: some View { EmptyView() }
    /// A block a private build shows under the Sessions page's cards.
    @ViewBuilder var overlayRemoteSessions: some View { EmptyView() }
}

extension SessionCardView {
    /// A mark a private build shows at the trailing end of a session card's headline.
    @ViewBuilder var overlaySessionBadge: some View { EmptyView() }
}

extension SettingsView {
    /// Rows a private build adds to the About pane, under the brand row. Each row brings its own
    /// trailing divider, so the public pane is unchanged. (The pane no longer draws it; retired
    /// together with the private build's check that names it.)
    @ViewBuilder var overlayAboutRows: some View { EmptyView() }
    /// The name of a sidebar pane a private build adds; nil leaves the pane out.
    var overlayPaneTitle: String? { nil }
    /// That pane's sidebar symbol (an SF Symbol name).
    var overlayPaneSymbol: String { "" }
    /// The line under that pane's page title; nil leaves the header with a title only.
    var overlayPaneSubtitle: String? { nil }
    /// That pane's groups: `SettingsSection`s, which the page lays out under the header.
    @ViewBuilder var overlayPaneRows: some View { EmptyView() }
}
#endif
