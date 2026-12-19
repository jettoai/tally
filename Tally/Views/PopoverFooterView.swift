import SwiftUI
import AppKit

/// The footer strip, split out of PopoverRootView for file size: the used/left toggle, the session
/// reload and settings buttons, and one More menu holding the view options, pin, window and help,
/// with the jetto credit between the clusters whenever the row has room to spare. What the
/// surface SHOWS is switched in the header, not here: this row is the view controls, and mixing
/// "which screen" into it made the one action here hard to find.

/// The measured widths of everything in the footer that does NOT depend on the credit being shown:
/// the two rigid clusters, plus an unrendered copy of the credit itself. Because no member changes
/// when the credit appears or disappears, the decision below can never feed back into its own inputs
/// and oscillate - the numbers describe the row as it would be laid out with no credit at all.
struct FooterWidths: Equatable {
    var picker: CGFloat = 0
    var icons: CGFloat = 0
    var credit: CGFloat = 0
}

extension PopoverRootView {
    /// The clear space between the switch and the credit. Fixed rather than elastic: the credit is
    /// grouped WITH the leading control, and the one gap that may stretch is the one before the icons.
    private static let creditLead: CGFloat = 16

    /// The credit rides in the row's layout flow rather than in an overlay. An overlay draws at the
    /// footer's centre whatever else is there, so it could only be kept off the icons by a hand-picked
    /// width threshold - which went stale the moment the trailing group grew by a button, and that is
    /// how it came to draw underneath them. In flow it is kept only while the row has room for it plus
    /// its lead and 12pt of clear space before the icons, and dropped whole otherwise: overlap stops
    /// being expressible.
    ///
    /// It sits with the switch at the leading end rather than in the row's middle. Centred between two
    /// clusters of unequal width, it never looked centred on anything: it drifted with every change to
    /// the trailing group and read as a mark that had missed its mark. Parked after the switch it is
    /// where a byline belongs, and the empty space stays where the row can afford it - in the middle.
    ///
    /// One row, never two. Deciding this with `ViewThatFits` would hand each side of the threshold its
    /// own subtree, so crossing it tears down and rebuilds the icons - and the View options button owns
    /// a `.popover`, which closes when its presenter is rebuilt. Changing the column count from inside
    /// that card is exactly what crosses the threshold, so the card closed under the user's cursor
    /// mid-adjustment. Here the row (and every control's identity in it) is the same view throughout;
    /// only the credit before the spacer comes and goes.
    var footer: some View {
        HStack(spacing: 0) {
            // A segmented control, not a switch: both states are valid views (nothing is "off"), and
            // showing both labels at once means the current mode and the alternative are always legible.
            // Used before Left, mirroring the meters' geometry: the used portion fills from the
            // track's left edge and the remainder hugs the right, so the toggle order matches
            // where each quantity lives in the bar.
            if UsageLayout.active == nil {
                NeutralSegmentedPicker(selection: $settings.displayMode,
                                       options: [.used, .remaining],
                                       size: .small) { $0 == .used ? L("Used") : L("Left") }
                    .tallyTooltip(L("Meters show"))
                    .background { widthProbe { footerWidths.picker = $0 } }
                if showsCredit {
                    jettoCredit.padding(.leading, Self.creditLead)
                }
            }
            Spacer(minLength: 12)
            footerIcons
        }
        // The credit is measured off a copy that is never drawn and never laid out (a background is
        // sized by its host, not the other way round), so its width is known even in the frames where
        // the credit is hidden - the alternative, measuring the real one, could only ever confirm the
        // decision it was already the result of.
        .background(alignment: .leading) {
            jettoCredit.hidden().background { widthProbe { footerWidths.credit = $0 } }
        }
        .padding(.horizontal, bar ? 8 : 12)
        .padding(.vertical, 4)
        // The Detailed panel sets the footer on a rounded bar of its own, and the Compact one keeps
        // the plain strip under a divider. The modifiers stay on the same row either way, only their
        // values change: a branch here would rebuild the row when the density flips, and the View
        // options button's popover closes when its presenter is rebuilt (see `footer` above).
        .background {
            if bar {
                RoundedRectangle(cornerRadius: PanelMetrics.footerRadius, style: .continuous).fill(PanelStyle.footerFill)
                RoundedRectangle(cornerRadius: PanelMetrics.footerRadius, style: .continuous)
                    .strokeBorder(PanelStyle.footerEdge, lineWidth: 0.5)
            }
        }
        .padding(.horizontal, bar ? PanelMetrics.bodyPadH : 0)
        .padding(.top, bar ? PanelMetrics.cardGap : 0)
        .padding(.bottom, bar ? 8 : 0)
    }

