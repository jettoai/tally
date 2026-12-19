import SwiftUI

/// The head of one provider's card in the Detailed panel: the pool ring, the provider's name and
/// account count, the pace verdict as a status chip, and two quiet lines under the name (which pool
/// the ring shows and when it refills, then the advisor's tag and the launch chip when there are
/// any). Everything it says comes from the summaries the fleet gauge already builds; a provider
/// with no pool to show (one account, or the gauge switched off) gets the same head without the ring.
extension PopoverRootView {
    /// The one summary the ring reads: the whole provider, every plan pooled, so a provider with a
    /// single account still has a ring of its own.
    private func ringSummary(_ providerID: String) -> FleetSummary? {
        guard settings.showFleetGauge else { return nil }
        let accounts = store.orderedAccounts.filter { $0.providerID == providerID }
        return FleetMath.summaries(accounts: accounts, minMembers: 1, byPlan: false) { usage in
            settings.displayLabel(accountID: usage.id, fallback: usage.accountLabel)
        }.first
    }

    private func ringPool(_ summary: FleetSummary) -> FleetPool? {
        summary.pools.first { $0.kind == .weeklyAll } ?? summary.pools.first
    }

    /// The pace verdict, in the gauge's own words, and how worried to look about it.
    private func paceChip(_ summary: FleetSummary, _ pool: FleetPool) -> (text: String, state: PanelChipState)? {
        // No combined figure, no pace: a verdict over a pool that cannot be combined would be a guess.
        guard pool.kind != .session, !pool.weightUnknown,
              let outlook = poolDryDate(summary, pool, now: Date()) else { return nil }
        let text = forecastPhrase(summary, pool).text
        guard let dry = outlook else { return (text, .green) }
        return (text, dry.timeIntervalSinceNow < 86_400 ? .red : .amber)
    }

    func accountCountText(_ count: Int) -> String {
        count == 1 ? L("1 account") : String(format: L("%lld accounts"), count)
    }

