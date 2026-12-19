import Foundation

// B-5936 part 2: pressing Copy, then Continue, in Claude Code 2.1.333's ownership dialog, against a
// fake of the two components that draw it (`_t` and `qr`, SessionOwnerDialog.swift's head): Down and
// Up, and ctrl+n and ctrl+p (the Select context binds both), move the cursor, Return picks the row under it, a lone Esc is Exit on the first stage and Go
// Back on the second, and the second stage drops every key for its first 500ms.

private final class FakeOwnerDialog {
    enum Stage { case ask, confirm, copied, exited }
    var stage = Stage.ask
    var rows: [String]
    var cursor: Int
    var confirmRows = ["Continue", "Go Back"]
    var confirmCursor = 1
    var started = "another account"
    /// The narrow-pane drawing: `Started as` on one line, its value on the next.
    var startedOnNextLine = false
    /// A line drawn between `Started as` and `Logged in as`: a wrapped or reflowed tail of the value.
    var startedTail: String?
    var login = "albert6@bigdata.com.tw"
    var armAfter: TimeInterval = 0.5
    var clock: TimeInterval = 0
    var confirmAt: TimeInterval?
    var bytes: [UInt8] = []
    var pending: [UInt8] = []
    var picked: [String] = []
    var dropped = 0
    var unreadable = false
    /// The 1-based byte the terminal refuses, like a TIOCSTI that fails partway.
    var refuseAt: Int?
    var attempts = 0
    /// The account the confirmation names after the next key it takes there.
    var loginAfterConfirmKey: String?
    /// For this long after a cursor key, the first stage still shows the old cursor and a stray line
    /// (a redraw caught half way), then it is drawn whole.
    var residual: TimeInterval = 0
    private var staleCursor: Int?
    private var keyAt: TimeInterval = 0

    init(changeLogin: Bool = true, copy: Bool = true, cursor: Int = 0) {
        rows = ["Exit Claude Code"] + (changeLogin ? ["Change login"] : [])
            + (copy ? ["Copy to albert6@bigdata.com.tw and continue"] : [])
        self.cursor = cursor
    }

    func push(_ byte: UInt8) -> Bool {
        attempts += 1
        if attempts == refuseAt { return false }
        bytes.append(byte)
        pending.append(byte)
        switch pending {
        case [0x1B], [0x1B, 0x5B]: return true      // an escape sequence still arriving
        case [0x1B, 0x5B, 0x42], [0x0E]: key(+1)
        case [0x1B, 0x5B, 0x41], [0x10]: key(-1)
        case [13]: enter()
        default: escape()
        }
        pending = []
        return true
    }
    private func refused() -> Bool {
        guard stage == .confirm, let at = confirmAt, clock - at < armAfter else { return false }
        dropped += 1
        return true
    }
    private func key(_ step: Int) {
        if refused() { return }
        switch stage {
        case .ask:
            staleCursor = cursor
            keyAt = clock
            cursor = max(0, min(rows.count - 1, cursor + step))
        case .confirm:
            confirmCursor = max(0, min(confirmRows.count - 1, confirmCursor + step))
            if let next = loginAfterConfirmKey { login = next }
        default: break
        }
    }
    private func enter() {
        if refused() { return }
        switch stage {
        case .ask:
            picked.append(rows[cursor])
            if rows[cursor].hasPrefix("Copy to") { stage = .confirm; confirmAt = clock }
            else if rows[cursor] == "Exit Claude Code" { stage = .exited }
        case .confirm:
            picked.append(confirmRows[confirmCursor])
            stage = confirmRows[confirmCursor] == "Continue" ? .copied : .ask
        default: break
        }
    }
    private func escape() {
        picked.append("Esc")
        stage = stage == .confirm ? .ask : .exited
    }

    var screen: String? {
        if unreadable { return nil }
        let rule = String(repeating: "─", count: 80)
        let mid = staleCursor != nil && clock - keyAt < residual
        switch stage {
        case .ask:
            return (["⏺ Done.", rule, "  This session belongs to another account"]
                + (startedOnNextLine ? ["  Started as", "                \(started)"]
                                     : ["  Started as    \(started)"])
                + (startedTail.map { ["  \($0)"] } ?? [])
                + ["  Logged in as  \(login)"]
                + rows.enumerated().map { ($0 == (mid ? staleCursor : cursor) ? "  ❯ " : "    ") + $1 }
                + ["  Enter to confirm · Esc to exit"] + (mid ? ["  ⠋"] : [])).joined(separator: "\n")
        case .confirm:
            return (["⏺ Done.", rule, "  Copy this session to \(login)?",
                     "  Continuing this conversation in a new account shares its history, including "
                         + "the files that Claude read, with that account."]
                + confirmRows.enumerated().map { ($0 == confirmCursor ? "  ❯ " : "    ") + $1 })
                .joined(separator: "\n")
        case .copied:
            return ["⏺ Done.", "  ⎿  Copied to \(login). The original stays with the account that "
                        + "started it.", rule, "❯ ", rule].joined(separator: "\n")
        case .exited:
            return "albertliu@host tally % "
        }
    }
    /// Whether any Esc byte went out at all: the drive moves with single-byte keys, so even the
    /// first byte of an arrow is one that a refused second byte would leave on its own.
    var loneEscape: Bool { bytes.contains(0x1B) }
}