    /// Whether the footer is the Detailed panel's rounded bar.
    private var bar: Bool { settings.panelDensity == .list }

    /// Room for the credit, its lead, and 12pt of clear space before the icons, measured rather than
    /// assumed. Unmeasured parts read 0, which stays false: better a late credit than one drawn over
    /// the icons.
    private var showsCredit: Bool {
        let parts = footerWidths
        guard parts.picker > 0, parts.icons > 0, parts.credit > 0 else { return false }
        // The row's side margins: 12 + 12 on the plain strip, the bar's 12 outside and 8 inside on each
        // side in the Detailed panel.
        let margins = bar ? 2 * PanelMetrics.bodyPadH + 16 : 24
        return parts.picker + Self.creditLead + parts.credit + 12 + parts.icons <= popoverWidth - margins
    }

    /// Quiet, on every surface, and off the header so the product wordmark stands alone.
    ///
    /// A byline and nothing else. The build's version passed through here for two releases and has
    /// gone to the header, against the product's own wordmark: beside a byline it could only ever
    /// read as the BYLINE's version, and reordering the line moved the ambiguity rather than
    /// removing it. It appears in one place now, which is also why this view is back to the width it
    /// was - `showsCredit` measures an unrendered copy of it, and the row's decision about whether
    /// the credit fits is once again about the credit alone.
    private var jettoCredit: some View {
        HStack(spacing: 4) {
            Text(L("by")).font(PanelStyle.font(12)).foregroundStyle(PanelStyle.text3)
            ProviderIconShape(pathData: ProviderMarks.jettoWordmark, inset: 0)
                .fill(PanelStyle.text3, style: FillStyle(eoFill: true))
                .frame(width: 40, height: 9)
        }
        .allowsHitTesting(false)
    }

