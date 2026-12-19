import SwiftUI

/// THE SESSIONS PAGE AS A TABLE: one row per project, Claude and Codex each a cell, and above them the
/// total and the load each account carries. Rust decides every figure and every row
/// (`session_panel_table`); this lays them out and draws what the rows say.
///
/// ONE CARD, NOT A CARD PER ROW. The page answers "which project's Claude or Codex is waiting for me",
/// which is a sweep down two columns, so the rows share one surface and the only red on it is a
/// waiting cell.
extension PopoverRootView {
    static let sessionRowHeight: CGFloat = 24
    /// The gutter between the trend groups of a load row (`SessionCardView.trendGap`).
    static let sessionCardGap: CGFloat = 8
    static let sessionColumnGap: CGFloat = 8
    static let sessionNameMinimum: CGFloat = 96

    /// The project column and the two provider columns, from the width the page is laid out in.
    var sessionColumnWidths: (name: CGFloat, cell: CGFloat) {
        let inner = scrollContentWidth - 2 * PanelGeometry.contentPadding - 2 * TallyMetrics.cardPaddingH
        let name = max(Self.sessionNameMinimum, inner * 0.22)
        return (name, max(60, (inner - name - 2 * Self.sessionColumnGap) / 2))
    }

    /// Each account's percent left per window, handed over as the usage page reads them: which one is
    /// the tightest is Rust's to say.
    var sessionQuotas: [FfiAccountQuota] {
        store.orderedAccounts.map {
            FfiAccountQuota(id: $0.id, provider: $0.providerID, remaining: $0.metrics.map(\.remainingPercent))
        }
    }

