import SwiftUI

/// The list row's badge slot and pin toggle, split out of AccountListRowView for file size.
extension AccountListRowView {
    /// The launch mode's badge as a bare glyph after the plan pill (its words move to the tooltip):
    /// the manual pin, or the smart pick. Nothing at all when the row carries neither, so a row
    /// without a badge keeps that room for its name.
    @ViewBuilder
    var badgeSlot: some View {
        if facts.launchMode == .manual, facts.isPinnedActive {
            Image(systemName: "pin.fill")
                .font(.system(size: 9))
                .foregroundStyle(Color.orange)
                .tallyTooltip(L("Manual: every new session uses this account."))
                .accessibilityLabel(L("Pinned"))
                .padding(.leading, 4)
        } else if facts.launchMode == .auto, isAutoPick ?? facts.isAutoPick {
            Image(systemName: "sparkles")
                .font(.system(size: 9))
                .foregroundStyle(TallyColor.ai)
                .tallyTooltip(facts.smartPickTooltip, forced: facts.forcesSmartTooltip)
                .accessibilityLabel(L("Smart"))
                .padding(.leading, 4)
        }
    }

    var pinToggle: some View {
        Button { facts.togglePin() } label: {
            Image(systemName: facts.isPinnedActive ? "checkmark.circle.fill" : "circle")
                .font(.caption)
                .foregroundStyle(facts.isPinnedActive ? Color.orange : PanelStyle.text2)
        }
        .buttonStyle(.plain)
        .disabled(!facts.canTogglePin)
        .tallyTooltipAroundControl(facts.pinToggleHelp)
        .accessibilityLabel(L("Set as launch account"))
    }
}

/// A name that truncates before anything beside it does. Its ideal width is `floor` (or the text,
/// if shorter), so a `ViewThatFits` asking "does the name plus the plan pill fit" is answering for
/// the shortest the name may get; handed a real width it takes the text's own width up to that.
struct TruncatingName: Layout {
    var floor: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let natural = view.sizeThatFits(.unspecified)
        guard let width = proposal.width, width.isFinite else {
            return CGSize(width: min(floor, natural.width), height: natural.height)
        }
        return CGSize(width: min(natural.width, max(width, 0)), height: natural.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