    /// The trailing cluster, one view so it can be measured as one. Its buttons sit 6pt apart, as the
    /// draft has them (the round buttons are 28pt, so the stack default's 8pt crowded the credit out
    /// at the Detailed panel's width).
    private var footerIcons: some View {
        HStack(spacing: 6) {
            // Footer icons are one muted set (secondary); the More button lights (accent) while a card
            // it opened is up.
            // First in the group because it is the only ACTION here: everything after it changes
            // what this window shows, and an action reads wrong buried among view toggles. The
            // glyph is deliberately not a plain circular arrow - that is the header's quota
            // refresh, and two circular arrows on one surface would read as the same control.
            // Two arrows closing a loop: at the footer's 13pt a single circular arrow is the
            // header's quota refresh and a gear-in-loop turns to mush, while this reads as
            // "cycle it" at size (rendered and compared at 13pt before choosing).
            // Never disabled on a live count: nothing tells SwiftUI that a session started or ended,
            // so a rendered zero would leave the icon dead for the life of the window. The press
            // reads the count fresh and says so (see ReloadAction.presentConfirm).
            ReloadPressButton {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.callout)
                    .frame(width: 28, height: 28)
                    .panelChip()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(PanelStyle.chipInk)
            .tallyTooltip(ReloadAction.tooltip(ReloadReadinessStore.shared.readiness))
            Button {
                StatusItemController.openSettingsWindow()
            } label: {
                Image(systemName: "gearshape")
                    .font(.callout)
                    .frame(width: 28, height: 28)
                    .panelChip()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(PanelStyle.chipInk)
            .tallyTooltip(L("Settings…"))
            Button {
                StatusItemController.togglePin()
            } label: {
                Image(systemName: settings.isUsagePanelPinned ? "pin.fill" : "pin")
                    .font(.callout)
                    .frame(width: 28, height: 28)
                    .panelChip()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(PanelStyle.chipInk)
            .tallyTooltip(settings.isUsagePanelPinned ? L("Unpin window") : L("Pin on top"))
            .accessibilityLabel(settings.isUsagePanelPinned ? L("Unpin window") : L("Pin on top"))
            moreMenu
        }
        .background { widthProbe { footerWidths.icons = $0 } }
    }

    /// The occasional controls behind one button: the view options, the main window and
    /// help. Each keeps its own action and words; only the press that reaches it moved.
    private var moreMenu: some View {
        Menu {
            Button {
                // After the menu has closed, so the card opens on a settled anchor. A toggle, so
                // picking it again while the card is up puts the card away (P2-101026). The detached
                // card exempts this button from its press-away rule, so the flag is still true here.
                DispatchQueue.main.async { showViewOptions.toggle() }
            } label: {
                Label(L("View options"), systemImage: "rectangle.split.3x1")
            }
            Button {
                MainWindowController.shared.show()
            } label: {
                Label(L("Open Tally"), systemImage: "macwindow")
            }
            Divider()
            Button {
                DispatchQueue.main.async { showLaunchHelp = true }
            } label: {
                Label(L("Help"), systemImage: "questionmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.callout)
                .frame(width: 28, height: 28)
                .panelChip()
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(showViewOptions || showLaunchHelp ? Color.accentColor : PanelStyle.chipInk)
        .tallyTooltip(L("More"))
        // WHERE THE CARD STANDS, on the surfaces that place it themselves: this button's own
        // rectangle on screen, read when the card opens and read again at every press while it
        // is up (`ViewOptionsAnchor`). Harmless on the popover, which uses neither.
        .viewOptionsAnchor(viewOptionsAnchor)
        // Two presentations, two anchors: each popover hangs off its own clear layer the size of
        // this button, so neither can displace the other and the menu itself is never an anchor.
        //
        // The view-options card carries its own callout layer, whichever way it is presented: it is a
        // separate presentation, so the controls inside read "hosted" and skip the
        // system-tooltip fallback, while their preference never travels back OUT to the panel's
        // layer - the hover was answered with nothing at all. One layer per presentation is what
        // closes that (see `TallyTooltip`). The help popover has its own layer for the same reason:
        // the copy chips inside it are hover targets.
        //
        // ATTACHED ONLY WHERE IT HAS TO BE. On the popover the card is AppKit's popover, hung
        // off this button; on the two surfaces that own a frame it is a window placed in screen
        // space, because those resize under it and an attached card travels with the footer
        // (`SurfaceHost.detachesViewOptionsCard` says which is which, and why).
        .background {
            Color.clear
                .popover(isPresented: Binding(get: { showViewOptions && !host.detachesViewOptionsCard },
                                              set: { showViewOptions = $0 }),
                         arrowEdge: .bottom) {
                    viewOptions.tallyTooltipLayer()
                }
        }
        .background {
            Color.clear
                .popover(isPresented: $showLaunchHelp, arrowEdge: .bottom) {
                    launchHelp.tallyTooltipLayer()
                }
        }
        .onChange(of: showViewOptions) { _, open in
            guard host.detachesViewOptionsCard else { return }
            guard open else {
                ViewOptionsCard.shared.dismiss(host: host)
                return
            }
            ViewOptionsCard.shared.present(
                host: host, anchor: viewOptionsAnchor,
                // Rebuilt on every pass of the card's own body, so the controls in it that
                // change what the card shows (the gauge switch greys the rows under it) are
                // read again rather than frozen at opening.
                content: { AnyView(viewOptions.tallyTooltipLayer()) },
                // The card can go without this button being pressed - a press anywhere else,
                // Escape - and the button has to stop reading as lit when it does.
                onDismiss: { showViewOptions = false })
        }
        // -TallyViewOptionsOpen (B-4639): a capture launch opens the card at once, so a picture of the
        // options needs no click. Dev or demo only, like the flag it qualifies. One turn later, because
        // the card stands on this button's rect, which exists only once the surface is in its window.
        .onAppear {
            guard DemoUsage.isActive || BuildVariant.isDev,
                  CaptureLaunch.carries("TallyViewOptionsOpen") else { return }
            DispatchQueue.main.async { showViewOptions = true }
        }
    }

    /// The view-options card, in the cards' own spacing vocabulary: the switches that decide what is
    /// on the panel. Same order and same words as the Settings pane's display rows, so neither
    /// surface teaches a vocabulary the other contradicts.
    var viewOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The two strips' own switches, the same ones the Settings pane carries: they decide
            // whether the gauge and the advisor are on the panel at all, which is the question that
            // comes before how the gauges are drawn. Reaching Settings to turn a strip off was the
            // one layout decision this card could not make.
            Toggle(L("Fleet gauge"), isOn: $settings.showFleetGauge)
            Toggle(L("Usage advisor"), isOn: $settings.showAdvisor)
            Toggle(L("Group by provider"), isOn: $settings.groupByProvider)
            // "Gauges only" is the one-click version of collapsing every pooled provider; clicking
            // a single gauge row stays the granular tool.
            Toggle(L("Gauges only"), isOn: Binding(
                get: { isGaugesOnly },
                set: { on in
                    let pooled = pooledProviderIDs
                    tabState.detailProvider = nil
                    tabState.detailAccount = nil
                    if on { settings.collapsedProviders.formUnion(pooled) }
                    else { settings.collapsedProviders.subtract(pooled) }
                }
            ))
            // Folding cards behind a gauge that is switched off would hide them behind nothing at
            // all, which is the one state the panel must never reach (see `visibleAccounts`).
            .disabled(pooledProviderIDs.isEmpty || !settings.showFleetGauge)
        }
        .padding(TallyMetrics.cardPaddingH)
        .frame(width: 268)
    }
}
