import Foundation

// THE PRESS READS THE OWNERSHIP DIALOG BY PROVING IT, NOT BY PARSING IT (B-5936#owner-source-wrap).
//
// The reading is Rust: rust/crates/owner-dialog/src/proof.rs, where rules R1 to R6 and the reasons
// for them are written. This file keeps what the Swift callers hold (the result types) and the call.
// `ownerDialogProof` takes no value off the screen; the lenient reader (SessionOwnerDialog.swift)
// answers "is it there" for the gates, this is the only reader that may decide a press.

/// What one screen proves about the ownership dialog for one move. It never carries text read off the
/// screen: only which of the expected drawings matched, and which row the cursor is on.
struct OwnerDialogProof: Equatable {
    let stage: OwnerDialogScreen.Stage
    let rows: [OwnerDialogScreen.Row]
    let cursor: OwnerDialogScreen.Row

    static func ask(rows: [OwnerDialogScreen.Row], cursor: OwnerDialogScreen.Row) -> Self {
        Self(stage: .ask, rows: rows, cursor: cursor)
    }
    static func confirm(rows: [OwnerDialogScreen.Row], cursor: OwnerDialogScreen.Row) -> Self {
        Self(stage: .confirm, rows: rows, cursor: cursor)
    }
}

typealias OwnerDialogReading = Result<OwnerDialogProof, OwnerCopySkip>

extension OwnerDialogScreen.Row {
    init(_ row: FfiOwnerRow) {
        switch row {
        case .exit: self = .exit
        case .login: self = .login
        case .copy: self = .copy
        case .confirm: self = .confirm
        case .back: self = .back
        }
    }
}

/// Whether this screen is, word for word, the dialog this move should be looking at, and where its cursor
/// is. `.failure` carries the reason word the walk stops with.
func ownerDialogProof(_ text: String, accounts: OwnerCopyAccounts) -> OwnerDialogReading {
    let reading: OwnerDialogReading
    switch ownerDialogReadProof(text: text, to: accounts.to, from: accounts.from) {
    case .proved(let proof):
        reading = .success(OwnerDialogProof(stage: .init(proof.stage), rows: proof.rows.map(OwnerDialogScreen.Row.init),
                                            cursor: .init(proof.cursor)))
    case .skipped(let reason):
        reading = .failure(OwnerCopySkip(reason))
    }
    #if TALLY_OWNER_DIFF
    OwnerDiff.proof(text, accounts: accounts, got: reading)
    #endif
    return reading
}