private let copyAccounts = OwnerCopyAccounts(from: "albert@example.com", to: "albert6@bigdata.com.tw")

private func drive(_ fake: FakeOwnerDialog, accounts: OwnerCopyAccounts = copyAccounts) -> OwnerCopyOutcome {
    let base = Date(timeIntervalSince1970: 1_764_581_890)
    return driveOwnerCopy(accounts: accounts, capture: { fake.screen }, push: fake.push,
                          sleep: { fake.clock += $0 }, now: { base.addingTimeInterval(fake.clock) })
}

func runOwnerCopyChecks() {
    let plain = FakeOwnerDialog()
    check("owner copy: from Exit, it picks Copy then Continue and reads the receipt",
          drive(plain) == .copied && plain.stage == .copied
              && plain.picked == ["Copy to albert6@bigdata.com.tw and continue", "Continue"])
    check("owner copy: …with no lone Esc anywhere, inside the 20 seconds",
          !plain.loneEscape && plain.clock < ownerCopyLimit)
    check("owner copy: …and nothing pressed on the confirmation before it takes keys",
          plain.dropped == 0)

    for (name, fake) in [("on Change login", FakeOwnerDialog(cursor: 1)),
                         ("already on Copy", FakeOwnerDialog(cursor: 2)),
                         ("on Exit with no Change login row", FakeOwnerDialog(changeLogin: false))] {
        check("owner copy: a cursor starting \(name) still ends on Copy, then Continue",
              drive(fake) == .copied && fake.picked.last == "Continue" && !fake.loneEscape)
    }
    let goBackFirst = FakeOwnerDialog()
    goBackFirst.confirmRows = ["Go Back", "Continue"]
    goBackFirst.confirmCursor = 0
    check("owner copy: a confirmation listing Go Back first is walked down to Continue",
          drive(goBackFirst) == .copied && goBackFirst.picked.last == "Continue")

    let slow = FakeOwnerDialog()
    slow.armAfter = 1.2
    check("owner copy: a confirmation still refusing keys past 700ms drops them, and it tries again",
          drive(slow) == .copied && slow.dropped > 0 && slow.picked.last == "Continue"
              && !slow.loneEscape)

    let redrawing = FakeOwnerDialog()
    redrawing.residual = 0.09
    check("owner copy: a cursor key's redraw caught half way (stale cursor, a stray line) is read again, not given up on",
          drive(redrawing) == .copied && !redrawing.loneEscape)
    let stuck = FakeOwnerDialog()
    stuck.residual = 3600
    check("owner copy: a screen that stays wrong after the key still stops, inside the redraw wait, with no Return",
          drive(stuck) == .skipped(.shape) && !stuck.bytes.contains(13) && stuck.clock < 3 * ownerCopyRedrawWait)

    func stoppedBeforeEnter(_ fake: FakeOwnerDialog) -> Bool {
        !fake.bytes.contains(13) && !fake.loneEscape && fake.picked.isEmpty && fake.stage == .ask
    }
    let other = FakeOwnerDialog()
    other.login = "somebody@else.example"
    check("owner copy: logged in as another account than the move's target: stops before any Return",
          drive(other) == .skipped(.target) && stoppedBeforeEnter(other) && other.bytes.isEmpty)
    let noCopy = FakeOwnerDialog(copy: false)
    check("owner copy: no Copy row: stops before any Return",
          drive(noCopy) == .skipped(.noCopy) && stoppedBeforeEnter(noCopy) && noCopy.bytes.isEmpty)
    let named = FakeOwnerDialog()
    named.started = "stranger@example.com"
    check("owner copy: started as a named account that is not the move's source: stops",
          drive(named) == .skipped(.source) && stoppedBeforeEnter(named))
    let sourceNamed = FakeOwnerDialog()
    sourceNamed.started = "Albert@Example.com"
    check("owner copy: started as the move's own source account goes ahead",
          drive(sourceNamed) == .copied)
    let blind = FakeOwnerDialog()
    blind.unreadable = true
    check("owner copy: an unreadable screen presses nothing",
          drive(blind) == .skipped(.unreadable) && blind.bytes.isEmpty)
    let gone = FakeOwnerDialog()
    gone.stage = .copied
    check("owner copy: no dialog on screen presses nothing",
          drive(gone) == .skipped(.notDialog) && gone.bytes.isEmpty)
    let swapped = FakeOwnerDialog()
    swapped.loginAfterConfirmKey = "other-organization@example.org"
    let swappedOutcome = drive(swapped)
    let afterFirstEnter = swapped.bytes.firstIndex(of: 13).map { swapped.bytes[($0 + 1)...] } ?? []
    check("owner copy: the confirmation changed account while it was walked: stops before the second Return",
          swappedOutcome == .skipped(.target) && !afterFirstEnter.contains(13) && swapped.stage == .confirm
              && swapped.picked == ["Copy to albert6@bigdata.com.tw and continue"])

    // A terminal that refuses byte N, for every N a whole walk sends: what did get through is never Esc.
    let whole = FakeOwnerDialog()
    _ = drive(whole)
    let partial = (1 ... max(1, whole.attempts)).map { n -> FakeOwnerDialog in
        let fake = FakeOwnerDialog()
        fake.refuseAt = n
        _ = drive(fake)
        return fake
    }
    check("owner copy: a terminal refusing byte N of the walk (every N) leaves no Esc and no exit behind",
          whole.attempts > 2 && partial.allSatisfy { !$0.bytes.contains(0x1B) && $0.stage != .exited })

    let source = (try? String(contentsOfFile: "TallyCLI/SessionOwnerDialogDrive.swift", encoding: .utf8)) ?? ""
    check("owner copy: the drive file holds no Esc byte at all",
          !source.isEmpty && !source.lowercased().contains("0x1b") && !source.lowercased().contains("\\u{1b}")
              && !source.lowercased().contains("keyescape"))

    // MARK: - Who may be pressed for

    let launch = Date(timeIntervalSince1970: 1_764_581_890)
    let move = OwnerDialogMove(conversation: "073cce04-cc1a-488f-a210-d28525cf1ef8", from: "albert",
                               to: "albert6")
    check("owner copy: switched off, never",
          !ownerCopyAllowed(enabled: false, move: move, launchedAt: launch,
                            now: launch.addingTimeInterval(20), keyboardIdle: true))
    check("owner copy: no move (a child that resumes no conversation), never",
          !ownerCopyAllowed(enabled: true, move: nil, launchedAt: launch,
                            now: launch.addingTimeInterval(20), keyboardIdle: true))
    check("owner copy: somebody typing, or past 120 seconds after the relaunch, never",
          !ownerCopyAllowed(enabled: true, move: move, launchedAt: launch,
                            now: launch.addingTimeInterval(20), keyboardIdle: false)
              && !ownerCopyAllowed(enabled: true, move: move, launchedAt: launch,
                                   now: launch.addingTimeInterval(121), keyboardIdle: true))
    check("owner copy: switched on, a Tally move, idle keyboard, inside the window",
          ownerCopyAllowed(enabled: true, move: move, launchedAt: launch,
                           now: launch.addingTimeInterval(20), keyboardIdle: true))
}

