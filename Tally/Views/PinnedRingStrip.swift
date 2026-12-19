import SwiftUI

/// The pinned panel's rings-only strip: one 28 point ring per account, no text. Accounts of one
/// provider are told apart by the same-provider number on the ring's lower right (the number the
/// menu bar and the labeled strip use), and the pointer hovering a ring answers with its name, figure
/// and countdown. A close button fades in on the top-left corner arc, half of it outside the strip,
/// while the pointer is over the strip.
///
/// The ink sits `PinnedStripGeometry.edge` from the strip on all four sides, and the corner radius is that
/// inset plus the ring's radius so the end of the strip is concentric with the ring in it. There is
/// no drag handle: every gap, separator and cell is a drag surface, so the whole strip moves.
///
/// SIZE HAS ONE AUTHORITY AND IT IS NOT THIS FILE (see `PinnedCompactView`): the strip lays out at its
/// natural size and reports it through `onContentSize`. `SurfaceSizer` writes the frame. Nothing here
/// touches a window.
struct PinnedRingStrip: View {
    @Bindable var store: UsageStore
    @Bindable var settings: SettingsStore
    var vertical: Bool
    var onContentSize: ((CGSize) -> Void)?
    var hostScreen: () -> NSScreen? = { NSScreen.main }
    var hostTopEdge: () -> CGFloat? = { nil }

    private static let ringDiameter = PinnedStripGeometry.ringDiameter
    /// A cell is the ring alone: the badge hangs off its lower right into the gap (2 right, 2 down),
    /// so the ring stays centred in the strip and the inset is measured to the ring.
    private static let cellSize = CGSize(width: ringDiameter, height: ringDiameter)

    @State private var screenCap: CGFloat?
    @State private var screenWidth: CGFloat?
    @State private var scrollerGutter = ScreenFitStack.scrollerGutter
    @State private var hovering = PinnedCloseButton.forcedVisible

