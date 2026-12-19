import Foundation

// The panel's one-time nudge: when the tally-command invite shows, what
// counts as an opening, how a failed install is worded. Pure checks against PanelHints.swift, plus
// source locks for the gates a type check cannot see.

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

// MARK: what counts as an opening

expect(PanelHints.countsAsOpen(hasAccounts: true, anyReading: true), "an opening with a reading counts")
expect(!PanelHints.countsAsOpen(hasAccounts: true, anyReading: false), "accounts still loading do not count")
expect(!PanelHints.countsAsOpen(hasAccounts: false, anyReading: true), "no accounts do not count")
expect(!PanelHints.countsAsOpen(hasAccounts: false, anyReading: false), "an empty panel does not count")

// MARK: the invite, each entry condition flipped once from an all-true base

func invite(opens: Int = 2, dismissed: Bool = false, absent: Bool = true,
            claude: Bool = true, codex: Bool = false) -> Bool {
    PanelHints.showsInvite(opensAtAppear: opens, dismissed: dismissed,
                           commandAbsent: absent, hasClaude: claude, hasCodex: codex)
}
expect(invite(), "the second opening with data invites")
expect(!invite(opens: 1), "the first opening never invites")
expect(invite(opens: 9), "later openings still invite")
expect(!invite(dismissed: true), "the cross ends the invite for good")
expect(!invite(absent: false), "a command already on the PATH (link or someone else's file) is not invited")
expect(invite(claude: false, codex: true), "a Codex-only Mac is invited")
expect(invite(claude: true, codex: true), "a Mac with both kinds is invited")
expect(!invite(claude: false, codex: false), "no account of either kind is not invited")
expect(!invite(absent: false, claude: false, codex: true), "a Codex-only Mac with the command already there is not invited either")
expect(PanelHints.invitePanelOpens == 2, "the invite waits for two openings with data")

// MARK: which words the invite and the window use

expect(PanelHints.inviteCopy(hasClaude: true, hasCodex: false) == .claude
        && PanelHints.inviteCopy(hasClaude: false, hasCodex: true) == .codex
        && PanelHints.inviteCopy(hasClaude: true, hasCodex: true) == .both
        && PanelHints.inviteCopy(hasClaude: false, hasCodex: false) == nil,
       "the words follow the providers the Mac has accounts for")
expect(PanelHints.InviteCopy.claude.commands == ["tally claude"]
        && PanelHints.InviteCopy.codex.commands == ["tally codex"]
        && PanelHints.InviteCopy.both.commands == ["tally claude", "tally codex"],
       "each wording runs its own providers' commands, Claude first")

// MARK: the preview flags

expect(PanelHints.preview(named: "INVITE") == .invite && PanelHints.preview(named: "hint") == nil,
       "the preview flag names the invite case-insensitively, and the removed first hint no longer")
expect(PanelHints.preview(named: nil) == nil && PanelHints.preview(named: "YES") == nil
        && PanelHints.preview(named: "") == nil, "no value, or one that names nothing, holds nothing")
expect(PanelHints.preview(named: "off") == .off && PanelHints.preview(named: "OFF") == .off,
       "the off value holds a panel with no invite")
expect(TallyCommandScreen.preview(named: "confirm") == .confirm
        && TallyCommandScreen.preview(named: "done") == .done
        && TallyCommandScreen.preview(named: "failed-cancelled") == .failed(.cancelled)
        && TallyCommandScreen.preview(named: "failed") == .failed(.other)
        && TallyCommandScreen.preview(named: "failed-foreign") == .failed(.foreignFile)
        && TallyCommandScreen.preview(named: "failed-unavailable") == .failed(.unavailable),
       "all six window screens can be held")
expect(TallyCommandScreen.preview(named: nil) == nil && TallyCommandScreen.preview(named: "installing") == nil,
       "no value, or the transient screen, holds nothing")

// MARK: the failure wording follows the install's own outcome

let cancelled = "The command line tool was not installed because the administrator password request was cancelled."
func classify(_ message: String?, cancelledMessage: String? = cancelled,
              foreign: Bool = false, unshipped: Bool = false) -> TallyCommandFailure {
    TallyCommandFailure.classify(lastError: message, cancelledMessage: cancelledMessage,
                                 foreignFile: foreign, unshipped: unshipped)
}
expect(classify(cancelled) == .cancelled, "the message the cancelled outcome produces is the cancelled screen")
expect(classify("could not link") == .other, "any other message is the generic failure")
expect(classify(nil) == .other, "no message at all is still a failure, never a silent success")
expect(classify(cancelled, cancelledMessage: nil) == .other, "an outcome that cannot be worded cannot be called a cancel")
expect(classify("could not link", foreign: true) == .foreignFile
        && classify(cancelled, foreign: true) == .foreignFile,
       "a file of somebody else's at the link path is its own failure, whatever the message says")
expect(classify("Integrations are managed by the installed release app.", unshipped: true) == .unavailable
        && classify(nil, foreign: true, unshipped: true) == .unavailable,
       "a build that may not install is its own failure")

