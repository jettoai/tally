import Foundation

// CLAUDE CODE'S "THIS SESSION BELONGS TO ANOTHER ACCOUNT" DIALOG, read off the screen (B-5936).
//
// Where the words come from (Claude Code 2.1.333, `ClaudeCode.app/Contents/MacOS/claude`, byte
// offsets into that binary):
//   - `function Tye(h)` at 354206541 draws it. Title `This session belongs to another ${differsBy}`
//     (`account` or `organization`); `Started as    ` then the source (`another account` when it
//     has none); `Logged in as  ` when `canChangeLogin`, else `Using         `, then the login.
//   - Rows, in this order: `Exit Claude Code` (value exit), `Change login` (only with
//     `canChangeLogin`), `Copy to ${now} and continue` (only with `canCopy` and not `kept`). The
//     list has no index keys, ignores printable keys, and starts on Exit. Footer
//     `Enter to confirm · Esc to exit` (from 2.1.341 in lower case, `enter to confirm · esc to exit`;
//     both readers fold the case); Esc is Exit.
//   - Picking Copy opens a confirmation: `Copy this session to ${now}?`, body `Continuing this
//     conversation in a new account shares its history, including the files that Claude read, with
//     that account.`, choices `Continue` and `Go Back`, focus on Go Back, keys refused for 500ms.
//   - Shown by `Iye.check()` (about 354220371) behind the server flag `tengu_serene_hammock`
//     (2.1.332: `tengu_ticklish_moon`), so it can appear or vanish with no release.
//
// Why it matters here: the dialog takes the composer's place and Return picks the row under the
// cursor, which starts on Exit. A line Tally types into it ends the session. So it is a menu to
// every writer (`sessionScreenMenuMark`), on its own words rather than on the flag's name.
//
// The reading itself is Rust (rust/crates/owner-dialog, src/lenient.rs: where it reads, how a wrapped
// pane still reads). This file keeps the types and the call.
//
// THIS FILE ONLY ANSWERS "IS IT THERE, AND WHICH STAGE". It is the lenient reader, for the two readers
// whose failure direction is to hold on too much (the screen gates and the 60-second record), so it
// tolerates a wrapped or reflowed pane on purpose. It returns no text read off the screen: no account,
// no row, no cursor. A reader that acts on the dialog (the press, SessionOwnerDialogProof.swift) never
// takes a value from here; it proves the screen equals what this move should draw.

/// The fixed word the screen gates and the log carry for this dialog, never screen text.
let ownerDialogMark = "owner-dialog"

/// Which of the two stages is on this screen. Nothing else: see the head.
struct OwnerDialogScreen: Equatable {
    enum Stage: String { case ask, confirm }
    /// The choices drawn, named by what the press walks to (SessionOwnerDialogProof.swift).
    enum Row: String { case exit, login, copy, confirm, back }
    let stage: Stage
}

extension OwnerDialogScreen.Stage {
    init(_ stage: FfiOwnerStage) {
        switch stage {
        case .ask: self = .ask
        case .confirm: self = .confirm
        }
    }
}

/// The ownership dialog on this screen, either stage, or nil.
func ownerDialogScreen(_ text: String) -> OwnerDialogScreen? {
    let read = ownerDialogReadStage(text: text).map { OwnerDialogScreen(stage: .init($0)) }
    #if TALLY_OWNER_DIFF
    OwnerDiff.lenient(text, got: read)
    #endif
    return read
}

/// Whether the ownership dialog is in front of the composer on this screen.
func ownerDialogPresent(_ text: String) -> Bool { ownerDialogScreen(text) != nil }
