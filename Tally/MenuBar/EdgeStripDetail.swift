import AppKit
import SwiftUI

/// The badge and its shortcut use the same roster, even while the board is closed.
@MainActor
enum EdgeConversations {
    typealias Row = SessionRosterStore.SessionRow

    static func waitingRows(in rows: [Row]) -> [Row] {
        rows.filter { $0.isReporting && $0.state == .blocked }
    }

    static func countLabel(waiting: Int, total: Int) -> String {
        guard total > 0 else { return L("No supervised sessions are running") }
        return String(format: L("%1$lld of %2$lld waiting"), waiting, total)
    }

    static func summary(waiting: [Row], total: Int) -> String {
        guard let first = waiting.first else {
            return total == 0 ? L("No supervised sessions are running")
                : String(localized: "\(total) windows", bundle: AppLocale.bundle)
        }
        if waiting.count == 1 {
            let provider = first.providerID.map { ProviderCatalog.displayName(for: $0) }
            let name = first.title.isEmpty ? "#\(first.id)" : first.title
            return [name, provider].compactMap { $0 }.joined(separator: " · ")
        }
        let groups = Dictionary(grouping: waiting) { row in
            row.providerID.map { ProviderCatalog.displayName(for: $0) } ?? L("AI conversations")
        }
        return groups.keys.sorted().map { "\($0) ×\(groups[$0]?.count ?? 0)" }.joined(separator: " · ")
    }
}

extension PopoverRootView {
    @ViewBuilder
    func detailHighlight(_ id: String) -> some View {
        if tabState.detailAccount == id {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.72), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }

    /// Closing a temporarily exposed group just drops the exception, preserving the saved fold.
    func toggleGroup(_ provider: String) {
        if tabState.detailProvider == provider {
            tabState.detailProvider = nil
            tabState.detailAccount = nil
            if settings.collapsedProviders.contains(provider) { return }
        }
        settings.toggleCollapsed(provider)
    }
}

extension FfiPickerProject {
    var ids: [String] { cells.keys.sorted().flatMap { cells[$0] ?? [] } }
    func expandedIDs(_ expanded: String?) -> [String] {
        cells.first(where: { key + ":" + $0.key == expanded })?.value ?? []
    }
}

@MainActor @Observable
final class ConversationPicker {
    typealias Row = EdgeConversations.Row
    enum Filter { case all, waiting, working }
    var provider: String? { didSet { refilter() } }
    var searchOpen = false
    var query = "" { didSet { refilter() } }
    var filter = Filter.all { didSet { refilter() } }
    var selected: String?
    var expanded: String?
    var holding = true
    private(set) var board = sessionProjectPicker(sessions: [])
    private(set) var byID: [String: Row] = [:]
    let dismiss: () -> Void

    init(rows: [Row], dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        refresh(rows, keepSeats: false)
    }

    static var sources: [Row] {
        var rows = SessionRosterStore.shared.rows
        #if DEBUG
        if DemoUsage.isActive, WindowSnapshot.directory != nil,
           let mode = UserDefaults.standard.string(forKey: "TallyEdgeStripCapture"),
           mode.hasSuffix("-columns") || mode.hasSuffix("-overflow") {
            let extras = mode.hasSuffix("-overflow") ? ["alpha", "beta", "delta", "gamma", "omega"] : ["alpha"]
            for id in extras {
                rows.append(Row(id: "preview-" + id, record: nil, cwd: "/Users/you/workspace/atlas", account: id + ":demo"))
            }
            if mode.hasSuffix("-overflow") {
                rows.append(Row(id: "preview-second", record: nil, cwd: "/Users/you/workspace/atlas", account: "omega:second"))
            }
        }
        #endif
        return rows
    }
    var width: CGFloat { EdgeDockLayout.pickerWidth(columns: board.columns.count) }
    static let columnWidth = EdgeDockLayout.providerWidth
    static let rowHeight: CGFloat = 38
    static let rowStart: CGFloat = 78
    var height: CGFloat {
        let visibleRows = query.isEmpty ? Int(board.projects) : board.rows.count
        let details = board.rows.reduce(0) { result, group in
            result + group.expandedIDs(expanded).count
        }
        let content = Self.rowHeight * CGFloat(max(1, visibleRows)) + 48 * CGFloat(details)
        return Self.rowStart + 12 + min(10 * Self.rowHeight, content)
    }

    func endSearch() {
        query = ""
        searchOpen = false
    }