// MARK: - The 12-01 clock with the switch on: copied within 20 seconds of the dialog

func runOwnerCopyReplayChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-ownercopy-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func count(_ needle: String, in url: URL) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
            .filter { $0.contains(needle) }.count
    }
    let launch = ISO8601DateFormatter().date(from: "2026-12-01T09:38:10Z")!
    let move = OwnerDialogMove(conversation: "073cce04-cc1a-488f-a210-d28525cf1ef8", from: "albert",
                               to: "albert6", fromHome: "/home/.claude3", toHome: "/home/.claude9")
    let addresses = ["/home/.claude3": "albert@example.com", "/home/.claude9": "albert6@bigdata.com.tw"]
    func replay(enabled: Bool, move: OwnerDialogMove? = move, idle: Bool = true)
        -> (input: URL, handoff: URL, fake: FakeOwnerDialog, outcome: OwnerCopyOutcome?, at: Date?) {
        let input = dir.appendingPathComponent("in-\(UUID().uuidString.prefix(6)).log")
        let handoff = dir.appendingPathComponent("ho-\(UUID().uuidString.prefix(6)).log")
        let fake = FakeOwnerDialog()
        var watch = OwnerDialogWatch(move: move, launchedAt: launch)
        var tried = false
        var outcome: OwnerCopyOutcome?
        var at: Date?
        var episode = ScreenMenuEpisode()
        for tick in stride(from: 0.0, through: 90, by: 2) {
            let now = launch.addingTimeInterval(tick)
            let shown = tick >= 16
            let probe = ScreenMenuProbe(capture: {
                .text(shown ? fake.screen ?? "" : "⏺ Resumed.\n" + String(repeating: "─", count: 80) + "\n❯ ")
            }) { settleScreenReading($0, elapsed: $1, episode: &episode, pid: "13793", now: now, log: input) }
            applyOwnerDialogWatch(&watch, waiting: tick >= 3, probe: probe, pid: "13793", now: now,
                                  log: input, handoffLog: handoff)
            if let result = applyOwnerCopy(tried: &tried, watch: watch, enabled: { enabled }, now: now,
                                           keyboardIdle: idle, pid: "13793", log: input,
                                           handoffLog: handoff, email: { addresses[$0] },
                                           drive: { accounts in
                                               let base = now
                                               fake.clock = 0
                                               return driveOwnerCopy(
                                                   accounts: accounts, capture: { fake.screen },
                                                   push: fake.push, sleep: { fake.clock += $0 },
                                                   now: { base.addingTimeInterval(fake.clock) })
                                           }) {
                outcome = result
                at = now.addingTimeInterval(fake.clock)
            }
        }
        return (input, handoff, fake, outcome, at)
    }
    let on = replay(enabled: true)
    let dialogAt = launch.addingTimeInterval(16)
    check("owner copy replay: switched on, the dialog is copied within 20 seconds of showing",
          on.outcome == .copied && on.fake.stage == .copied
              && (on.at.map { $0.timeIntervalSince(dialogAt) <= 20 } ?? false))
    check("owner copy replay: …one owner-dialog-copied line in input.log and in handoff.log",
          count("input=owner-dialog-copied conversation=073cce04 target=albert6", in: on.input) == 1
              && count("input=owner-dialog-copied conversation=073cce04 target=albert6", in: on.handoff) == 1)
    check("owner copy replay: …and no minute-long hold was ever recorded, nor any address",
          count("owner-dialog-held", in: on.input) == 0 && !on.fake.loneEscape
              && count("@", in: on.input) == 0 && count("@", in: on.handoff) == 0)
    let off = replay(enabled: false)
    check("owner copy replay: switched off, nothing is pressed and the minute is recorded as before",
          off.outcome == nil && off.fake.bytes.isEmpty && off.fake.stage == .ask
              && count("owner-dialog-held after=60s", in: off.input) == 1
              && count("owner-dialog-cop", in: off.input) == 0)
    let typing = replay(enabled: true, idle: false)
    check("owner copy replay: somebody typing, nothing is pressed",
          typing.outcome == nil && typing.fake.bytes.isEmpty)
    let unnamed = replay(enabled: true, move: OwnerDialogMove(conversation: move.conversation,
                                                              from: "albert", to: "albert6"))
    let lookups = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    lookups.initialize(to: 0)
    defer { lookups.deallocate() }
    let offLookups = { () -> Int in
        var tried = false
        var watch = OwnerDialogWatch(move: move, launchedAt: launch)
        _ = watch.observe(ownerDialogScreen(FakeOwnerDialog().screen!), now: launch)
        _ = applyOwnerCopy(tried: &tried, watch: watch, enabled: { false }, now: launch, keyboardIdle: true,
                           pid: "13793", log: dir.appendingPathComponent("x.log"),
                           handoffLog: dir.appendingPathComponent("y.log"),
                           email: { lookups.pointee += 1; return addresses[$0] }, drive: { _ in .copied })
        return lookups.pointee
    }()
    check("owner copy replay: switched off, no account's .claude.json is read at all", offLookups == 0)
    check("owner copy replay: a target whose address cannot be read is skipped, once, and logged",
          unnamed.outcome == .skipped(.target) && unnamed.fake.bytes.isEmpty
              && count("input=owner-dialog-copy-skipped reason=target-mismatch", in: unnamed.input) == 1
              && count("owner-dialog-held after=60s", in: unnamed.input) == 1)

    // B-5936 D1. The first child of a launch Tally's pick put on another account (12-08 17:43Z geo,
    // 18:11Z baton) has no handoff, only the `--resume <id>` Tally injected.
    func line(_ needle: String, in url: URL) -> Int? {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
            .firstIndex { $0.contains(needle) }
    }
    let conversation = move.conversation
    let firstLaunch = ownerDialogMove(handoff: nil, resumeID: resumedConversationID(["--resume", conversation]),
                                      label: "albert6", home: "/home/.claude9")
    let first = replay(enabled: true, move: firstLaunch)
    check("D1 first launch with --resume: the dialog is seen, then copied, within 20 seconds, nobody pressing",
          first.outcome == .copied && first.fake.stage == .copied
              && (first.at.map { $0.timeIntervalSince(dialogAt) <= 20 } ?? false)
              && (line("input=owner-dialog-seen", in: first.input) ?? Int.max)
                  < (line("input=owner-dialog-copied", in: first.input) ?? -1)
              && count("owner-dialog-seen stage=ask conversation=073cce04 from=unknown to=albert6",
                       in: first.input) == 1
              && count("owner-dialog-held", in: first.input) == 0)
    let firstOff = replay(enabled: false, move: firstLaunch)
    check("D1 …with the switch off it only sees and holds, and presses nothing",
          firstOff.outcome == nil && firstOff.fake.bytes.isEmpty
              && count("owner-dialog-seen", in: firstOff.input) == 1
              && count("owner-dialog-held after=60s", in: firstOff.input) == 1
              && count("owner-dialog-copied", in: firstOff.input) == 0)
    let freshMove = ownerDialogMove(handoff: nil, resumeID: resumedConversationID(["--model", "fable"]),
                                    label: "albert6", home: "/home/.claude9")
    let forkArgs = ["--resume", conversation, "--fork-session"]
    let forkMove = ownerDialogMove(handoff: nil,
                                   resumeID: launchResumesConversation(forkArgs) ? resumedConversationID(forkArgs) : nil,
                                   label: "albert6", home: "/home/.claude9")
    let silent = replay(enabled: true, move: freshMove)
    check("D1 a new conversation or a --fork-session arms nothing: no watch, no read, no press",
          freshMove == nil && forkMove == nil && silent.outcome == nil && silent.fake.bytes.isEmpty
              && count("owner-dialog", in: silent.input) == 0)
    let reload = ownerDialogMove(handoff: nil, resumeID: resumedConversationID(["--resume", conversation, "--model", "fable"]),
                                 label: "albert", home: "/home/.claude3")
    check("D1 a same-account reload that resumes a conversation is watched; a handoff's own move wins",
          reload?.conversation == conversation && reload?.toHome == "/home/.claude3"
              && ownerDialogMove(handoff: move, resumeID: conversation, label: "x", home: nil) == move)
    let named = FakeOwnerDialog()
    named.started = "stranger@example.com"
    check("D1 a move of unknown origin still stops on a dialog that names a stranger as its source",
          named.screen.map {
              ownerDialogProof($0, accounts: OwnerCopyAccounts(from: nil, to: "albert6@bigdata.com.tw"))
          } == .failure(.source))
    // The address wrapped onto the next line: `Started as` reads as nothing, and nothing is not a source.
    func wrapped(_ started: String, accounts: OwnerCopyAccounts) -> (OwnerCopyOutcome, FakeOwnerDialog) {
        let fake = FakeOwnerDialog()
        fake.started = started
        fake.startedOnNextLine = true
        return (drive(fake, accounts: accounts), fake)
    }
    let unknownTo = OwnerCopyAccounts(from: nil, to: "albert6@bigdata.com.tw")
    let wrapUnknown = wrapped("albert@example.com", accounts: unknownTo)
    check("D1 a wrapped Started-as line with an unknown source presses nothing",
          wrapUnknown.0 == .skipped(.source) && wrapUnknown.1.bytes.isEmpty && wrapUnknown.1.picked.isEmpty)
    let wrapHandoff = wrapped("albert@example.com", accounts: copyAccounts)
    check("D1 a wrapped Started-as line does not loosen a handoff that knows its source either",
          wrapHandoff.0 == .skipped(.source) && wrapHandoff.1.bytes.isEmpty)
    let wrapPlaceholder = wrapped("another account", accounts: unknownTo)
    check("D1 a wrapped placeholder presses nothing",
          wrapPlaceholder.0 == .skipped(.source) && wrapPlaceholder.1.bytes.isEmpty)
    let sameLine = FakeOwnerDialog()
    sameLine.started = "albert@example.com"
    check("D1 a named source on the same line as Started-as still goes ahead",
          drive(sameLine) == .copied
              && sameLine.picked == ["Copy to albert6@bigdata.com.tw and continue", "Continue"])
    // ownerDialogProof against the whole table: the source drawn x accounts.from known.
    func verdict(_ started: String?, from: String?) -> OwnerCopySkip? {
        let fake = FakeOwnerDialog()
        fake.started = started ?? "albert@example.com"
        fake.startedOnNextLine = started == nil
        guard let text = fake.screen else { return .notDialog }
        if case .failure(let skip) = ownerDialogProof(text, accounts: OwnerCopyAccounts(from: from, to: "albert6@bigdata.com.tw")) {
            return skip
        }
        return nil
    }
    check("D1 ownerDialogProof: unreadable source stops, known from or not",
          verdict(nil, from: nil) == .source && verdict(nil, from: "albert@example.com") == .source)
    check("D1 ownerDialogProof: the placeholder passes, known from or not",
          verdict("another account", from: nil) == nil
              && verdict("another account", from: "albert@example.com") == nil)
    check("D1 ownerDialogProof: the source's own address passes, a different one stops",
          verdict("albert@example.com", from: "albert@example.com") == nil
              && verdict("stranger@example.com", from: "albert@example.com") == .source
              && verdict("stranger@example.com", from: nil) == .source)
    check("D1 ownerDialogProof: a placeholder split across lines stops",
          verdict("another", from: nil) == .source && verdict("another", from: "albert@example.com") == .source)
    // The row under `Started as` vouches that its same-line value is whole: only `Logged in as` or
    // `Using` does (B-5936#owner-source-wrap). Nine shapes of that row.
    func shape(_ started: String, tail: String? = nil, from: String?)
        -> (proof: OwnerDialogReading?, outcome: OwnerCopyOutcome, fake: FakeOwnerDialog) {
        let fake = FakeOwnerDialog()
        fake.started = started
        fake.startedTail = tail
        let accounts = OwnerCopyAccounts(from: from, to: "albert6@bigdata.com.tw")
        return (fake.screen.map { ownerDialogProof($0, accounts: accounts) }, drive(fake, accounts: accounts), fake)
    }
    func pressedNothing(_ s: (proof: OwnerDialogReading?, outcome: OwnerCopyOutcome, fake: FakeOwnerDialog)) -> Bool {
        s.proof == .failure(.source) && s.outcome == .skipped(.source) && s.fake.bytes.isEmpty && s.fake.picked.isEmpty
    }
    let mine = "albert@example.com"
    let whole = shape(mine, from: mine)
    check("D3 #1 a whole address over Logged in as is proved and compared as before",
          whole.proof == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)) && whole.outcome == .copied)
    let fake2 = FakeOwnerDialog(changeLogin: false)
    fake2.started = mine
    let using = (fake2.screen ?? "").replacingOccurrences(of: "Logged in as  ", with: "Using         ")
    check("D3 #2 a whole address over Using is proved too",
          ownerDialogProof(using, accounts: OwnerCopyAccounts(from: mine, to: "albert6@bigdata.com.tw"))
              == .success(.ask(rows: [.exit, .copy], cursor: .exit)))
    check("D3 #3 the placeholder over Logged in as is proved",
          shape("another account", from: nil).proof == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)))
    let nextLine = FakeOwnerDialog()
    nextLine.started = mine
    nextLine.startedOnNextLine = true
    check("D3 #4 the value wholly on the next line is a stop (R6)",
          nextLine.screen.map { ownerDialogProof($0, accounts: copyAccounts) } == .failure(.source))
    check("D3 #5 an address prefix with its tail on the next line presses nothing, from known or not",
          pressedNothing(shape(mine, tail: ".au", from: mine))
              && pressedNothing(shape(mine, tail: ".relay-mail.example.tw", from: mine))
              && pressedNothing(shape(mine, tail: ".au", from: nil)))
    check("D3 #6 `another` over `account` presses nothing",
          pressedNothing(shape("another", tail: "account", from: nil))
              && pressedNothing(shape("another", tail: "account", from: mine)))
    check("D3 #7 a blank line under the value presses nothing",
          pressedNothing(shape(mine, tail: "", from: mine)))
    check("D3 #8 an option row or other text under the value presses nothing",
          pressedNothing(shape(mine, tail: "Change login", from: mine))
              && pressedNothing(shape(mine, tail: "Esc to exit", from: mine)))
    let noStarted = (FakeOwnerDialog().screen ?? "").replacingOccurrences(of: "Started as", with: "Begun as")
    check("D3 #9 no Started-as line is no dialog at all", ownerDialogScreen(noStarted) == nil)
    let code = supervisorAllFiles()
    check("D1 the supervisor arms every child through ownerDialogMove, not through the handoff alone",
          code.contains("move: ownerDialogMove(handoff: crossAccountMove,")
              && code.contains("resumeID: resumesConversation ? resumeID : nil")
              && !code.contains("OwnerDialogWatch(move: crossAccountMove"))
}

