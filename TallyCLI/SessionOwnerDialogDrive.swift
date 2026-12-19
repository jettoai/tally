import Foundation

// PRESSING "COPY TO <ACCOUNT> AND CONTINUE" FOR THE USER (B-5936, write exception 10 in NORTH_STAR).
// This header is that exception's contract.
//
// WHAT IT ANSWERS. After Tally puts a conversation on another account, Claude Code 2.1.333 can
// stop it on "This session belongs to another account" (SessionOwnerDialog.swift) until somebody
// picks Copy and then Continue. On 2026-12-01 eighteen windows waited there for up to 25 minutes.
//
// THE SWITCH. `OwnerCopySettings.autoCopy`, ON BY DEFAULT (Albert, 2026-12-08: "it should be automatic,
// not the user's choice"), but pressed only when it is on AND `noticeShown` (`mayPress`): the app says
// the one-time notice on a launch (OwnerCopyNotice) that the conversation's history and the files Claude
// read are copied to the target account (shared into its organization when that is a different one)
// and that every move leaves one more full transcript, and Keep on / Turn off there writes
// `noticeShown`. A machine with no file, or none yet told, is never pressed for. An explicit
// `autoCopy: false` in the file is respected and gets no notice. Off, or not yet told, nothing here
// runs and the dialog is only held on and put on the record (SessionOwnerDialogWatch.swift).
//
// WHEN, all of these at once (`ownerCopyAllowed`, then the screen in `driveOwnerCopy`):
//   - this child is one a Tally supervisor started that resumes a conversation (`--resume <id>`:
//     a handoff, a reload, a `tally restart`, or a launch Tally's pick landed on an account), no more
//     than `ownerCopyWindow` after that launch. Who typed the command is not asked, because Tally
//     chose the account and the conversation. A plain `claude` not launched through Tally has no
//     supervisor and is out of scope;
//   - the keyboard is idle (`keyboardIdle`): somebody typing is somebody who can press it;
//   - the screen IS, word for word, the dialog this move should be looking at (`ownerDialogProof`,
//     SessionOwnerDialogProof.swift): the title, `Started as`, `Logged in as` / `Using`, the rows and the
//     footer, with the move's target after `Logged in as` / `Using` and in the `Copy to <target> and
//     continue` row, and `Started as` the placeholder `another account` (what Claude Code printed on
//     12-01, when it had no name for the source) or the source account's own address, whole on its
//     line with the login row right under it. Any other named account, an address that wrapped or was
//     cut, a word Claude Code changed, stops the walk before the first key, a handoff's included;
//   - the two accounts are named by their addresses, read from each config home's `.claude.json`,
//     the field `oauthAccount.emailAddress` and nothing else (`claudeSignedInEmail`), and only when
//     the switch is on. An address that cannot be read is a stop, never a guess.
//
// NO VALUE IS READ OFF THE SCREEN. Nothing in this file or in `ownerDialogProof` takes an address, a
// label's value or a row's text from the screen and compares it afterwards: a value read from a wrapped
// or cut line looks whole and is not (the 12-08 reviews found that three times, one field at a time).
// The screen is only compared against what the move already knows, and the walk reads the stage, the
// rows and the cursor the proof hands back.
//
// HOW. The shape of SessionModelPick.swift: the screen through `tmux capture-pane`, keys through
// TIOCSTI one key at a time, the screen read again before every key. The cursor is walked, not
// counted: at most `ownerCopyStepLimit` cursor keys per stage, and Return only after a fresh read
// shows the cursor on the row wanted (and, on the confirmation, the target account still named).
// The confirmation refuses keys for its first 500ms (`armAfterMs`, 2.1.333), so nothing is pressed
// there until `ownerCopyArmDelay` after it was first seen, and a key it still dropped is simply seen
// not to have moved the cursor. Done when the dialog is gone and `Copied to` is on screen. The whole
// walk is bounded by `ownerCopyLimit`.
//
// NEVER ESC. On the first stage Esc is Exit, which ends the session; this file holds no Esc byte at
// all, so it cannot send one, not even half of an arrow whose second byte was refused: the cursor is
// moved with ctrl+n / ctrl+p, one byte each, which 2.1.333 binds in its Select context next to Down
// and Up (`select:next` / `select:previous`, not blocked by `disablePrintableKeybindings`). Any
// anchor that does not match stops the walk where it is, the reason is logged
// (`owner-dialog-copy-skipped reason=<word>`), it is NOT retried, and the 60-second record of
// SessionOwnerDialogWatch.swift is what tells a person.

private let keyDown: [UInt8] = [0x0E]  // ctrl+n
private let keyUp: [UInt8] = [0x10]  // ctrl+p
private let keyEnter: [UInt8] = [13]

/// How long after a Tally relaunch the dialog may be pressed for.
let ownerCopyWindow: TimeInterval = 120
/// The whole walk, first read to the receipt.
let ownerCopyLimit: TimeInterval = 20
/// Cursor keys per stage: the first stage has three rows at most.
let ownerCopyStepLimit = 4
/// After the confirmation is first seen: its 500ms key refusal and a margin.
let ownerCopyArmDelay: TimeInterval = 0.7
/// How long one key's redraw is waited for.
let ownerCopyRedrawWait: TimeInterval = 1
let ownerCopyPollGap: TimeInterval = 0.06