    var body: some View {
        let radius = PinnedStripGeometry.ringsRadius
        // Minute-grained countdowns: a 30s tick keeps the tooltip's "3:12" honest without a timer of our own.
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            strip(PinnedCompactCell.make(store.orderedAccounts, mode: settings.displayMode,
                                         now: timeline.date) {
                settings.displayLabel(accountID: $0.id, fallback: $0.accountLabel)
            })
        }
        .fixedSize()
        .background(PanelBackdrop(settings: .shared, cornerRadius: radius, skin: true))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(PanelRim(cornerRadius: radius))
        .coordinateSpace(.named(PinnedStripGeometry.space))
        .pinnedCloseCorner(visible: hovering, radius: radius)
        .onHover { hovering = $0 || PinnedCloseButton.forcedVisible }
        .background(sizeReporter)
        // The surface stays against the corner the host holds while the host catches up with the
        // size just reported (see `HostAnchored`).
        .anchoredInHost(enabled: onContentSize != nil)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)) { _ in
            refreshScreenCap()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification)) { _ in refreshScreenCap() }
        .onReceive(NotificationCenter.default.publisher(for: PanelDrag.ended)) { _ in
            refreshScreenCap()
        }
        .trackingScrollerGutter($scrollerGutter)
        .onAppear { DispatchQueue.main.async { refreshScreenCap() } }
    }

    /// Same rule as `PinnedCompactView.refreshScreenCap`: not while the panel is being carried, re-read
    /// when the hand lets go.
    private func refreshScreenCap() {
        guard !PanelDrag.isActive else { return }
        let height = ScreenFitStack.maxHeight(on: hostScreen(), topEdge: hostTopEdge())
        if screenCap != height { screenCap = height }
        let width = ScreenFitStack.maxWidth(on: hostScreen())
        if screenWidth != width { screenWidth = width }
    }

    private var sizeReporter: some View {
        GeometryReader { proxy in
            Color.clear.onChange(of: proxy.size, initial: true) { _, size in onContentSize?(size) }
        }
    }

    private func strip(_ cells: [PinnedCompactCell]) -> some View {
        let l = PinnedStripGeometry.layout(.rings, vertical: vertical)
        let gap = l.outerGap, pad = l.cellPadding
        let items = ForEach(Array(cells.enumerated()), id: \.element.id) { index, cell in
            if index > 0 { separator(sameProvider: cell.providerID == cells[index - 1].providerID, l) }
            cellRow(cell, l)
        }
        let width = gap.leading + pad.leading + Self.cellSize.width + pad.trailing + gap.trailing
        return Group {
            if vertical {
                // The accounts scroll once the column would outgrow the screen.
                ScreenFitStack(maxHeight: screenCap
                                ?? ScreenFitStack.maxHeight(on: hostScreen(), topEdge: hostTopEdge())) {
                    PinnedDragGap(width: width, height: gap.top)
                    ScrollView(.vertical) { VStack(spacing: 0) { items } }
                        .frame(width: width + scrollerGutter, alignment: .leading)
                        .screenFitFlexible()
                    PinnedDragGap(width: width, height: gap.bottom)
                }
            } else {
                let cap = (screenWidth ?? ScreenFitStack.maxWidth(on: hostScreen())) - (gap.leading + gap.trailing)
                HStack(spacing: 0) {
                    PinnedDragGap(width: gap.leading)
                    ScrollView(.horizontal) { HStack(spacing: 0) { items } }
                        .frame(maxWidth: max(0, cap.rounded(.down)))
                    PinnedDragGap(width: gap.trailing)
                }
            }
        }
        .pinnedWaitingDot(waiting: SessionRosterStore.shared.blockedCount > 0, vertical: vertical)
    }

    /// One cell with the cross-axis gaps to the strip's edge on its two sides.
    @ViewBuilder
    private func cellRow(_ cell: PinnedCompactCell, _ l: PinnedStripGeometry.Layout) -> some View {
        let ring = PinnedRingCellView(cell: cell, diameter: Self.ringDiameter, size: Self.cellSize, layout: l)
        if vertical {
            HStack(spacing: 0) { PinnedDragGap(width: l.outerGap.leading); ring; PinnedDragGap(width: l.outerGap.trailing) }
        } else {
            VStack(spacing: 0) { PinnedDragGap(height: l.outerGap.top); ring; PinnedDragGap(height: l.outerGap.bottom) }
        }
    }

    /// Nothing between accounts of one provider, a hairline between providers.
    @ViewBuilder
    private func separator(sameProvider: Bool, _ l: PinnedStripGeometry.Layout) -> some View {
        if !sameProvider {
            let hairline = Color.primary.opacity(0.12)
            if vertical {
                Color.clear.frame(height: l.otherProviderSeparator).overlay(hairline.frame(width: 26, height: 0.5)).windowDragSurface()
            } else {
                Color.clear.frame(width: l.otherProviderSeparator).overlay(hairline.frame(width: 0.5, height: 18)).windowDragSurface()
            }
        }
    }
}

/// One account: the ring at 28 points in a cell that lights on hover, the same-provider number on its
/// lower right. No text; the name, figure and countdown are the tooltip.
private struct PinnedRingCellView: View {
    let cell: PinnedCompactCell
    let diameter: CGFloat
    let size: CGSize
    /// Padding around the ring and the highlight past the cell; part of the drag surface.
    let layout: PinnedStripGeometry.Layout
    @State private var lit = PinnedCloseButton.cellsForcedLit

    var body: some View {
        PinnedRing(cell: cell, diameter: diameter)
            .overlay(alignment: .bottomTrailing) {
                if let badge = cell.badge { badgeView(badge).offset(x: 2, y: 2) }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .padding(layout.cellPadding.insets)
            .background(RoundedRectangle(cornerRadius: layout.highlightRadius, style: .continuous)
                .fill(Color.primary.opacity(lit ? 0.08 : 0)).padding(-layout.highlightOutset))
            .opacity(cell.ring.isFaded ? 0.4 : 1)
            .pinnedCellHover($lit)
            // A press that travels moves the panel; a plain click does nothing.
            .windowDragOrTap {}
            .help(tooltip)
    }

    private func badgeView(_ number: Int) -> some View {
        Text(verbatim: "\(number)")
            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
            .foregroundStyle(Color.primary.opacity(0.72))
            .padding(.horizontal, 1.5)
            .frame(minWidth: 11, minHeight: 11)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(PanelStyle.panelSolid))
            .allowsHitTesting(false)
    }

    private var tooltip: String {
        let head = (cell.badge.map { "\($0) " } ?? "") + cell.name
        let tail = [cell.percent, cell.reset].compactMap { $0 }.joined(separator: " · ")
        return "\(head)  \(tail)"
    }
}