// MARK: only two failures may hand out the sudo line

expect(TallyCommandFailure.cancelled.allowsManualCommand && TallyCommandFailure.other.allowsManualCommand,
       "a cancel and a generic failure still offer the line to run in Terminal")
expect(!TallyCommandFailure.foreignFile.allowsManualCommand && !TallyCommandFailure.unavailable.allowsManualCommand,
       "a foreign file and an unshipped build never offer it")
expect(TallyCommandFailure.manualCommandAllowed(foreignFile: false, unshipped: false)
        && !TallyCommandFailure.manualCommandAllowed(foreignFile: true, unshipped: false)
        && !TallyCommandFailure.manualCommandAllowed(foreignFile: false, unshipped: true)
        && !TallyCommandFailure.manualCommandAllowed(foreignFile: true, unshipped: true),
       "the copy action's own check refuses on either reason")

// MARK: gates and orderings a type check cannot see

func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
let bubble = source("Tally/Views/PanelHintBubble.swift")
expect(bubble.contains("private let persists = !DemoUsage.isActive && PanelHintMemory.preview == nil"),
       "demo data and a held preview never write the real defaults")
expect(bubble.contains("guard BuildVariant.isDev || DemoUsage.isActive else { return nil }"),
       "the hint preview flag is read only through the Dev-or-demo gate")
let root = source("Tally/Views/PopoverRootView.swift")
expect(root.contains("PanelHintsSection(store: store"), "the panel hosts the nudges")
expect(!bubble.contains("markSeen") && !bubble.contains("PanelHintBubbleOverlay") && !bubble.contains("PanelHintTargetKey")
        && !root.contains("PanelHintTargetKey") && !root.contains("PanelHintBubbleOverlay")
        && !source("Tally/Core/PanelHints.swift").contains("panelHintSeen"),
       "the removed first hint (What's left, per account) leaves no bubble, anchor or seen flag behind")
let invite = source("Tally/Views/TallyCommandInviteCard.swift")
expect(invite.contains("case .codex: return L(\"Start Codex on the account with room\")")
        && invite.contains("case .both: return L(\"Start each session on the account with room\")")
        && !invite.contains("Text(L(\"Start Claude on the account with room\"))"),
       "the card's title and line follow the accounts, not Claude alone")
expect(bubble.contains("store.hasAccount(of: \"codex\")") && bubble.contains("copy: copy")
        && !bubble.contains("hasClaudeAccount"),
       "the panel hands the card the Codex check and the words it chose")
expect(!bubble.contains("systemBlue") && !invite.contains("systemBlue") && !invite.contains(".borderedProminent"),
       "the invite is not drawn in the system blue")

if let scrollEnd = root.range(of: "accountPoolTitle"),
   let section = root.range(of: "PanelHintsSection(store: store") {
    let after = root[section.upperBound...]
    expect(scrollEnd.upperBound < section.lowerBound
            && after.prefix(200).contains(".fixedSize(horizontal: false, vertical: true)")
            && !root.contains("PanelHintsSection(store: store, width:"),
           "the invite is held under the scroll view at its own height, so a capped panel cannot scroll it away")
} else { expect(false, "the invite is held under the scroll view at its own height, so a capped panel cannot scroll it away") }
let controller = source("Tally/MenuBar/TallyCommandWindowController.swift")
expect(controller.contains("BuildVariant.isDev || DemoUsage.isActive")
        && controller.components(separatedBy: "flagsHonoured").count >= 3,
       "the command window's preview flag is read only through the Dev-or-demo gate")
let store = source("Tally/Stores/TallyCommandStore.swift")
let commandView = source("Tally/Views/TallyCommandView.swift")
expect(!store.contains("runCommand") && !commandView.contains("runCommand")
        && commandView.contains("ForEach(store.copy.commands") && store.contains("copy.commands[0]"),
       "the window's command rows and the Copy and Open Terminal line come from the chosen words")
expect(store.contains("given ?? UsageStore.shared.inviteCopy ?? .claude"),
       "a window opened with no words of its own reads the accounts live, and falls back to Claude")
expect(store.contains("IntegrationsStore.cliInstallMessage(.cancelled"),
       "the cancelled screen is decided against the install's own cancelled message")
expect(store.contains("guard preview == nil"), "a held preview touches no clipboard and no Terminal")
if let manual = store.range(of: "func copyManualInstallAndOpenTerminal()"),
   let guardAt = store.range(of: "guard TallyCommandFailure.manualCommandAllowed(foreignFile: IntegrationsStore.detectCLIToolPresence() == .foreignFile,\n                                                       unshipped: BuildVariant.isUnshipped)"),
   let copyAt = store.range(of: "Self.copy(IntegrationsStore.manualInstallCommand") {
    expect(manual.lowerBound < guardAt.lowerBound && guardAt.lowerBound < copyAt.lowerBound,
           "the manual line re-asks the disk and the build before it reaches the clipboard")
} else { expect(false, "the manual line re-asks the disk and the build before it reaches the clipboard") }

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
