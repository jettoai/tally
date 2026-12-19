import SwiftUI

/// The hover card: a title line, one line per account, and the folded and runs-dry lines. One card
/// for every provider; its size and row height come from Rust's layout.
struct EdgeRowsCard: View {
    var ring: EdgeRing
    var pinned: Bool
    var onDetail: (String?) -> Void

    private var identity: Color { EdgePalette.identity(ring.providerID) }
    private var nameCap: CGFloat { ring.providerID == "pool" ? 72 : 60 }

    var body: some View {
        let card = ring.card
        ZStack(alignment: .topLeading) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(card.title).font(.system(size: 12, weight: .medium)).foregroundStyle(EdgePalette.primary)
                Text(ring.figure).font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(EdgePalette.primary)
                Text(card.subtitle).font(.system(size: 10)).foregroundStyle(EdgePalette.secondary)
            }
            .lineLimit(1).fixedSize()
            .offset(x: 15, y: 11)
            if pinned {
                Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(identity)
                    .frame(width: 20, height: 20)
                    .offset(x: card.layout.width - 21, y: 9)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(card.rows) { item in
                    row(item, height: card.layout.rowHeight)
                        .contentShape(Rectangle())
                        .onTapGesture { onDetail(item.id) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { onDetail(item.id) }
                }
                if let rest = card.rest { line(rest, EdgePalette.secondary, card.layout.rowHeight) }
                if let dry = card.runsDry { line(dry, EdgePalette.bad, card.layout.rowHeight) }
            }
            .offset(x: 15, y: 33)
        }
        .frame(width: card.layout.width, height: card.layout.bottom - card.layout.top, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { onDetail(nil) }
    }

    private func line(_ text: String, _ color: Color, _ height: CGFloat) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(color).lineLimit(1).fixedSize()
            .frame(height: height, alignment: .leading)
    }

    private func tint(_ level: FfiEdgeLevel?) -> Color? {
        switch level {
        case .critical: EdgePalette.bad
        case .warning: EdgePalette.warn
        default: nil
        }
    }

    private func row(_ row: EdgeRow, height: CGFloat) -> some View {
        let hot = tint(row.level)
        return HStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.name).font(.system(size: 10.5)).lineLimit(1).truncationMode(.tail)
                    .frame(width: ring.card.nameColumn.map { CGFloat($0) }, alignment: .leading)
                    .frame(maxWidth: ring.card.nameColumn == nil ? nameCap : nil, alignment: .leading)
                    .foregroundStyle(hot != nil || row.note != nil ? EdgePalette.primary : EdgePalette.secondary)
                    .help(row.name)
                if let tag = row.tag {
                    Text(tag).font(.system(size: 10)).foregroundStyle(tint(row.tagLevel) ?? EdgePalette.secondary).fixedSize()
                }
            }
            Spacer(minLength: 4)
            if let note = row.note {
                Text(note).font(.system(size: 10.5))
                    .foregroundStyle(ring.providerID == "pool" ? (hot ?? EdgePalette.secondary) : EdgePalette.bad)
                    .lineLimit(1).fixedSize()
            } else {
                bar(row, hot: hot).padding(.trailing, 4)
                Text(row.figure).font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(hot ?? EdgePalette.primary)
                    .frame(width: 30, alignment: .trailing)
            }
        }
        .frame(width: ring.card.layout.width - 15 - 11, height: height, alignment: .leading)
    }

    private func bar(_ row: EdgeRow, hot: Color?) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(EdgePalette.groove)
            if let value = row.bar {
                Capsule().fill(row.severity.color)
                    .frame(width: 56 * value / 100)
            }
        }
        .frame(width: 56, height: 3).offset(y: -0.5)
    }
}

/// Only the requested section is hosted in the strip. Its silhouette, dismissal
/// and positioning belong to the strip even when the account table scrolls.
struct EdgeUsageDetail: View {
    let ring: EdgeRing
    let selected: String?
    let dismiss: () -> Void
    @State private var tab = SurfaceTabState()

    static func height(for id: String) -> CGFloat {
        if let h = OverlayApp.edgeDetailHeight(for: id) { return h }
        let count = UsageStore.shared.orderedAccounts.filter { $0.providerID == id }.count
        return 69 + PanelStyle.colHeadHeight + PanelStyle.rowHeight * CGFloat(count)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let custom = OverlayApp.edgeDetail(for: ring.providerID, dismiss: dismiss) { custom } else { accounts }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onAppear {
                tab.detailAccount = selected
                if let selected { proxy.scrollTo("detail-account-\(selected)", anchor: .center) }
            }
        }
    }

    private var accounts: some View {
        let items = UsageStore.shared.orderedAccounts.filter { $0.providerID == ring.providerID }
        let facts = items.map { AccountFacts(usage: $0, settings: SettingsStore.shared) }
        let columns = MeterColumns.displayBlock(facts.filter { !$0.isHardError }.map(\.meterKeys)).count
        let cell = PanelStyle.meterCellWidth(columns: columns, rowWidth: 424 - 2 * PanelStyle.cardPadH)
        let block = PanelStyle.meterBlockWidth(columns: columns, cell: cell)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                ProviderIconView(providerID: ring.providerID, size: 21, tintOverride: EdgePalette.identity(ring.providerID))
                Text(ring.card.title).font(.system(size: 15, weight: .semibold))
                Text(ring.card.subtitle).font(.system(size: 12)).foregroundStyle(EdgePalette.secondary)
                Spacer(minLength: 4)
                Text(ring.figure).font(.system(size: 17, weight: .medium).monospacedDigit())
                EdgeDismissButton(dismiss: dismiss)
            }.lineLimit(1).padding(.horizontal, 16).frame(height: 52)
            PopoverRootView(store: .shared, settings: .shared, tabState: tab, host: .panel)
                .accountRows(items, block: block, draggable: false)
                .padding(.horizontal, 4)
        }.foregroundStyle(EdgePalette.primary)
    }
}

struct EdgeDismissButton: View {
    let dismiss: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(EdgePalette.secondary).frame(width: 30, height: 30)
                .background(Circle().fill(EdgePalette.primary.opacity(over ? 0.18 : 0.07)))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(L("Close")).onHover { over = $0 }
    }
}
