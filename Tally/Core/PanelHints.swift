import Foundation

// The panel's one-time nudge (B-3784), kept free of SwiftUI so tests/panelhints can compile it
// alone: the invite to the `tally` command. The views and the small install window only ask these
// questions.

enum PanelHints {
    /// UserDefaults keys. None of them is a secret.
    static let opensKey = "panelOpensWithData"
    static let inviteDismissedKey = "tallyInviteDismissed"

    /// The invite waits for this many panel openings that had data, so it never lands on the very
    /// first look at the panel.
    static let invitePanelOpens = 2

    /// Whether one panel appearance counts toward the invite: there are accounts and at least one
    /// has a reading. An empty or still-loading panel is not an opening anyone learned from.
    static func countsAsOpen(hasAccounts: Bool, anyReading: Bool) -> Bool {
        hasAccounts && anyReading
    }

    /// Which words the invite and the small install window use, from the providers the Mac has
    /// accounts for. `nil` means no Claude and no Codex account: nothing to start, so nothing to invite.
    enum InviteCopy: Equatable {
        case claude, codex, both

        /// The `tally` lines the command runs: one per provider, Claude first.
        var commands: [String] {
            switch self {
            case .claude: return ["tally claude"]
            case .codex: return ["tally codex"]
            case .both: return ["tally claude", "tally codex"]
            }
        }
    }

    static func inviteCopy(hasClaude: Bool, hasCodex: Bool) -> InviteCopy? {
        switch (hasClaude, hasCodex) {
        case (true, true): return .both
        case (true, false): return .claude
        case (false, true): return .codex
        case (false, false): return nil
        }
    }

    /// The invite card. `opensAtAppear` is read ONCE when the panel appears, so the opening that
    /// counts itself does not pop the card in under the cursor. Only the absent state counts:
    /// a link (ours or a package manager's) or a file of someone else's means there is nothing to invite. The copy names the provider's command, so a Claude or a Codex
    /// account has to exist.
    static func showsInvite(opensAtAppear: Int, dismissed: Bool,
                            commandAbsent: Bool, hasClaude: Bool, hasCodex: Bool) -> Bool {
        opensAtAppear >= invitePanelOpens && !dismissed
            && commandAbsent && inviteCopy(hasClaude: hasClaude, hasCodex: hasCodex) != nil
    }

    /// The preview flag's value: whether a held capture shows the invite or nothing (`-TallyPanelHintPreview`).
    enum Preview: Equatable { case invite, off }
    static func preview(named name: String?) -> Preview? {
        switch name?.lowercased() {
        case "invite": return .invite
        case "off": return .off
        default: return nil
        }
    }
}

/// The screens of the small "Add the tally command" window.
enum TallyCommandScreen: Equatable {
    case confirm
    /// The install is running, possibly behind the administrator password window.
    case installing
    case done
    case failed(TallyCommandFailure)

    /// `-TallyCommandPreview <name>`: a held screen, buttons only walk between screens.
    static func preview(named name: String?) -> TallyCommandScreen? {
        switch name?.lowercased() {
        case "confirm": return .confirm
        case "done": return .done
        case "failed-cancelled": return .failed(.cancelled)
        case "failed": return .failed(.other)
        case "failed-foreign": return .failed(.foreignFile)
        case "failed-unavailable": return .failed(.unavailable)
        default: return nil
        }
    }
}

enum TallyCommandFailure: Equatable {
    /// The password prompt was dismissed: nothing was written.
    case cancelled
    /// A file of somebody else's sits at the link path. The install refused to replace it.
    case foreignFile
    /// This build (Dev, build tree, translocated) is not allowed to install anything.
    case unavailable
    /// Anything else that left the command uninstalled.
    case other

    /// The "Run it yourself in Terminal" line is a `sudo ln -sf`: it would replace the foreign
    /// file, or point the link at a build that must not be linked. Only the other two may offer it.
    var allowsManualCommand: Bool { self == .cancelled || self == .other }

    /// The same two questions the copy action asks again right before it puts the line on the clipboard.
    static func manualCommandAllowed(foreignFile: Bool, unshipped: Bool) -> Bool {
        !foreignFile && !unshipped
    }

    /// `cancelledMessage` is what the install itself reports for a dismissed password prompt
    /// (`IntegrationsStore.cliInstallMessage(.cancelled, ...)`), so the two sentences come from the
    /// one outcome instead of this reading the message's words. `foreignFile` and `unshipped` are read
    /// from the disk and the build, and outrank the message: they are the reasons nothing was written.
    static func classify(lastError: String?, cancelledMessage: String?,
                         foreignFile: Bool, unshipped: Bool) -> TallyCommandFailure {
        if unshipped { return .unavailable }
        if foreignFile { return .foreignFile }
        guard let lastError, let cancelledMessage, lastError == cancelledMessage else { return .other }
        return .cancelled
    }
}
