import SwiftUI

extension MetricKind {
    /// The column role a window of this kind takes in a list row (`MeterColumns`).
    var meterRole: MeterWindowRole {
        switch self {
        case .weeklyModel: .model
        case .session: .session
        case .weeklyAll: .weekly
        case .other: .other
        }
    }
}

extension AccountFacts {
    /// Each of this account's windows by the meter column it belongs in, in `orderedMetrics` order.
    var meterKeys: [MeterColumnKey] { MeterColumns.keys(orderedMetrics.map(\.kind.meterRole)) }
}

/// The list row's meter clusters (track, figure, water line, hover text), split out of AccountListRowView for file size.
extension AccountListRowView {
    /// One window this account reports, as a figure and a reset countdown (two units when the cell has room, packed days and hours past 72h in a tight one) over a full-width
    /// track, in the card's order; the window's NAME and the exact reset time live in the cluster's tooltip,
    /// because spelling them out per window is what makes the card as tall as it is.
    func meterCluster(_ metric: UsageMetric, emphasized: Bool = false, wideReset: Bool = true) -> some View {
        let passed = usage.resetPassed(metric)
        let spent = metric.severity == .exhausted && !passed && !facts.isSettlingReset
        // A spent window says so in words: "0%" and "100%" read as two different facts in the two
        // display modes, "Used up" reads the same in both (B-4059).
        let figure = spent ? L("Used up") : UsageFormat.percent(metric, mode: settings.displayMode, resetPassed: passed)
        let reset = UsageFormat.resetState(metric, resetPassed: passed)
        return VStack(spacing: Self.clusterGap) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(figure)
                    .font(PanelStyle.figure(12.5, .semibold))
                // The figure carries the warning here, unlike on a card. A track this short is too small
                // for its colour alone to be the alarm, and the row has no space for the card's
                // "Limit reached" line. Not while a redeemed reset settles, though: the number is
                // seconds from being replaced, so that is a wait rather than a warning.
                    .foregroundStyle(figureColor(metric, resetPassed: passed))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                ResetCaption(state: reset, style: .compact, emphasized: emphasized, wide: wideReset,
                             packed: !spent,
                             tint: resetTint(metric, reset: reset, resetPassed: passed))
            }
            bar(metric, resetPassed: passed)
        }
        .tallyTooltip(meterHelp(metric, reset: reset))
        .accessibilityElement(children: .combine)
        .accessibilityLabel([L(metric.label), figure, UsageFormat.resetSentence(reset)].compactMap { $0 }
            .joined(separator: ", "))
    }

    func figureColor(_ metric: UsageMetric, resetPassed: Bool) -> Color {
        if resetPassed { return PanelStyle.text2 }
        if facts.isSettlingReset { return PanelStyle.text }
        return metric.severity.figureInk ?? (metric.severity == .exhausted ? PanelStyle.text2 : PanelStyle.text)
    }

    /// A spent window's countdown is quiet grey (it is a wait, not an alarm), and a window that has
    /// not started its clock yet says so in green.
    private func resetTint(_ metric: UsageMetric, reset: UsageFormat.ResetState, resetPassed: Bool) -> Color? {
        if case .notStarted = reset { return PanelStyle.green }
        return metric.usedPercent >= 100 && !resetPassed && !facts.isSettlingReset
            ? PanelStyle.text2 : nil
    }

    /// Used fills from the left, remaining anchors right - the same boundary the card's bars split
    /// at, so the two densities never draw one number two ways. The track takes the cell's full width
    /// (never under `barWidth`), the fill is measured off the track it is drawn in and wears the
    /// state's colour from the one meter palette (MeterPalette: green, amber, red); a spent
    /// window's track turns dim grey.
    func bar(_ metric: UsageMetric, resetPassed: Bool) -> some View {
        let fraction = UsageFormat.fillFraction(metric, mode: settings.displayMode)
        let fillAlignment: Alignment = settings.displayMode == .used ? .leading : .trailing
        return Capsule()
            .fill(resetPassed || facts.isSettlingReset ? MetricSeverity.normal.groove : metric.severity.groove)
            .frame(minWidth: Self.barWidth, maxWidth: .infinity)
            .frame(height: Self.barHeight)
            .overlay {
                GeometryReader { geo in
                    Capsule()
                        .fill(resetPassed ? Color.clear : barFill(metric))
                        .frame(width: fraction > 0 ? max(2, geo.size.width * fraction) : 0, height: Self.barHeight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: fillAlignment)
                }
            }
            // The personal account's water line, on the same track and at the same boundary the
            // card draws it (ReserveMark.swift): a density is not a reduced feature set. On the same
            // windows too - the weekly all-models one, the 5h one and the flagship model's, and no
            // other (`PersonalAccount.reserved`).
            .overlay { ReserveMark(reserve: barReserve(metric)) }
    }

    /// The state's colour (`MetricSeverity.color`). A redeemed reset that is settling stays neutral,
    /// as its figure does.
    private func barFill(_ metric: UsageMetric) -> Color {
        facts.isSettlingReset ? PanelStyle.barNeutral : metric.severity.color
    }

    /// The water line this window carries: the account's number where the reserve is held back from
    /// the window, and nothing where it is not, so the hatch and the callout below agree.
    func barReserve(_ metric: UsageMetric) -> Int {
        PersonalAccount.reserved(metric.kind, isHeadline: metric.id == facts.headlineID)
            ? facts.reservePercent : 0
    }

    /// The window's name and its own reset, countdown and exact time both, the words the card's
    /// own reset hover gives, so hovering a row answers exactly what reading a card does.
    func meterHelp(_ metric: UsageMetric, reset: UsageFormat.ResetState) -> String {
        var text = L(metric.label)
        if let help = UsageFormat.resetHelp(reset) {
            text += " · \(help)"
        }
        // What the hatching at the end of the track is. The card can afford to let the mark speak
        // for itself beside a 100pt bar; on a track this short the words have to be somewhere, and this callout is
        // where every other word this row folds away already lives.
        if barReserve(metric) > 0 { text += "\n" + L("Kept for web use") }
        return text
    }
}