/// Why a walk stopped without copying. Fixed words, for the log.
enum OwnerCopySkip: String, Error, Equatable {
    case unreadable = "screen-unreadable"
    case notDialog = "no-dialog"
    case target = "target-mismatch"
    case source = "source-mismatch"
    case noCopy = "no-copy-row"
    case shape = "unknown-shape"
    case cursor = "cursor-not-reached"
    case confirm = "no-confirmation"
    case keys = "keys-refused"
    case receipt = "no-receipt"
    case timeout
}

extension OwnerCopySkip {
    /// The word for what the Rust reader stopped on (rust/crates/ffi/src/uniffi_ownerdialog.rs). No
    /// `default`: a case added there does not compile until it has a word here.
    init(_ skip: FfiOwnerSkip) {
        switch skip {
        case .notDialog: self = .notDialog
        case .target: self = .target
        case .source: self = .source
        case .noCopy: self = .noCopy
        case .shape: self = .shape
        case .cursor: self = .cursor
        case .unreadable: self = .unreadable
        }
    }
}

enum OwnerCopyOutcome: Equatable {
    case copied
    case skipped(OwnerCopySkip)
}

/// The accounts a move was between, as the dialog names them (`oauthAccount.emailAddress`).
struct OwnerCopyAccounts: Equatable {
    let from: String?
    let to: String
}

/// Everything about this child that is not on the screen. `move` is non-nil for any child that
/// resumes a conversation (`ownerDialogMove`).
func ownerCopyAllowed(enabled: Bool, move: OwnerDialogMove?, launchedAt: Date, now: Date,
                      keyboardIdle: Bool) -> Bool {
    enabled && move != nil && keyboardIdle && now.timeIntervalSince(launchedAt) <= ownerCopyWindow
}

/// Walk the dialog to Copy, then the confirmation to Continue. Everything outside is injected so a
/// suite can drive it against a fake dialog with no terminal and no clock.
func driveOwnerCopy(accounts: OwnerCopyAccounts, capture: () -> String?, push: (UInt8) -> Bool,
                    sleep: (TimeInterval) -> Void, now: () -> Date) -> OwnerCopyOutcome {
    let deadline = now().addingTimeInterval(ownerCopyLimit)
    func read() -> OwnerDialogReading? {
        capture().map { ownerDialogProof($0, accounts: accounts) }
    }
    func press(_ key: [UInt8]) -> Bool {
        pressUnrequestedKey(key, gap: sessionInputByteGap, push: push, permit: unrequestedWritePermit(), sleep: sleep)
    }
    /// Read until `accept` likes the screen or `timeout` passes; the last reading either way.
    func wait(_ timeout: TimeInterval, _ accept: (OwnerDialogReading) -> Bool) -> OwnerDialogReading? {
        let stop = min(now().addingTimeInterval(timeout), deadline)
        var last: OwnerDialogReading?
        while true {
            if let reading = read() { last = reading; if accept(reading) { return reading } }
            guard now() < stop else { return last }
            sleep(ownerCopyPollGap)
        }
    }
    /// Walk the cursor of `stage` to `row`, one cursor key per fresh read. nil when it is there.
    func walk(to row: OwnerDialogScreen.Row, stage: OwnerDialogScreen.Stage) -> OwnerCopySkip? {
        for _ in 0 ... ownerCopyStepLimit {
            guard now() < deadline else { return .timeout }
            guard let reading = read() else { return .unreadable }
            // Every read is a whole proof, the confirmation's target included, so the Return after it
            // is never pressed on a reading that was not checked.
            let proof: OwnerDialogProof
            switch reading {
            case .failure(let skip): return skip
            case .success(let shown): proof = shown
            }
            guard proof.stage == stage else { return .notDialog }
            guard let at = proof.rows.firstIndex(of: proof.cursor),
                  let goal = proof.rows.firstIndex(of: row) else { return .cursor }
            if at == goal { return nil }
            guard press(goal > at ? keyDown : keyUp) else { return .keys }
            // A failed proof is a redraw caught half way, not a finished one: keep reading until the
            // window ends, and the next read above stops the walk if the screen is still wrong.
            _ = wait(ownerCopyRedrawWait) {
                guard case .success(let redrawn) = $0 else { return false }
                return redrawn.cursor != proof.cursor || redrawn.stage != stage
            }
        }
        return .cursor
    }

    guard let first = read() else { return .skipped(.unreadable) }
    switch first {
    case .failure(let skip): return .skipped(skip)
    case .success(let proof): if proof.stage != .ask { return .skipped(.notDialog) }
    }
    if let skip = walk(to: .copy, stage: .ask) { return .skipped(skip) }
    // Return only on a read that still shows the cursor on Copy (`walk` returned on one).
    guard press(keyEnter) else { return .skipped(.keys) }
    let shown = wait(ownerCopyRedrawWait * 3, { (try? $0.get())?.stage == .confirm })
    guard case .success? = shown else {
        // The last screen seen says why it was not the confirmation, unless it was no dialog at all.
        if case .failure(let skip)? = shown, skip != .notDialog { return .skipped(skip) }
        return .skipped(.confirm)
    }
    sleep(ownerCopyArmDelay)
    if let skip = walk(to: .confirm, stage: .confirm) { return .skipped(skip) }
    guard press(keyEnter) else { return .skipped(.keys) }
    let receipt = wait(ownerCopyRedrawWait * 3) { $0 == .failure(.notDialog) }
    guard receipt == .failure(.notDialog), let text = capture(), text.contains("Copied to") else {
        return .skipped(.receipt)
    }
    return .copied
}
