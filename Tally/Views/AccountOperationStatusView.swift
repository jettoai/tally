import SwiftUI

/// What a row says about the operation on its account: Reading… (or Waiting for a Claude read slot
/// while both Claude places are taken) while one account is being read ("Update this account",
/// Retry, a login that just landed), and, once a sign-in attempt ended without a login the row can
/// trust, how it ended with a Retry that signs in again. The card, the compact list row and the
/// Settings row all mount this one view, so the three cannot say different things about the same
/// account. A result stays until Rust says the account proved itself (RenewLoginStore); closing
/// and reopening the panel does not clear it. Nothing is drawn when there is nothing to say.
struct AccountOperationStatusView: View {
    let accountID: String
    let font: Font

    /// Whether this view has anything to draw (the callers' "give way to the status" switch).
    static func isShowing(_ accountID: String) -> Bool {
        UsageStore.shared.isRereading(accountID)
            || RenewLoginStore.shared.renewalResult(accountID) != nil
    }

    var body: some View {
        switch UsageStore.shared.readPhase(accountID) {
        case .reading, .readingWithSlot:
            status(L("Reading…"))
        case .waitingForClaudeSlot:
            status(L("Waiting for a Claude read slot"))
        case .idle:
            if let result = RenewLoginStore.shared.renewalResult(accountID) {
                renewalResult(result)
            }
        }
    }

    private func status(_ text: String) -> some View {
        HStack(spacing: 3) {
            ProgressView().controlSize(.mini)
            Text(text).font(font)
        }
        .foregroundStyle(PanelStyle.text2)
        .accessibilityElement(children: .combine)
    }

    private func renewalResult(_ result: FfiRenewalResult) -> some View {
        let store = RenewLoginStore.shared
        let blocked = store.unavailableReason(accountID: accountID)
        return HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
                .foregroundStyle(TallyColor.critical)
            Text(L("Sign-in didn't finish")).font(font).lineLimit(1)
                .help(Self.reason(result))
            Button(L("Retry")) { store.renew(accountID: accountID) }
                .buttonStyle(.borderless)
                .font(font)
                .disabled(blocked != nil)
                // Why the button is grey, in words: a minute after a login, or one still running.
                .help(blocked ?? Self.reason(result))
        }
        .foregroundStyle(PanelStyle.text2)
    }

    static func reason(_ result: FfiRenewalResult) -> String {
        switch result {
        case .startFailed: return L("Tally could not start the login command.")
        case .rejected: return L("The login command ended without signing in.")
        case .cancelled: return L("The sign-in was cancelled.")
        case .timedOut: return L("The sign-in did not finish in time.")
        case .wrongAccount: return L("Signed in as a different account.")
        case .unconfirmed: return L("Tally could not confirm the sign-in. Sign in again to be sure.")
        }
    }
}
