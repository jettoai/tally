import AppKit
import SwiftUI

/// ONE CELL OF THE SESSIONS TABLE: a project's Claude or Codex side. The lead state, the live count and the
/// order of the windows come from Rust (`session_panel_table`); this draws them and answers the click.
///
/// Waiting is the only state in red, bold and with a solid dot; the four others differ by shape alone,
/// so the table reads in greyscale. A click is the way to that window's terminal (one window) or a menu
/// of them (several); a hover says everything the old card said.
struct SessionTableCell: View {
    let cell: FfiPanelCell
    let store: UsageStore
    let settings: SettingsStore
    /// The rows of the scan this table was drawn from, by the window's whole key (`<pid>:<start>`).
    let sources: [String: SessionRosterStore.SessionRow]

    /// The widest of the state words in the language in use, so the account names start at one edge in every row.
    static func stateWidth() -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let words: [FfiCellState] = [.waiting, .running, .asleep, .idle, .unknown, .ended]
        return ceil(words.map { NSAttributedString(string: L(word($0)), attributes: [.font: font]).size().width }.max() ?? 40) + 2
    }
    let stateWidth: CGFloat

    var body: some View {
        switch cell.state {
        case .empty:
            Text(verbatim: "\u{2014}").font(.caption).foregroundStyle(.quaternary)
                .accessibilityHidden(true)
        case .ended:
            line.foregroundStyle(.tertiary)
        default:
            let windows = cell.windows
            if windows.count > 1 {
                // A native menu popped at the pointer: a SwiftUI `Menu` redraws its label as bare text.
                Button { popMenu(windows) } label: { line }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(spoken))
            } else {
                Button { windows.first.map(jump) } label: { line }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(spoken))
                    .accessibilityHint(Text(L("Click to bring its terminal to the front")))
            }
        }
    }

    private var line: some View {
        HStack(spacing: 4) {
            shape.frame(width: 8, alignment: .center)
            Text(L(Self.word(cell.state)))
                .font(.caption.weight(cell.state == .waiting ? .semibold : .regular))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: stateWidth, alignment: .leading)
            Text(accountText).font(.caption).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .lineLimit(1).truncationMode(.tail)
            if cell.count > 1 {
                Text(verbatim: "\u{00D7}\(cell.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(stateColour)
        .contentShape(Rectangle())
        .tallyTooltip(hover)
    }

    @ViewBuilder
    private var shape: some View {
        switch cell.state {
        case .waiting, .running:
            Circle().fill(stateColour).frame(width: SessionCardView.stateDotSize, height: SessionCardView.stateDotSize)
        case .asleep:
            Image(systemName: "moon.fill").font(.system(size: 9))
        case .idle:
            Circle().strokeBorder(Color.secondary, lineWidth: 1)
                .frame(width: SessionCardView.stateDotSize, height: SessionCardView.stateDotSize)
        case .unknown:
            Text(verbatim: "?").font(.caption.weight(.semibold))
        case .ended, .empty:
            EmptyView()
        }
    }

    private var stateColour: Color {
        switch cell.state {
        case .waiting: TallyColor.critical
        case .running: .primary
        case .asleep, .idle: .secondary
        default: Color.secondary.opacity(0.6)
        }
    }

    static func word(_ state: FfiCellState) -> String {
        switch state {
        case .waiting: "Needs you"
        case .running: "Running"
        case .asleep: "Asleep"
        case .idle: "Idle"
        case .unknown: "Unknown"
        case .ended: "Ended"
        case .empty: ""
        }
    }

    /// The account names the user gave, never the raw id (`SessionRow.accountName` says why).
    private func accountName(_ id: String?) -> String? {
        guard let id, let account = store.orderedAccounts.first(where: { $0.id == id }) else { return nil }
        return settings.displayLabel(accountID: id, fallback: account.accountLabel)
    }

    private var accountText: String {
        cell.accounts.compactMap { accountName($0) }.joined(separator: " \u{00B7} ")
    }

    private func row(_ window: FfiPanelWindow) -> SessionRosterStore.SessionRow? {
        sources[window.key]
    }

    private func menuTitle(_ window: FfiPanelWindow) -> String {
        [window.number ?? window.label, L(Self.word(sessionWindowShown(window: window))), accountName(window.account)]
            .compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    /// The windows of a many-window cell, lead state first (Rust's order), one item each.
    private func popMenu(_ windows: [FfiPanelWindow]) {
        let menu = NSMenu()
        for window in windows {
            let item = NSMenuItem(title: menuTitle(window), action: #selector(MenuJump.run), keyEquivalent: "")
            let target = MenuJump { jump(window) }
            item.target = target
            item.representedObject = target
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    /// WHAT A CLICK DOES. The foreground is taken in the press's own turn (`TerminalJump.prepare`),
    /// the jump runs detached, and a jump that reached the window's own surface marks its turn seen.
    private func jump(_ window: FfiPanelWindow) {
        guard let row = row(window) else { return }
        Self.focusSession(row)
    }

    @MainActor static func focusSession(_ row: SessionRosterStore.SessionRow) {
        let handover = TerminalJump.prepare()
        let seat = SessionSeenMark.capture(row)
        Task {
            let outcome = await TerminalJump.jumpOutcome(directory: row.directory, childPid: row.childPid, from: handover, allowMark: true)
            if outcome == .failed { TerminalJumpNotice.shared.jumpFailed() }
            SessionSeenMark.mark(after: outcome, seat)
        }
    }

    // MARK: hover and VoiceOver, one text

    private var hover: String { cell.windows.map(describe).joined(separator: "\n") }
    private var spoken: String { TallyTooltipContent.lines(hover.components(separatedBy: "\n")).spoken }

    /// One window, as the old card said it: which window and for how long, who serves it, what it
    /// waits for, what it has spent, how to wake it, and which supervisor build still watches it.
    private func describe(_ window: FfiPanelWindow) -> String {
        let row = row(window)
        let state = sessionWindowShown(window: window)
        var parts: [String] = []
        let since = window.since.flatMap { ISO8601DateFormatter().date(from: $0) }
        parts.append([window.number ?? window.label, L(Self.word(state)), since.map { Self.age($0) }]
            .compactMap { $0 }.joined(separator: " \u{00B7} "))
        if let row {
            let pin = row.pinScope.map { "\(sessionPinMark)\(L(sessionPinScopeWord($0)))" }
            let who = [pin, accountName(window.account), row.model, row.effort].compactMap { $0 }.filter { !$0.isEmpty }
            if !who.isEmpty { parts.append(who.joined(separator: " \u{00B7} ")) }
        }
        if state == .waiting, let reason = window.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            parts.append(reason)
        }
        if let row {
            let context = row.contextTokens.map { UsageFormat.compactCount(Int64($0)) + " " + L("context") }
            let background = row.backgroundPresent
                ? (row.backgroundCount.map { L("background") + " \($0)" } ?? L("background")) : nil
            let ago = row.lastActivity.map { Self.age($0) + " " + L("ago") }
            let stats = state == .asleep ? [context, LI("Press Enter to resume")] : [context, background, ago]
            let line = stats.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
            if !line.isEmpty { parts.append(line) }
            if let version = row.outdatedSupervisorVersion {
                parts.append("\u{21BB} " + String(format: L("Supervisor %@ is watching this session"), version))
                parts.append(row.providerID == "codex"
                    ? L("Restart this session to use the installed supervisor build.")
                    : L("It updates to the installed build at the next idle moment."))
            }
        }
        return parts.joined(separator: "\n")
    }

    /// How long this has been true: seconds under a minute, then minutes, then hours and minutes, then days.
    static func age(_ since: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        if seconds < 60 { return String(localized: "\(seconds)s", bundle: AppLocale.bundle) }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "\(minutes)m", bundle: AppLocale.bundle) }
        let hours = minutes / 60
        if hours < 24 { return String(localized: "\(hours)h \(minutes % 60)m", bundle: AppLocale.bundle) }
        return String(localized: "\(hours / 24)d", bundle: AppLocale.bundle)
    }
}

/// What an item of the cell's menu runs; the item keeps it alive through `representedObject`.
final class MenuJump: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}