    func providerCardHeader(_ providerID: String, count: Int) -> some View {
        let foldable = pooledProviderIDs.contains(providerID)
        let toggle = { if foldable { toggleGroup(providerID) } }
        let summary = ringSummary(providerID)
        let pool = summary.flatMap(ringPool)
        let ring = pool.map { poolRing(providerID, $0) }
        let pace = summary.flatMap { s in pool.flatMap { paceChip(s, $0) } }
        let forced = TallyTooltip.previewForced(.fleet)
            && providerID == fleetSummaries.first(where: { !displayedPools($0).isEmpty })?.providerID
        // The chip slot goes to the advisor's tag when it has something to say, else to the pace
        // verdict; when the tag has it, the pace verdict drops to the second line in its own colour.
        let advisor = hasAdvisorTag(providerID)
        // A plan can run dry while the weighted total still covers demand. Keep the
        // plan warning visible without a conflicting all-clear for the whole provider.
        let chip = advisor && pace?.state == .green ? nil : pace
        let hasExtras = (advisor && chip != nil) || hasLaunchChip(providerID)
        return HStack(alignment: .center, spacing: 12) {
            if let summary, let ring {
                ring
                    .contentShape(Rectangle())
                    .windowDragOrTap(toggle)
                    .onTapGesture(perform: toggle)
                    .tallyTooltip(lazyBlocks: { fleetTooltipBlocks([summary]) }, forced: forced)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    HStack(spacing: 7) {
                        if ring == nil {
                            ProviderIconView(providerID: providerID, size: 16, tintOverride: EdgePalette.identity(providerID))
                        }
                        Text(ProviderCatalog.displayName(for: providerID))
                            .font(.system(size: 16, weight: .semibold))
                            .tracking(-0.35)
                            .foregroundStyle(PanelStyle.text)
                            .lineLimit(1)
                            // A long pill beside it takes the room from the count, never from the name.
                            .fixedSize(horizontal: true, vertical: false)
                            .tallyTooltip(lazyBlocks: { advisorHeadingTooltip(providerID) })
                        Text(accountCountText(count))
                            .font(PanelStyle.font(12, 500))
                            .foregroundStyle(PanelStyle.text2)
                            .lineLimit(1)
                    }
                    .layoutPriority(1)
                    .contentShape(Rectangle())
                    .windowDragOrTap(toggle)
                    .onTapGesture(perform: toggle)
                    Color.clear
                        .frame(maxWidth: .infinity, minHeight: 16)
                        .contentShape(Rectangle())
                        .windowDragOrTap(toggle)
                        .onTapGesture(perform: toggle)
                        // The spacer yields last: the pill takes the room it needs before the gap does.
                        .layoutPriority(-1)
                    if advisor { advisorTag(providerID, large: true) } else if let chip {
                        Text(chip.text).font(PanelStyle.font(11.5, 500)).foregroundStyle(paceInk(chip.state)).lineLimit(1)
                    }
                    if foldable {
                        // foldChevron is a bare image: each caller wraps it in its own hit area.
                        foldChevron(providerID, tint: PanelStyle.text2)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                            .windowDragOrTap(toggle)
                            .onTapGesture(perform: toggle)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel(L("Show or hide this provider's account cards"))
                            // The 20pt hit area overflows the 12pt slot so the head's row keeps its width.
                            .padding(.horizontal, -4)
                    }
                }
                if let pool { poolLine(pool).contentShape(Rectangle()).onTapGesture(perform: toggle) }
                if hasExtras {
                    HStack(spacing: 6) {
                        if advisor, let chip {
                            Text(chip.text).font(PanelStyle.font(11.5, 600)).foregroundStyle(paceInk(chip.state)).lineLimit(1)
                        }
                        launchChip(providerID)
                    }
                }
            }
            if let ring { ring.total }
        }
        .padding(EdgeInsets(top: 12, leading: PanelStyle.cardPadH, bottom: 8, trailing: PanelStyle.cardPadH))
    }

    /// The pace verdict's word when it drops to the second line: the skin's own warning, low and
    /// green inks (the same ones the contrast test measures on the card).
    private func paceInk(_ state: PanelChipState) -> Color {
        switch state {
        case .green: return PanelStyle.skinHex { $0.greenPill.ink }
        case .amber: return PanelStyle.paceWarn
        case .red: return PanelStyle.lowInk
        }
    }

    /// The ring: the weekly pool's share, in the Used/Left mode the rest of the panel is in, wearing
    /// its state's colour from the one meter palette.
    private func poolRing(_ providerID: String, _ pool: FleetPool) -> PoolRingView {
        let used = settings.displayMode == .used
        // A pool of plans with an unpublished multiple has no figure: an empty dashed ring, never
        // the unweighted placeholder average.
        guard let shown = PoolWeighting.ringShare(pool, used: used), let average = pool.combinedAverage else {
            return PoolRingView(fraction: 0, severity: .unknown, figure: PoolWeighting.noFigure,
                                providerID: providerID, caption: L("No total"), dashed: true)
        }
        let severity = MetricSeverity.fromUsedPercent(100 - average)
        let caption = severity == .exhausted ? L("Used up") : (used ? L("Used") : L("Left"))
        return PoolRingView(fraction: shown / 100, severity: severity,
                            figure: "\(Int(shown.rounded()))%",
                            providerID: providerID, caption: caption)
    }

    /// Which pool the ring shows and its next refill, ticking a minute at a time like every other
    /// countdown on the panel. A pool that cannot be combined says why instead of a refill.
    private func poolLine(_ pool: FleetPool) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let refill = pool.refills.first.map { " · " + refillText($0, now: context.date, compact: true) } ?? ""
            let tail = pool.weightUnknown
                ? " · " + String(format: L("%@ allowance not published, cannot combine"),
                                 PoolWeighting(pool, unknownPlan: L("Unknown plan")).unpublishedPlans
                                     .joined(separator: ", "))
                : refill
            Text(poolDisplayName(pool) + tail)
                .font(PanelStyle.font(11.5, 400))
                .foregroundStyle(PanelStyle.text2)
                // The reason a pool cannot be combined is a sentence, which an English card would clip.
                .lineLimit(pool.weightUnknown ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
