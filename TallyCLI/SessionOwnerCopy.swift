import Foundation

// The supervisor's side of pressing Copy for the user (B-5936): who it is pressed for, the record it
// leaves, and the real terminal. The contract and the walk are SessionOwnerDialogDrive.swift.

/// The address a config home is signed in as (`oauthAccount.emailAddress` in its `.claude.json`),
/// which is the name the dialog prints. Only that one field is taken, and it is never logged; nil
/// when unreadable.
func claudeSignedInEmail(home: String) -> String? {
    let file = claudeStateFile(forConfigDir: URL(fileURLWithPath: home))
    guard let data = try? Data(contentsOf: file),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let account = object["oauthAccount"] as? [String: Any],
          let email = account["emailAddress"] as? String, !email.isEmpty else { return nil }
    return email
}

/// `input=owner-dialog-copied` / `input=owner-dialog-copy-skipped reason=<word>`: fixed words, the
/// conversation's first eight characters and the target's account label.
func ownerCopyLine(_ outcome: OwnerCopyOutcome, move: OwnerDialogMove, pid: String, now: Date) -> String {
    let what: String
    switch outcome {
    case .copied: what = "owner-dialog-copied"
    case .skipped(let why): what = "owner-dialog-copy-skipped reason=\(why.rawValue)"
    }
    return restartWakeLogLine(pid: pid, outcome: what,
                              fields: "conversation=\(move.conversation.prefix(8)) target=\(move.to)", now: now)
}

/// One tick: once per child, the first tick the watch has the dialog in sight, if this child may be
/// pressed for at all. Nil when nothing was tried. Never retried: `tried` stays set either way.
@discardableResult
func applyOwnerCopy(tried: inout Bool, watch: OwnerDialogWatch, enabled: () -> Bool, now: Date,
                    keyboardIdle: Bool, pid: String, log: URL = sessionInputLog, handoffLog: URL,
                    email: (String) -> String? = claudeSignedInEmail(home:),
                    drive: (OwnerCopyAccounts) -> OwnerCopyOutcome) -> OwnerCopyOutcome? {
    guard !tried, watch.seenAt != nil, let move = watch.move,
          ownerCopyAllowed(enabled: enabled(), move: move, launchedAt: watch.launchedAt, now: now,
                           keyboardIdle: keyboardIdle) else { return nil }
    tried = true
    let outcome = move.toHome.flatMap(email)
        .map { drive(OwnerCopyAccounts(from: move.fromHome.flatMap(email), to: $0)) } ?? .skipped(.target)
    let line = ownerCopyLine(outcome, move: move, pid: pid, now: now)
    appendSessionInputLine(line, to: log)
    appendHandoffLine(line, to: handoffLog)
    return outcome
}

/// Production wiring: this supervisor's tmux pane, its controlling terminal, the real clock.
func runOwnerCopy(_ accounts: OwnerCopyAccounts) -> OwnerCopyOutcome {
    guard case .text = tmuxPaneCapture() else { return .skipped(.unreadable) }
    let fd = open("/dev/tty", O_RDWR)
    guard fd >= 0 else { return .skipped(.keys) }
    defer { close(fd) }
    return driveOwnerCopy(
        accounts: accounts, capture: { tmuxPaneCapture().text },
        push: { TtyInjectSink.inject(fd, $0) },
        sleep: { usleep(useconds_t($0 * 1_000_000)) }, now: Date.init)
}