// The address the dialog names, from a config home's state file: that one field, nothing else.
func runOwnerCopyAddressChecks() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-ownercopy-home-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent(".claude9")
    try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let state = #"{"oauthAccount":{"accountUuid":"132bbbdb","emailAddress":"albert6@bigdata.com.tw","#
        + #""organizationName":"Big Data"},"projects":{}}"#
    try? state.write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
    check("owner copy: a config home's address is its oauthAccount.emailAddress",
          claudeSignedInEmail(home: home.path) == "albert6@bigdata.com.tw")
    // The default home keeps its state one level up (ClaudeStatePath.swift).
    let plain = root.appendingPathComponent(".claude")
    try? FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
    try? #"{"oauthAccount":{"emailAddress":"albert@example.com"}}"#
        .write(to: root.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
    check("owner copy: …the default home's address is read from one level up",
          claudeSignedInEmail(home: plain.path) == "albert@example.com")
    check("owner copy: …and a home with no state file, or no address in it, names nobody",
          claudeSignedInEmail(home: root.appendingPathComponent(".claude5").path) == nil)
}

// B-5936 D2 and D3: a terminal with no screen is told before the child draws, and a launch that
// resumes a conversation goes back to the account that had it while that account can take it.
func runOwnerFirstLaunchChecks() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-ownerfirst-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func count(_ needle: String, in url: URL) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
            .filter { $0.contains(needle) }.count
    }
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let conversation = "29957509-1111-4222-8333-444455556666"

    // MARK: - D2

    let watch = OwnerDialogWatch(move: ownerDialogMove(handoff: nil, resumeID: conversation,
                                                       label: "albert6", home: "/home/.claude9"),
                                 launchedAt: at)
    let log = root.appendingPathComponent("input.log")
    var said: [String] = []
    let bare = noteOwnerDialogUnwatched(watch, environment: [:], pid: "12814", now: at, log: log,
                                        warn: { said.append($0) })
    check("D2 a terminal with no screen to read: one line before the child, one countable log line",
          bare && said == ["if Claude Code asks which account this conversation belongs to, choose "
                           + "\"Copy to albert6 and continue\": this terminal cannot be read from here, "
                           + "so Tally cannot press it"]
              && count("pid=12814 input=owner-dialog-unwatched reason=no-screen conversation=29957509 to=albert6",
                       in: log) == 1
              && !said.joined().contains("\u{2014}"))
    said = []
    let inTmux = noteOwnerDialogUnwatched(watch, environment: ["TMUX_PANE": "%3"], pid: "12814", now: at,
                                          log: log, warn: { said.append($0) })
    let unarmed = noteOwnerDialogUnwatched(OwnerDialogWatch(move: nil, launchedAt: at), environment: [:],
                                           pid: "12814", now: at, log: log, warn: { said.append($0) })
    check("D2 …nothing said where the screen can be read, nor for a child that resumes nothing",
          !inTmux && !unarmed && said.isEmpty && count("owner-dialog-unwatched", in: log) == 1)

    // MARK: - D3

    let records = root.appendingPathComponent("records")
    let cwd = "/work/geo"
    func acct(_ name: String, weekly: Double) -> Snapshot.Account {
        Snapshot.Account(id: "claude:\(name)", provider: "claude", label: name,
                         launchHome: "/tmp/od-\(name)", sessionRemaining: 100, weeklyRemaining: weekly,
                         modelRemaining: nil, sessionResetsAt: at.addingTimeInterval(4 * 3600),
                         weeklyResetsAt: at.addingTimeInterval(100 * 3600), modelResetsAt: nil,
                         modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil)
    }
    let albert6 = acct("albert6", weekly: 100)
    writeLastConversation(conversation, cwd: cwd, account: "claude:albert", dir: records)
    writeLastConversation(conversation, cwd: "/work/old", dir: records)
    check("D3 the record keeps the account beside the conversation; an old one-line record has none",
          readLastConversation(cwd: cwd, dir: records) == conversation
              && readLastConversationAccount(cwd: cwd, dir: records) == "claude:albert"
              && readLastConversation(cwd: "/work/old", dir: records) == conversation
              && readLastConversationAccount(cwd: "/work/old", dir: records) == nil)
    // Tally's pick says albert6; the conversation was last on albert.
    func settled(_ rows: [Snapshot.Account], quarantined: Set<String> = [], provider: String = "claude",
                 args: [String] = ["--resume", conversation],
                 reserves: AccountReserves = .none) -> (String, [String])? {
        let snapshot = Snapshot(version: 2, generatedAt: at, accounts: rows)
        return settleLaunch(providerID: provider, pick: { _ in albert6 }, startArgs: { _ in args },
                            original: { id in
                                conversationOriginAccount(conversation: id, cwd: cwd, in: snapshot,
                                                          providerID: "claude", primaryModel: nil,
                                                          quarantined: quarantined, reserves: reserves,
                                                          now: at, recordDir: records)
                            }).map { ($0.account.id, $0.args) }
    }
    let resume = ["--resume", conversation]
    check("D3 the original account can take it: the launch lands there, not on Tally's pick",
          settled([acct("albert", weekly: 60), albert6]).map { $0 == ("claude:albert", resume) } ?? false)
    check("D3 the original account is spent: Tally's pick stands",
          settled([acct("albert", weekly: 0), albert6]).map { $0 == ("claude:albert6", resume) } ?? false)
    check("D3 the original account is quarantined: Tally's pick stands",
          settled([acct("albert", weekly: 60), albert6], quarantined: ["claude:albert"])
              .map { $0 == ("claude:albert6", resume) } ?? false)
    check("D3 the original account is not in the list any more: Tally's pick stands",
          settled([albert6]).map { $0 == ("claude:albert6", resume) } ?? false)
    // The owner keeps 70% of albert back (its weekly reads 60): under its line, so Tally's pick stands.
    let held = AccountReserves(settings: ["/tmp/od-albert": AccountRoleSetting(
        role: AccountRoles.personal, reserve: 70)])
    check("D3 the original account is under its owner's reserve line: Tally's pick stands",
          settled([acct("albert", weekly: 60), albert6], reserves: held)
              .map { $0 == ("claude:albert6", resume) } ?? false)
    check("D3 the record names another conversation: Tally's pick stands",
          settled([acct("albert", weekly: 60), albert6],
                  args: ["--resume", "99999999-1111-4222-8333-444455556666"])
              .map { $0.0 == "claude:albert6" } ?? false)
    check("D3 a Codex launch never takes a Claude record's account, even one that names --resume",
          settled([acct("albert", weekly: 60), albert6], provider: "codex")
              .map { $0.0 == "claude:albert6" } ?? false)
    // `--account` never reaches the pick: the decision settles it on its own route, and main.swift
    // asks `settleLaunch` only for `.pick`.
    let decision = resolveLaunch(
        providers[0], intent: launchIntent(providers[0], args: [], accountFlag: "albert6",
                                           stdoutIsTTY: true, environment: [:]),
        readings: LaunchReadings(
            snapshot: Snapshot(version: 2, generatedAt: at, accounts: [acct("albert", weekly: 60), albert6]),
            policy: LaunchPolicy(), pinnedBy: "pinned in Tally", primaryModel: nil, reserves: .none,
            quarantined: [], clearance: true, now: at))
    let mainCode = (try? String(contentsOfFile: "TallyCLI/main.swift", encoding: .utf8)) ?? ""
    check("D3 a hand-typed --account is settled by its own route and never offered to settleLaunch",
          decision.route == .accountFlag && decision.account?.id == "claude:albert6"
              && mainCode.contains("if decision.route == .pick {\n        // The start mode is settled before")
              && mainCode.contains("original: {"))
    // A fresh supervisor whose record already names its conversation under another account re-files it.
    var writer = LastConversationWriter()
    writer.sync(conversation, cwd: cwd, account: "claude:albert6", dir: records)
    check("D3 a fresh supervisor resuming the recorded conversation on another account re-files it there",
          readLastConversationAccount(cwd: cwd, dir: records) == "claude:albert6")
    // One reading of the file: a replacement between the id and the account cannot split them.
    let cwd3 = "/work/replaced"
    writeLastConversation(conversation, cwd: cwd3, account: "claude:A", dir: records)
    let other = "99999999-1111-4222-8333-444455556666"
    let snapshot = Snapshot(version: 2, generatedAt: at, accounts: [acct("A", weekly: 60), acct("B", weekly: 60)])
    var reads = 0
    let origin = conversationOriginAccount(
        conversation: conversation, cwd: cwd3, in: snapshot, providerID: "claude", primaryModel: nil,
        quarantined: [], reserves: .none, now: at, recordDir: records,
        readRecord: { cwd, dir in
            reads += 1
            let seen = readLastConversationRecord(cwd: cwd, dir: dir)
            if reads == 1 { writeLastConversation(other, cwd: cwd3, account: "claude:B", dir: records) }
            return seen
        })
    check("D3 a record replaced after it was read still answers with the account it was read with",
          origin?.id == "claude:A" && reads == 1)
    check("D3 a record replaced before the read no longer names the old conversation",
          conversationOriginAccount(conversation: conversation, cwd: cwd3, in: snapshot, providerID: "claude",
                                    primaryModel: nil, quarantined: [], reserves: .none, now: at,
                                    recordDir: records) == nil)
    let formats = root.appendingPathComponent("formats")
    writeLastConversation(conversation, cwd: "/f/two", account: "claude:A", dir: formats)
    writeLastConversation(conversation, cwd: "/f/one", dir: formats)
    try? "not an id\nclaude:A\n".write(to: lastConversationFile(cwd: "/f/bad", dir: formats),
                                       atomically: true, encoding: .utf8)
    try? "\(conversation)\n   \n".write(to: lastConversationFile(cwd: "/f/blank", dir: formats),
                                         atomically: true, encoding: .utf8)
    func format(_ cwd: String) -> LastConversationRecord? { readLastConversationRecord(cwd: cwd, dir: formats) }
    check("D3 readLastConversationRecord: two lines is (id, account)",
          format("/f/two") == LastConversationRecord(id: conversation, account: "claude:A"))
    check("D3 readLastConversationRecord: an old one-line record is (id, nil)",
          format("/f/one") == LastConversationRecord(id: conversation, account: nil))
    check("D3 readLastConversationRecord: an invalid first line is nil", format("/f/bad") == nil)
    check("D3 readLastConversationRecord: a blank second line is (id, nil)",
          format("/f/blank") == LastConversationRecord(id: conversation, account: nil))
    let lastSource = (try? String(contentsOfFile: "TallyCLI/LastConversation.swift", encoding: .utf8)) ?? ""
    let originBody = lastSource.components(separatedBy: "func conversationOriginAccount(").last?
        .components(separatedBy: "\n}\n").first ?? ""
    check("D3 conversationOriginAccount reads the record once, not the id and the account apart",
          !originBody.isEmpty && !originBody.contains("readLastConversation(")
              && !originBody.contains("readLastConversationAccount("))
    let supervisorCode = supervisorAllFiles()
    check("D3 the supervisor hands its account to the record",
          supervisorCode.contains("lastConversation.sync(watcher.sessionID(for: \"publish\"), cwd: cwd, account: account.id)"))
}

