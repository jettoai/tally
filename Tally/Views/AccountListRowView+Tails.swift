import SwiftUI

/// The list row's two stand-ins for its meters, split out of AccountListRowView for file size.
extension AccountListRowView {
    /// A renewal in progress takes the meters' place: beside the name it had no room at list width.
    /// Below the identity in priority, so the account name is never the part that truncates.
    var renewingTail: some View {
        HStack(spacing: 3) {
            ProgressView().controlSize(.mini)
            Text(L("Browser sign-in…"))
        }
        .foregroundStyle(PanelStyle.text2)
        .layoutPriority(-1)
        .tallyTooltip(facts.markOwner,
                      detail: L("Finish the sign-in in your browser; Tally will say when it lands."))
    }

    /// One account's read in progress on a row that has numbers: the shared status takes the
    /// meters' place, the way a renewal does, and the numbers come back when the answer lands.
    var readingTail: some View {
        AccountOperationStatusView(accountID: usage.id, font: .caption2)
            .layoutPriority(-1)
    }

    /// An account that has never loaded: the reason, then the retry, in place of the meters it has
    /// none of. While a read for this one account is out the reason gives way to a spinner.
    var errorTail: some View {
        HStack(spacing: 6) {
            if !facts.isRereading {
                // One line at this width, so the callout is where the whole sentence lives, reason
                // included: the compact row folds every other word it cannot fit into one too.
                Text(visibleError)
                    .foregroundStyle(usage.noSubscription ? PanelStyle.text2 : TallyColor.warning)
                    .lineLimit(1)
                    .tallyTooltip(usage.error ?? "", detail: usage.errorDetail)
            }
            AccountErrorAction(facts: facts, font: .caption2)
        }
    }

    /// A second folder on one login (#6) shows a sentence short enough for one line at list width,
    /// naming the kept account; the callout still carries the full one.
    private var visibleError: String {
        guard let kept = usage.sameAccountAs else { return facts.errorLine }
        let fallback = UsageStore.shared.accounts.first { $0.id == kept }?.accountLabel ?? kept
        return String(format: L("Same login as %@ · not counted"),
                      settings.displayLabel(accountID: kept, fallback: fallback))
    }
}

/// What follows an error line on both surfaces, one answer for the row and the card: a spinner while
/// a read for this account is out, the way back in for a signed-out account (Retry would only ask a
/// credential that is not there), Retry for everything else, and nothing on a second folder on one
/// login (a retry would only say it again).
struct AccountErrorAction: View {
    let facts: AccountFacts
    let font: Font

    var body: some View {
        if facts.isRereading {
            AccountOperationStatusView(accountID: facts.usage.id, font: font)
        } else if facts.usage.noSubscription {
            // A known state with nothing to do: Retry would ask again and get the same answer.
            EmptyView()
        } else if facts.isDormant {
            Button(L("Sign in again")) { RenewLoginStore.shared.renew(accountID: facts.usage.id) }
                .buttonStyle(.borderless)
                .font(font)
                .disabled(!facts.canRenewLogin)
                // Around the button: a disabled control never receives the hover itself.
                .tallyTooltipAroundControl(facts.renewUnavailableReason ?? "")
        } else if facts.usage.sameAccountAs == nil {
            Button(L("Retry")) { UsageStore.shared.retryAccount(facts.usage.id) }
                .buttonStyle(.borderless)
                .font(font)
        }
    }
}