    func sessionsTable(_ roster: SessionRosterStore) -> some View {
        let model = roster.panelModel
        let sorted = settings.sessionBoardSortsByState
        let table = model.table(quotas: sessionQuotas, sortByState: sorted)
        return VStack(alignment: .leading, spacing: 6) {
            sessionsTotalLine(table, unplaced: model.unplaced, externals: model.externals)
            if let table, !table.accounts.isEmpty { sessionsAccountLines(table) }
            VStack(alignment: .leading, spacing: 0) {
                sessionsHeaderRow
                Divider().padding(.vertical, 3)
                if let table {
                    if model.nothingRunning {
                        sessionsEmptyState(L("No supervised sessions are running"))
                    } else {
                        sessionsRows(table, sources: model.sources, draggable: !sorted)
                        if model.unplaced > 0 {
                            // A window no account could place yet: counted and said, not hidden.
                            Text(String(localized: "\(model.unplaced) windows", bundle: AppLocale.bundle)
                                + " \u{00B7} " + L("not reporting"))
                                .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                        }
                    }
                } else {
                    sessionsSkeleton(rows: model.skeletonRows)
                }
            }
            .padding(.horizontal, TallyMetrics.cardPaddingH)
            .padding(.vertical, TallyMetrics.cardPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .tallyCard()
        }
    }

    // MARK: the two lines above the table

    private func sessionsTotalLine(_ table: FfiPanelTable?, unplaced: Int, externals: FfiPanelExternals) -> some View {
        HStack(spacing: 6) {
            Text(totalText(table, unplaced: unplaced, externals: externals)).font(.caption).foregroundStyle(.secondary)
                .tallyTooltip(L("Claude and Codex sessions outside Tally, including ones started by a command in a Tally window"))
            Spacer(minLength: 0)
            sessionsSortByStateToggle
            Button { SessionRosterStore.shared.refreshPanel() } label: {
                Image(systemName: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).accessibilityLabel(L("Rescan"))
        }
        .lineLimit(1)
    }

    /// The outside count only once the census has run: a zero before that would be a claim.
    private func totalText(_ table: FfiPanelTable?, unplaced: Int, externals: FfiPanelExternals) -> String {
        guard let table else { return "" }
        let windows = String(localized: "\(Int(table.windows) + unplaced) windows", bundle: AppLocale.bundle)
        guard case let .scanned(found) = externals else { return windows }
        return windows + " \u{00B7} " + String(localized: "\(found.count) outside", bundle: AppLocale.bundle)
    }

    private func sessionsAccountLines(_ table: FfiPanelTable) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(["claude", "codex"], id: \.self) { provider in
                let loads = table.accounts.filter { $0.provider == provider }
                if !loads.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: provider == "claude" ? "Claude" : "Codex")
                            .font(.caption2).foregroundStyle(.tertiary).frame(width: 40, alignment: .leading)
                        accountsLine(loads)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
            }
        }
    }

    /// One Text for a provider's accounts so that a line too long for the page loses its tail, not its colours.
    private func accountsLine(_ loads: [FfiAccountLoad]) -> Text {
        var line = Text(verbatim: "")
        for (index, load) in loads.enumerated() {
            line = line + Text(verbatim: index == 0 ? "" : "   ") + accountText(load)
        }
        return line
    }

    private func accountText(_ load: FfiAccountLoad) -> Text {
        let name = load.id.flatMap { id in
            store.orderedAccounts.first { $0.id == id }.map { settings.displayLabel(accountID: id, fallback: $0.accountLabel) }
        } ?? L("Unknown account")
        let windows = String(localized: "\(Int(load.windows)) windows", bundle: AppLocale.bundle)
        let left = load.remaining.map { String(localized: "\(Int($0.rounded()))% left", bundle: AppLocale.bundle) } ?? L("? left")
        return Text(verbatim: "\(name) \u{00B7} \(windows) \u{00B7} ").foregroundColor(.secondary)
            + Text(verbatim: left).foregroundColor(Self.tone(load.tone))
    }

    /// The usage page's own thresholds, decided in Rust (`quota_tone`) and only named here.
    static func tone(_ tone: FfiQuotaTone) -> Color {
        switch tone {
        case .red: TallyColor.critical
        case .orange: TallyColor.warning
        case .green: TallyColor.normal
        case .gray: .secondary
        }
    }

    // MARK: header, rows, states

    private var sessionsHeaderRow: some View {
        let widths = sessionColumnWidths
        return HStack(spacing: Self.sessionColumnGap) {
            Text(L("Project")).frame(width: widths.name, alignment: .leading)
            Text(verbatim: "Claude").frame(width: widths.cell, alignment: .leading)
            Text(verbatim: "Codex").frame(width: widths.cell, alignment: .leading)
        }
        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
    }

    private func sessionsRows(_ table: FfiPanelTable, sources: [String: SessionRosterStore.SessionRow], draggable: Bool) -> some View {
        let widths = sessionColumnWidths
        let stateWidth = SessionTableCell.stateWidth()
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(zip(Self.sessionRowIDs(table.rows), table.rows)), id: \.0) { item in
                let row = item.1
                let key = draggable ? row.directory.flatMap(SessionTableReorder.key) : nil
                HStack(spacing: Self.sessionColumnGap) {
                    HStack(spacing: 4) {
                        Text(row.name).font(.callout).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        if key != nil {
                            Image(systemName: "line.3.horizontal").font(.caption2).foregroundStyle(.tertiary)
                                .opacity(0.4).accessibilityLabel(L("Drag to reorder"))
                        }
                    }
                    .frame(width: widths.name, alignment: .leading)
                    SessionTableCell(cell: row.claude, store: store, settings: settings, sources: sources, stateWidth: stateWidth)
                        .frame(width: widths.cell, alignment: .leading)
                    SessionTableCell(cell: row.codex, store: store, settings: settings, sources: sources, stateWidth: stateWidth)
                        .frame(width: widths.cell, alignment: .leading)
                }
                .frame(height: Self.sessionRowHeight)
                .opacity(sessionLift?.key == key && key != nil ? 0.25 : 1)
                .cardFrame(id: key ?? "row-\(row.name)", in: Self.reorderSpace)
            }
        }
        .animation(reduceMotion ? nil : CardMotion.spring, value: table.rows.map(\.name))
        .highPriorityGesture(sessionsReorderGesture(table, enabled: draggable))
        .onChange(of: isSessionDragActive) { _, active in if !active { sessionLift = nil } }
        .onDisappear { sessionLift = nil }
    }

    /// A row's identity is its directory, so a reorder moves the row instead of swapping what it shows;
    /// a row with none is its name, and a repeat of either gets a counter.
    static func sessionRowIDs(_ rows: [FfiTableRow]) -> [String] {
        var seen: [String: Int] = [:]
        return rows.map { row in
            let base = row.directory ?? "name:\(row.name)"
            let n = seen[base, default: 0]
            seen[base] = n + 1
            return n == 0 ? base : "\(base)#\(n)"
        }
    }

    /// Grey bars in the table's own place (as many as the last table had) until a scan of this opening
    /// lands, so the page does not change shape when it does.
    private func sessionsSkeleton(rows: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.12))
                    .frame(height: 10).frame(maxWidth: .infinity)
                    .frame(height: Self.sessionRowHeight)
            }
        }
        .accessibilityHidden(true)
    }

    /// Nothing to list, said in one quiet line: an empty table is an ordinary answer to a tab somebody
    /// switched to on purpose.
    func sessionsEmptyState(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 28)
            .windowDragSurface()
    }

    /// SORT BY STATUS, EVERY TIME THE TABLE IS DRAWN. While it is on the rows go by their most urgent
    /// cell (decided in Rust) and cannot be dragged; off, the hand's own order is still there.
    var sessionsSortByStateToggle: some View {
        Toggle(isOn: Binding(get: { settings.sessionBoardSortsByState },
                             set: { on in
                                 settings.sessionBoardSortsByState = on
                                 if on { SessionRosterStore.shared.resortByState() }
                             })) {
            Text(L("Sort by status")).font(.caption)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .foregroundStyle(.secondary)
    }
}