// B-5936 D4: the switch is on by default, and nothing is pressed until the one-time notice was said.
func runOwnerCopyDefaultChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-ownerdefault-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func read(_ json: String?) -> OwnerCopySettings {
        let file = dir.appendingPathComponent(UUID().uuidString + ".json")
        if let json { try? Data(json.utf8).write(to: file) }
        return readOwnerCopySettings(url: file)
    }
    let none = read(nil)
    check("D4 no file: on, not told, so not pressed and the notice is owed",
          none.autoCopy && !none.noticeShown && !none.mayPress && none.needsNotice)
    let off = read(#"{"autoCopy":false,"noticeShown":false}"#)
    check("D4 an explicit off is respected: not pressed and no notice",
          !off.autoCopy && !off.mayPress && !off.needsNotice)
    let told = read(#"{"autoCopy":true,"noticeShown":true}"#)
    check("D4 on and told: pressed, no notice", told.mayPress && !told.needsNotice)
    check("D4 a file without the autoCopy key reads on; told it presses, not told it waits",
          read(#"{"noticeShown":true}"#).mayPress && !read("{}").mayPress && read("{}").needsNotice)
    check("D4 an unreadable file reads as the no-file cell",
          read("not json") == none)
    check("D4 the notice's two answers: Keep on presses, Turn off does not and is not asked again",
          { let keep = OwnerCopySettings(autoCopy: true, noticeShown: true)
            let close = OwnerCopySettings(autoCopy: false, noticeShown: true)
            return keep.mayPress && !keep.needsNotice && !close.mayPress && !close.needsNotice }())
    let code = supervisorAllFiles()
    check("D4 the supervisor presses on mayPress, not on the bare switch",
          code.contains("enabled: { readOwnerCopySettings().mayPress }")
              && !code.contains("readOwnerCopySettings().autoCopy"))
}