    func submit() {
        let rows = matches
        if let row = rows.first(where: { $0.id == selected }) ?? rows.first { choose(row) }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]) == .command,
           event.charactersIgnoringModifiers == "f" {
            searchOpen = true
            return true
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if searchOpen {
            if event.keyCode == 53 { endSearch(); return true }
        } else if event.keyCode == 36 || event.keyCode == 76 {
            submit()
            return true
        } else if let text = event.characters, text.first?.isLetter == true || text.first?.isNumber == true {
            searchOpen = true
            query = text
            return true
        }
        return false
    }

    static func subtitle(_ row: Row) -> String {
        let provider = row.providerID.map { ProviderCatalog.displayName(for: $0) }
        let account = row.accountName { id in
            guard let item = UsageStore.shared.orderedAccounts.first(where: { $0.id == id }) else { return nil }
            return SettingsStore.shared.displayLabel(accountID: id, fallback: item.accountLabel)
        }
        let named = provider.map { account?.hasPrefix($0 + " ") == true || account == $0 } ?? false
        return [named ? nil : provider, account, row.model].compactMap { $0 }.joined(separator: " · ")
    }

    private func refilter() {
        selected = nil
        expanded = nil
        refresh(Self.sources, keepSeats: false)
    }

    func refresh(_ rows: [Row], keepSeats: Bool) {
        let terms = query.split(whereSeparator: \.isWhitespace)
        let input = rows.map { row -> FfiPickerSession in
            let state: FfiPanelState = switch row.state {
            case .blocked: .waiting
            case .working: .running
            case .idle: .idle
            case .sleeping: .sleeping
            case .unknown: .unknown
            }
            var included = switch filter {
            case .all: true
            case .waiting: state == .waiting
            case .working: state == .running
            }
            if let provider, (row.providerID ?? "") != provider { included = false }
            if included && !terms.isEmpty {
                let text = [row.title, Self.subtitle(row), row.directory ?? "", row.id].joined(separator: " ")
                included = terms.allSatisfy { text.localizedStandardContains(String($0)) }
            }
            return FfiPickerSession(id: row.id, directory: row.directory, provider: row.providerID, state: state,
                                    sinceMs: row.since.map { Int64($0.timeIntervalSince1970 * 1000) },
                                    activityMs: row.lastActivity.map { Int64($0.timeIntervalSince1970 * 1000) },
                                    included: included)
        }
        var next = sessionProjectPicker(sessions: input)
        // Keep click targets still while pointing at the table. Status and counts stay live.
        if keepSeats {
            let rank = Dictionary(uniqueKeysWithValues: board.rows.enumerated().map { ($1.key, $0) })
            next.rows.sort { rank[$0.key, default: .max] < rank[$1.key, default: .max] }
            if expanded != nil {
                let order = Dictionary(uniqueKeysWithValues: board.rows.flatMap(\.ids).enumerated().map { ($1, $0) })
                for i in next.rows.indices {
                    next.rows[i].cells = next.rows[i].cells.mapValues { ids in
                        ids.sorted { order[$0, default: .max] < order[$1, default: .max] }
                    }
                }
            }
        }
        byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        board = next
        if let selected, !next.rows.contains(where: { $0.ids.contains(selected) }) { self.selected = nil }
        if let expanded, !next.rows.contains(where: { $0.expandedIDs(expanded).count > 1 }) { self.expanded = nil }
        if let provider, !board.columns.contains(where: { $0.id == provider }) { self.provider = nil }
    }

    var matches: [Row] {
        board.rows.flatMap { group in board.columns.flatMap { group.cells[$0.id] ?? [] } }.compactMap { byID[$0] }
    }

    func move(_ delta: Int) {
        let rows = matches
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selected } ?? (delta > 0 ? -1 : rows.count)
        let id = rows[min(rows.count - 1, max(0, current + delta))].id
        if let group = board.rows.first(where: { $0.ids.contains(id) }) {
            let provider = byID[id]?.providerID ?? ""
            if (group.cells[provider]?.count ?? 0) > 1 { expanded = group.key + ":" + provider }
        }
        selected = id
    }

    func choose(_ row: Row) {
        guard !DemoUsage.isActive, let live = SessionRosterStore.shared.rows.first(where: { $0.id == row.id }),
              live.childPid == row.childPid, live.directory == row.directory,
              live.providerID == row.providerID else { NSSound.beep(); return }
        dismiss()
        if WindowSnapshot.directory == nil { SessionTableCell.focusSession(live) }
    }
}
