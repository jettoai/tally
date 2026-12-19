import SwiftUI

/// The panel's invitation to put `tally` on the PATH: one dismissible card under the accounts. "Set
/// Up" opens the small install window; the cross is the only other way it goes away for good.
struct TallyCommandInviteCard: View {
    let copy: PanelHints.InviteCopy
    let onSetUp: () -> Void
    let onDismiss: () -> Void

    private var title: String {
        switch copy {
        case .claude: return L("Start Claude on the account with room")
        case .codex: return L("Start Codex on the account with room")
        case .both: return L("Start each session on the account with room")
        }
    }

    private var detail: String {
        switch copy {
        case .claude: return L("Type `tally claude` instead of `claude` and Tally picks the account.")
        case .codex: return L("Type `tally codex` instead of `codex` and Tally picks the account.")
        case .both: return L("Type `tally claude` or `tally codex` and Tally picks the account.")
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PanelHintGlyph(diameter: 28) {
                Text(verbatim: ">_").font(.system(size: 12, weight: .bold, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                HintText.withCode(detail, size: 12.5)
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L("Set Up"), action: onSetUp)
                .buttonStyle(PanelHintButtonStyle(fontSize: 13))
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("Dismiss"))
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .modifier(CommandCardStyle())
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }
}
