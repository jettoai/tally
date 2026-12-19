import SwiftUI

/// The live session sign-in failure on the card, compact row and account settings. A login's own
/// expiry date is not shown: Tally does not read a credential's contents.
struct AccountLoginHealthView: View {
    let accountID: String
    let owner: String
    var compact = false
    private var health: LoginHealthStore { .shared }

    var body: some View {
        if let session = health.problems(accountID).first {
            sessionMark(session)
        }
    }

    /// A session that got a sign-in error is a fact about THAT session, not about the account: the
    /// account's own login can be fine (B-4530), so renewing it cannot clear this mark. The press
    /// opens the session, the same route as the notification's "Open session" action, and the
    /// tooltip says what to do there.
    private func sessionMark(_ session: LoginHealthSession) -> some View {
        let title = "Session needs sign-in"
        let when = AppLocale.shortDateTime(session.failedAt)
        let detail = session.directory.map { URL(fileURLWithPath: $0).lastPathComponent }
            .map { String(format: L("The session in %1$@ got a sign-in error at %2$@. Open it and send a message, or run /login."), $0, when) }
            ?? String(format: L("A session on this account got a sign-in error at %@. Open it and send a message, or run /login."), when)
        return Button {
            health.openSession(session.id)
        } label: {
            mark(title, icon: "person.crop.circle.badge.exclamationmark", color: TallyColor.critical)
        }
        .buttonStyle(.plain)
        .tallyTooltipAroundControl(owner, detail: [L(title), detail].joined(separator: "\n"))
    }

    private func mark(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: compact ? 9 : 10))
            if !compact { Text(L(title)).lineLimit(1) }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, compact ? 0 : 5).padding(.vertical, 1)
        .background(Capsule().fill(color.opacity(compact ? 0 : 0.15)))
        .fixedSize()
        .contentShape(Rectangle())
        .accessibilityLabel(L(title))
    }
}
