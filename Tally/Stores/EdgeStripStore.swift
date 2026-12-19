import AppKit
import Foundation

/// Turns the stores into what the edge strip draws: facts go to Rust (`edgeRing`, `edgePlanRows`,
/// `edgeCardLayout`), words and widths are made here. No rule about a figure, a colour level, a
/// kept row or a position is decided in this file.
@MainActor
enum EdgeStripStore {
    /// The providers with a ring, in strip order.
    static let providers = ["claude", "codex"]

    static func rings(showUsed: Bool) -> [EdgeRing] {
        let usage = UsageStore.shared
        let all = usage.orderedAccounts
        let present = providers.filter { id in all.contains { $0.providerID == id } }
        guard !present.isEmpty else { return [] }
        let extra = OverlayApp.edgeLoadRing(index: present.count, count: present.count + 1)
        let count = present.count + (extra == nil ? 0 : 1)
        var rings = present.enumerated().map { index, id in
            build(providerID: id, index: index, of: count,
                  accounts: all.filter { $0.providerID == id }, all: all, showUsed: showUsed)
        }
        if let extra { rings.append(extra) }
        return rings
    }

    private static func width(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        let digits = text.map { $0.isNumber ? "0" : String($0) }.joined()
        return ceil((digits as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width)
    }

    private static func build(providerID: String, index: Int, of count: Int, accounts: [AccountUsage],
                              all: [AccountUsage], showUsed: Bool) -> EdgeRing {
        let login = LoginStatusStore.shared
        let dry = dryDate(providerID, all: all)
        let ring = EdgeStripFacts.ring(accounts, isExpired: login.isExpired, runsDry: dry != nil, showUsed: showUsed)

        let rowsIn = accounts.map { a -> FfiEdgeRowIn in
            let expired = login.isExpired(a.id)
            return FfiEdgeRowIn(left: expired || a.isStale ? nil : EdgeStripFacts.weekly(a), loginExpired: expired)
        }
        let dryText = dry.map { String(format: L("runs dry in about %@"), UsageFormat.durationBody($0.timeIntervalSinceNow)) }
        let plan = edgePlanRows(rows: rowsIn, room: edgeMaxLines() - (dryText == nil ? 0 : 1), showUsed: showUsed)
        let rows = plan.rows.map { out -> EdgeRow in
            let a = accounts[Int(out.index)]
            let expired = rowsIn[Int(out.index)].loginExpired
            return EdgeRow(id: a.id, name: SettingsStore.shared.displayLabel(accountID: a.id, fallback: a.accountLabel),
                           tag: a.planName, level: out.level,
                           bar: out.shown.map(Double.init), figure: out.shown.map { "\($0)%" } ?? "\u{2014}",
                           note: expired ? L("Login expired, short") : nil,
                           severity: out.remaining.map { MetricSeverity.fromUsedPercent(100 - $0) } ?? .unknown)
        }
        let rest = plan.rest.map { r -> String in
            // Some folded account has no reading: say how many, never a figure.
            guard let lo = r.min, let hi = r.max else { return String(format: L("%lld more"), Int(r.count)) }
            if lo == hi { return String(format: L("%lld more, all %lld%%"), Int(r.count), Int(hi)) }
            return showUsed ? String(format: L("%lld more, up to %lld%%"), Int(r.count), Int(hi))
                : String(format: L("%lld more, %lld%% or more"), Int(r.count), Int(lo))
        }
        let live = accounts.filter { !login.isExpired($0.id) }.count
        let countText = live < accounts.count
            ? String(format: L("%lld/%lld accounts"), live, accounts.count)
            : String(format: L("%lld accounts"), accounts.count)
        let subtitle = "\(showUsed ? L("Weekly used") : L("Weekly left")) \u{00B7} \(countText)"
        let title = ProviderCatalog.displayName(for: providerID)
        let lines = rows.count + (rest == nil ? 0 : 1) + (dryText == nil ? 0 : 1)
        let nameWidth = rows.map { width($0.name, size: 10.5) }.max() ?? 0
        let tagWidth = rows.compactMap { $0.tag.map { width($0, size: 10) } }.max() ?? 0
        let whoWidth = min(nameWidth, 60) + (tagWidth > 0 ? 6 + tagWidth : 0)
        let noteWidth = rows.compactMap { $0.note.map { width($0, size: 10.5) } }.max() ?? 0
        // Reserve the entire note even when a long plan shares its row.
        let noteCardWidth = 15 + max(whoWidth, 52) + 4 + noteWidth + 11
        let headingWidth = width(title, size: 12, weight: .medium) + EdgeStripMetrics.headingFigure
        let subtitleWidth = width(subtitle, size: 10)
        let layout = edgeCardLayout(i: FfiEdgeCardInput(
            lines: UInt32(lines), stripTop: EdgeStripMetrics.top,
            stripBottom: EdgeStripMetrics.bodyBottom(rings: count),
            centreY: EdgeStripMetrics.ringCenterY(index),
            firstRing: index == 0,
            nameWidth: nameWidth, tagWidth: tagWidth,
            titleWidth: max(headingWidth, noteCardWidth - 15 - 6 - subtitleWidth - 6 - 21), subtitleWidth: subtitleWidth,
            nameCap: 60, whoCap: 60 + 6 + tagWidth))
        let figure = ring.shown.map { "\($0)%" } ?? "\u{2014}"
        let reasons = ring.reasons.map { reason -> String in
            if reason == .lowAccount, let index = ring.lowest {
                let account = accounts[Int(index)]
                if let left = EdgeStripFacts.weekly(account) {
                    let label = SettingsStore.shared.displayLabel(accountID: account.id, fallback: account.accountLabel)
                    return "\(L("lowest")) \(label), \(L("Weekly left")) \(Int(left.rounded()))%"
                }
            }
            return spoken(reason)
        }.joined(separator: ", ")
        return EdgeRing(id: providerID, providerID: providerID, name: title, figure: figure,
                        arc: ring.shown.map { Double($0) / 100 }, attention: ring.attention,
                        card: EdgeCard(title: title, subtitle: subtitle, rows: rows, rest: rest,
                                       runsDry: dryText,
                                       nameColumn: rows.contains { $0.tag != nil } ? min(60, Double(rows.map { width($0.name, size: 10.5) }.max() ?? 0)) : nil,
                                       layout: layout),
                        spoken: [title, subtitle, figure, reasons].filter { !$0.isEmpty }.joined(separator: ", "),
                        severity: ring.remaining.map { MetricSeverity.fromUsedPercent(100 - $0) } ?? .unknown)
    }

    private static func spoken(_ reason: FfiEdgeReason) -> String {
        switch reason {
        case .runsDry: L("Runs dry at this pace")
        case .loginExpired: L("Login expired")
        case .lowAccount: L("An account is low")
        case .noFreshReading: L("No fresh reading")
        }
    }

    /// The provider's pooled weekly pace verdict, the same one the gauge draws.
    private static func dryDate(_ providerID: String, all: [AccountUsage]) -> Date? {
        let summaries = FleetMath.summaries(accounts: all, minMembers: 1, byPlan: false, label: \.accountLabel)
        guard let summary = summaries.first(where: { $0.providerID == providerID }),
              let pool = summary.pools.first(where: { $0.kind == .weeklyAll && $0.modelName == nil }),
              case .some(.some(let date)) = FleetForecast.poolDryDate(summary, pool, rates: UsageStore.shared.fleetRates, now: Date())
        else { return nil }
        return date
    }
}
