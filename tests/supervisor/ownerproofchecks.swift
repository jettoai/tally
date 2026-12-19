import Foundation

// B-5936#owner-source-wrap: `ownerDialogProof` (SessionOwnerDialogProof.swift) over every shape the
// screen can take. Three layers: the named shapes (one per row of the population table, each read
// as tmux hands it over and as herdr hands it over), the grid (every real source x real target x
// transform x width, one property: a go-ahead means the screen's source is the placeholder or the
// move's own address and its target is the move's), and the premises that keep the grid honest (each
// transform changed text, each stop reason was reached, a cut line really did end up equal to `from`).

private let to = "albert6@bigdata.com.tw"
private let from = "albert@example.com"
private let known = OwnerCopyAccounts(from: from, to: to)
private let unknown = OwnerCopyAccounts(from: nil, to: to)
private let to46 = "albert.liu.wang@bigdata.com.tw"
private let rule = String(repeating: "─", count: 80)
private let keptNote = "This session has held a conversation from an organization whose policy "
    + "disables using it outside that organization, so it can\u{2019}t be copied."
private let confirmSentence = "Continuing this conversation in a new account shares its history, including "
    + "the files that Claude read, with that account."

private func askLines(source: String = "another account", label: String = "Logged in as  ",
                      login: String = to, changeLogin: Bool = true, hasCopy: Bool = true,
                      copyTarget: String? = nil, note: String? = nil, cursor: Int = 0,
                      footer: String? = "  Enter to confirm · Esc to exit",
                      title: String = "  This session belongs to another account") -> [String] {
    var rows = ["Exit Claude Code"]
    if changeLogin { rows.append("Change login") }
    if hasCopy { rows.append("Copy to \(copyTarget ?? login) and continue") }
    var out = [title, "  Started as    \(source)", "  \(label)\(login)"]
    if let note { out.append("  \(note)") }
    out += rows.enumerated().map { ($0 == cursor ? "  ❯ " : "    ") + $1 }
    return out + (footer.map { [$0] } ?? [])
}

private func confirmLines(title: String = "  Copy this session to \(to)?", goBackFirst: Bool = false,
                          cursor: Int = 1, footer: String? = nil) -> [String] {
    let rows = goBackFirst ? ["Go Back", "Continue"] : ["Continue", "Go Back"]
    return [title, "  \(confirmSentence)"] + rows.enumerated().map { ($0 == cursor ? "  ❯ " : "    ") + $1 }
        + (footer.map { [$0] } ?? [])
}

private func screen(_ lines: [String]) -> String { (["⏺ Done.", rule] + lines).joined(separator: "\n") + "\n" }

private func fixture(_ name: String) -> String {
    (try? String(contentsOfFile: "tests/supervisor/fixtures/\(name)", encoding: .utf8)) ?? ""
}

// MARK: - The screen transforms (what a pane does to a drawing)

private func trimmed(_ lines: [String]) -> [String] {
    lines.map { String($0.reversed().drop(while: { $0.isWhitespace }).reversed()) }
}
/// T2: tmux reflows the main screen on a resize, every line cut into pieces `width` long.
private func reflow(_ lines: [String], width: Int) -> [String] {
    trimmed(lines.flatMap { line -> [String] in
        var rest = Substring(line), out: [String] = []
        while rest.count > width { out.append(String(rest.prefix(width))); rest = rest.dropFirst(width) }
        return out + [String(rest)]
    })
}
/// T3: an alternate screen resized and not yet redrawn: what is past the right edge is gone.
private func clip(_ lines: [String], width: Int) -> [String] { trimmed(lines.map { String($0.prefix(width)) }) }
/// T4: Claude Code folds the line itself at `width`: a word that fits moves whole, a longer one is cut,
/// the spaces stay (the 2.1.337 wrap: `{trim: false, hard: true}`).
private func inkWrap(_ lines: [String], width: Int) -> [String] {
    trimmed(lines.flatMap { line -> [String] in
        var out: [String] = [], cur = ""
        var tokens: [String] = []
        for ch in line {
            if let last = tokens.last, (last.first == " ") == (ch == " ") { tokens[tokens.count - 1].append(ch) }
            else { tokens.append(String(ch)) }
        }
        for token in tokens {
            if cur.count + token.count <= width { cur += token; continue }
            if token.first == " " { out.append(cur); cur = token; continue }
            if token.count <= width { out.append(cur); cur = token; continue }
            var rest = Substring(token)
            let room = width - cur.count
            cur += String(rest.prefix(room)); rest = rest.dropFirst(room)
            out.append(cur)
            while rest.count > width { out.append(String(rest.prefix(width))); rest = rest.dropFirst(width) }
            cur = String(rest)
        }
        return out + [cur]
    })
}

// MARK: - Named shapes

private enum Want { case pass, stop(OwnerCopySkip?) }

private func settles(_ text: String, _ accounts: OwnerCopyAccounts, _ want: Want) -> Bool {
    switch (ownerDialogProof(text, accounts: accounts), want) {
    case (.success, .pass): return true
    case (.failure(let got), .stop(let reason)): return reason == nil || reason == got
    default: return false
    }
}

func runOwnerProofChecks() {
    let captured1201 = ["  This session belongs to another account", "  Started as    another account",
                        "  Logged in as  albert6@bigdata.com.tw", "  ❯ Exit Claude Code", "    Change login",
                        "    Copy to albert6@bigdata.com.tw and continue", "  Enter to confirm · Esc to exit"]
    let tmux1208 = fixture("owner-dialog-tmux-2026-12-08.txt")
    let herdr1208 = fixture("herdr-owner-dialog-read-2026-12-08.txt")
    let clipped = fixture("owner-dialog-altscreen-clip-2026-12-09.txt")
    let clipFrom = "albert.long.name@example.com", clipTo = "a6@example.com.tw"
    let acctB = OwnerCopyAccounts(from: nil, to: "account-b@example.com")
    check("proof fixtures: the three real captures and the cut one are on disk",
          !tmux1208.isEmpty && !herdr1208.isEmpty && !clipped.isEmpty)
    let ask: OwnerDialogReading = .success(.ask(rows: [.exit, .login, .copy], cursor: .exit))
    check("proof S01 the 12-01 capture is proved, cursor on Exit (the placeholder source)",
          ownerDialogProof(screen(captured1201), accounts: unknown) == ask
              && ownerDialogProof(screen(captured1201), accounts: known) == ask)
    check("proof S03 the 12-08 tmux capture (2.1.339, blank lines, a `▔` bar and no `─`) is proved",
          ownerDialogProof(tmux1208, accounts: acctB) == ask)
    check("proof S03 the 12-08 herdr read is proved",
          ownerDialogProof(herdr1208.trimmingCharacters(in: .whitespacesAndNewlines), accounts: acctB) == ask)

    let wide = "  This session belongs to another account"
    let plainShapes: [(String, [String], OwnerCopyAccounts, Want)] = [
        ("S02 source is the move's own address on the same line", askLines(source: from), known, .pass),
        ("S02 …upper case on the screen, lower case known", askLines(source: from.uppercased()), known, .pass),
        ("S04 organization title", askLines(title: "  This session belongs to another organization"), known, .pass),
        ("S05 `Using`, no Change login", askLines(label: "Using         ", changeLogin: false), known, .pass),
        ("S06 the can't-be-copied note and no Copy row", askLines(hasCopy: false, note: keptNote), known,
         .stop(.noCopy)),
        ("S06 …no note and no Copy row", askLines(hasCopy: false), known, .stop(.noCopy)),
        ("S07 the source value wholly on the next line",
         [wide, "  Started as", "                \(from)", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.source)),
        ("S08 own address, its tail `.relay-mail.example.tw` on the next line",
         [wide, "  Started as    \(from)", "                .relay-mail.example.tw", "  Logged in as  \(to)",
          "  ❯ Exit Claude Code", "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"],
         known, .stop(.source)),
        ("S09 own address, its tail `.au` on the next line",
         [wide, "  Started as    \(from)", "                .au", "  Logged in as  \(to)",
          "  ❯ Exit Claude Code", "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"],
         known, .stop(.source)),
        ("S10 the placeholder cut into `another` and `account`",
         [wide, "  Started as    another", "  account", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.source)),
        ("S11 a blank line under the source",
         [wide, "  Started as    \(from)", "", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.source)),
        ("S12 an option row under the source",
         [wide, "  Started as    \(from)", "    Change login", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.source)),
        ("S12 …other text under the source",
         [wide, "  Started as    \(from)", "  Esc to exit", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.source)),
        ("S13 the login folded onto two lines, the two pieces being the whole target",
         [wide, "  Started as    another account", "  Logged in as  albert6@big", "data.com.tw",
          "  ❯ Exit Claude Code", "    Change login", "    Copy to \(to) and continue",
          "  Enter to confirm · Esc to exit"], known, .pass),
        ("S14 the login is the target and a tail on the next line (the 2.5 hole)",
         [wide, "  Started as    another account", "  Logged in as  \(to)", "  .au", "  ❯ Exit Claude Code",
          "    Change login", "    Copy to \(to) and continue", "  Enter to confirm · Esc to exit"],
         known, .stop(.target)),
        ("S14 …the login is the target plus a tail on its own line", askLines(login: to + ".au"), known,
         .stop(.target)),
        ("S15 the Copy row folded between words",
         [wide, "  Started as    another account", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Change login", "    Copy to \(to)", "    and continue", "  Enter to confirm · Esc to exit"],
         known, .pass),
        ("S15 …folded inside the address",
         [wide, "  Started as    another account", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Change login", "    Copy to albert6@big", "data.com.tw and continue",
          "  Enter to confirm · Esc to exit"], known, .pass),
        ("S16 the Copy row names another account (the 1.4 hole 3)", askLines(copyTarget: "somebody@else.example"),
         known, .stop(.noCopy)),
        ("S17 the Copy row names the target plus a tail", askLines(copyTarget: to + ".au"), known, .stop(.noCopy)),
        ("S19 the login cut at the right edge, the whole screen cut with it",
         Array(clip(["⏺ Done.", rule] + askLines(login: to + ".au"), width: 16 + to.count).dropFirst(2)), known,
         .stop(nil)),
        ("S20 a line under the footer", askLines() + ["  something more"], known, .stop(.shape)),
        ("S21 an unknown row between the options",
         [wide, "  Started as    another account", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Switch account", "    Change login", "    Copy to \(to) and continue",
          "  Enter to confirm · Esc to exit"], known, .stop(nil)),
        ("S22 two cursors", askLines(cursor: 0).map { $0.hasPrefix("    Change") ? "  ❯ Change login" : $0 },
         known, .stop(.cursor)),
        ("S22 no cursor", askLines(cursor: -1), known, .stop(.cursor)),
        ("S23 the title scrolled off the top", Array(askLines().dropFirst()), known, .stop(.notDialog)),
        ("S24 the footer cut off", Array(askLines(footer: nil)), known, .stop(nil)),
        ("S24 …half of it", askLines(footer: "  Enter to confirm · Esc"), known, .stop(nil)),
        ("S25 an older dialog above the present one",
         askLines(login: "old@else.example", cursor: 1) + askLines(), known, .pass),
        ("S26 the seven lines quoted above a composer",
         captured1201 + [rule, "❯ ", rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"], known, .stop(.notDialog)),
        ("S27 a label word inside the source address, not opening a line",
         [wide, "  Started as    a@x.coUsingb@y.com", "  ❯ Exit Claude Code", "    Copy to b@y.com and continue",
          "  Enter to confirm · Esc to exit"], OwnerCopyAccounts(from: "a@x.co", to: "b@y.com"), .stop(nil)),
        ("S27 a Copy row glued to the Change login row (no line of its own)",
         [wide, "  Started as    another account", "  Logged in as  \(to)", "  ❯ Exit Claude Code",
          "    Change login Copy to \(to) and continue", "  Enter to confirm · Esc to exit"], known, .stop(.noCopy)),
        ("S28 tabs and no-break spaces between a label and its value",
         [wide, "  Started as\u{00A0}\u{00A0}another account", "  Logged in as\t\(to)", "  ❯ Exit Claude Code",
          "    Change login", "    Copy\u{00A0}to\t\(to)\tand continue", "  Enter to confirm\u{00A0}· Esc to exit"],
         known, .pass),
        ("C01 the 2.1.333 confirmation, no footer", confirmLines(), known, .pass),
        ("C02 the 2.1.339 confirmation, footer, an echoed prompt above",
         ["❯ reply with just the word ok", "⏺ ok"] + confirmLines(footer: "  Enter to confirm · Esc to cancel"),
         known, .pass),
        ("C03 the long sentence folded",
         ["  Copy this session to \(to)?", "  Continuing this conversation in a new account shares its", "history, including the files that Claude read, with that",
          "account.", "    Continue", "  ❯ Go Back"], known, .pass),
        ("C04 the title address folded onto two lines",
         ["  Copy this session to albert6@big", "data.com.tw?", "  \(confirmSentence)", "    Continue", "  ❯ Go Back"],
         known, .pass),
        ("C05 the title is the target, its tail and `?` on the next line (the 2.5 hole)",
         ["  Copy this session to \(to)", ".au?", "  \(confirmSentence)", "    Continue", "  ❯ Go Back"],
         known, .stop(.target)),
        ("C06 Go Back first", confirmLines(goBackFirst: true, cursor: 0), known, .pass),
        ("C07 the title names another account", confirmLines(title: "  Copy this session to x@else.example?"),
         known, .stop(.target)),
        ("C08 the `Continue this session as` variant", confirmLines(title: "  Continue this session as \(to)?"),
         known, .stop(.notDialog)),
        ("C09 the title cut before its `?`", confirmLines(title: "  Copy this session to \(to)"), known,
         .stop(.target)),
        ("C11 a line under the confirmation's footer", confirmLines(footer: "  Enter to confirm · Esc to cancel")
            + ["  something more"], known, .stop(.shape)),
        ("C11 …a line under the rows, no footer", confirmLines() + ["  something more"], known, .stop(.shape)),
        ("C10 no cursor, then two", confirmLines(cursor: -1), known, .stop(.cursor)),
        ("C10 …two cursors", confirmLines().map { $0.hasPrefix("    Continue") ? "  ❯ Continue" : $0 }, known,
         .stop(.cursor)),
    ]
    for (name, lines, accounts, want) in plainShapes {
        let text = screen(lines)
        check("proof \(name) (tmux)", settles(text, accounts, want))
        check("proof \(name) (herdr, trimmed)", settles(text.trimmingCharacters(in: .whitespacesAndNewlines), accounts, want))
    }
    // S19, the edge rule alone: a 46-column pane cuts the whole screen (rule included, so the widest line
    // is 46) exactly at the end of a 30-character login; the title and the options up to the cut are whole.
    let cut46 = clip(["⏺ Done.", rule] + askLines(login: to46), width: 46).joined(separator: "\n") + "\n"
    let accounts46 = OwnerCopyAccounts(from: from, to: to46)
    check("proof S19 the login cut at the right edge, title and options kept (a 46-column pane, a 30-character address)",
          ownerDialogProof(cut46, accounts: accounts46) == .failure(.target)
              && ownerDialogProof(cut46.trimmingCharacters(in: .whitespacesAndNewlines), accounts: accounts46) == .failure(.target))
    check("proof C01 …and Go Back is the cursor, Continue then Go Back the rows",
          ownerDialogProof(screen(confirmLines()), accounts: known)
              == .success(.confirm(rows: [.confirm, .back], cursor: .back)))
    check("proof C06 …Go Back first: rows follow the order drawn, cursor on Go Back",
          ownerDialogProof(screen(confirmLines(goBackFirst: true, cursor: 0)), accounts: known)
              == .success(.confirm(rows: [.back, .confirm], cursor: .back)))
    check("proof S05 …Using without Change login: two rows, cursor on Exit",
          ownerDialogProof(screen(askLines(label: "Using         ", changeLogin: false)), accounts: known)
              == .success(.ask(rows: [.exit, .copy], cursor: .exit)))
    check("proof S01 …the cursor on Copy reads as Copy",
          ownerDialogProof(screen(askLines(cursor: 2)), accounts: known)
              == .success(.ask(rows: [.exit, .login, .copy], cursor: .copy)))
    check("proof S18 the alternate screen cut to 44 columns (tmux 3.6a): the source reads as `from`, and stops",
          ownerDialogProof(clipped, accounts: OwnerCopyAccounts(from: clipFrom, to: clipTo)) == .failure(.source)
              && ownerDialogProof(clipped.trimmingCharacters(in: .whitespacesAndNewlines),
                                  accounts: OwnerCopyAccounts(from: clipFrom, to: clipTo)) == .failure(.source))
    check("proof S18 …the same dialog drawn whole with the placeholder as its source is proved",
          ownerDialogProof(screen(askLines(login: clipTo)), accounts: OwnerCopyAccounts(from: clipFrom, to: clipTo)) == ask)

    #if TALLY_OWNER_DIFF
    OwnerDiff.scope = "proof.drive"
    #endif
    // MARK: - What the press does with each failing sample, and what it leaves in the log

    func driven(_ text: String, _ accounts: OwnerCopyAccounts) -> (OwnerCopyOutcome, [UInt8]) {
        var bytes: [UInt8] = []
        var clock: TimeInterval = 0
        let base = Date(timeIntervalSince1970: 1_764_581_890)
        let outcome = driveOwnerCopy(accounts: accounts, capture: { text },
                                     push: { bytes.append($0); return true },
                                     sleep: { clock += $0 }, now: { base.addingTimeInterval(clock) })
        return (outcome, bytes)
    }
    let move = OwnerDialogMove(conversation: "073cce04-cc1a-488f-a210-d28525cf1ef8", from: "albert", to: "albert6")
    func logged(_ outcome: OwnerCopyOutcome) -> String {
        ownerCopyLine(outcome, move: move, pid: "13793", now: Date(timeIntervalSince1970: 1_764_581_890))
    }
    let samples: [(String, String, OwnerCopyAccounts, OwnerCopySkip)] = [
        ("the 2.5 login hole", screen(askLines(login: to + ".au", copyTarget: to)), known, .target),
        ("the 2.5 title hole", screen(["  Copy this session to \(to)", ".au?", "  \(confirmSentence)",
                                      "    Continue", "  ❯ Go Back"]), known, .target),
        ("the 1.4 Copy-row hole", screen(askLines(copyTarget: "somebody@else.example")), known, .noCopy),
        ("the 1.3 cut alternate screen", clipped, OwnerCopyAccounts(from: clipFrom, to: clipTo), .source),
    ]
    for (name, text, accounts, reason) in samples {
        let (outcome, bytes) = driven(text, accounts)
        check("proof drive: \(name) presses nothing and logs `\(reason.rawValue)`",
              outcome == .skipped(reason) && bytes.isEmpty
                  && logged(outcome).contains("owner-dialog-copy-skipped reason=\(reason.rawValue) ")
                  && !logged(outcome).contains("@"))
    }
    // Return on Copy opens a confirmation that names another account: one Return was pressed, no second.
    var enterSeen = false
    var swappedBytes: [UInt8] = []
    var swappedClock: TimeInterval = 0
    let swappedBase = Date(timeIntervalSince1970: 1_764_581_890)
    let swapped = driveOwnerCopy(
        accounts: known,
        capture: { enterSeen ? screen(confirmLines(title: "  Copy this session to somebody@else.example?"))
            : screen(askLines(cursor: 2)) },
        push: { swappedBytes.append($0); if $0 == 13 { enterSeen = true }; return true },
        sleep: { swappedClock += $0 }, now: { swappedBase.addingTimeInterval(swappedClock) })
    check("proof drive: a confirmation naming another account ends the walk as `target-mismatch`, one Return pressed",
          swapped == .skipped(.target) && swappedBytes == [13])
    let (okOutcome, okBytes) = driven(screen(captured1201), unknown)
    check("proof drive: a dialog whose cursor never moves is walked to the step limit and stops, never Esc",
          okOutcome != .copied && !okBytes.contains(0x1B))

    #if TALLY_OWNER_DIFF
    OwnerDiff.scope = "proof.static"
    #endif
    // MARK: - The grid

    var violations: [String] = []
    var cells = 0
    var changed: [String: Int] = [:], passed: [String: Int] = [:], stopped: [String: Int] = [:]
    var stoppedBySource: [String: Int] = [:], stoppedByTarget: [String: Int] = [:]
    var passBySource: [String: Int] = [:]
    var cutToFrom = 0, legitT1 = 0, legitT1Passed = 0, legitDiffers = 0, wideEnough = 0
    for long in [false, true] {
        let f = long ? clipFrom : from
        let t = long ? clipTo : to
        let sources = [("placeholder", "another account"), ("from", f), ("from.tw", f + ".tw"),
                       ("from.relay", f + ".relay-mail.example.tw"), ("x+from", "x" + f),
                       ("other", "stranger@else.example")]
        let targets = [("to", t), ("to.au", t + ".au"), ("prefix", String(t.dropLast(3)))]
        for fromKnown in [true, false] {
            let accounts = OwnerCopyAccounts(from: fromKnown ? f : nil, to: t)
            for (sourceKind, source) in sources {
                for (targetKind, target) in targets {
                    let lines = ["⏺ Done.", rule] + askLines(source: source, login: target)
                    let base = lines.joined(separator: "\n") + "\n"
                    let legit = (sourceKind == "placeholder" || (fromKnown && sourceKind == "from")) && targetKind == "to"
                    let baseVerdict = ownerDialogProof(base, accounts: accounts)
                    if legit { legitT1 += 1; if case .success = baseVerdict { legitT1Passed += 1 } }
                    let longest = lines.map(\.count).max() ?? 0
                    let transforms: [(String, [String], Int)] =
                        [("T1", lines, 0)]
                        + (12 ... 120).flatMap { w in
                            [("T2", reflow(lines, width: w), w), ("T3", clip(lines, width: w), w),
                             ("T4", inkWrap(lines, width: w), w)]
                        }
                    for (transform, drawn, width) in transforms {
                        cells += 1
                        let text = drawn.joined(separator: "\n") + "\n"
                        if text != base { changed[transform, default: 0] += 1 }
                        let verdict = ownerDialogProof(text, accounts: accounts)
                        if transform == "T3", drawn.contains("  Started as    " + f), source != f {
                            cutToFrom += 1
                        }
                        if transform == "T2", width >= longest {
                            wideEnough += 1
                            if verdict != baseVerdict { legitDiffers += 1 }
                        }
                        if case .success = verdict {
                            passed[transform, default: 0] += 1
                            passBySource[sourceKind, default: 0] += 1
                            if !legit, violations.count < 5 {
                                violations.append("\(transform) w=\(width) src=\(sourceKind) tgt=\(targetKind) known=\(fromKnown)")
                            }
                        } else {
                            stopped[transform, default: 0] += 1
                            stoppedBySource[sourceKind, default: 0] += 1
                            stoppedByTarget[targetKind, default: 0] += 1
                        }
                    }
                }
            }
        }
    }
    check("proof grid: \(cells) cells, a go-ahead only ever for the placeholder or the move's own source and its target",
          cells == 2 * 2 * 6 * 3 * (1 + 3 * 109) && violations.isEmpty)
    if !violations.isEmpty { print("grid violations: \(violations)") }
    check("proof grid premises: every transform changed text, was proved somewhere and stopped somewhere",
          ["T1", "T2", "T3", "T4"].allSatisfy { passed[$0, default: 0] > 0 && stopped[$0, default: 0] > 0 }
              && ["T2", "T3", "T4"].allSatisfy { changed[$0, default: 0] > 0 })
    check("proof grid premises: every wrong source and every wrong target stopped somewhere",
          ["from.tw", "from.relay", "x+from", "other"].allSatisfy { stoppedBySource[$0, default: 0] > 0 }
              && ["to.au", "prefix"].allSatisfy { stoppedByTarget[$0, default: 0] > 0 }
              && passBySource["placeholder", default: 0] > 0 && passBySource["from", default: 0] > 0)
    check("proof grid premises: a cut screen really did end with the source equal to `from` (the R3 cells)",
          cutToFrom > 0)
    check("proof grid premises: T1 proves every legitimate cell, and a wide enough reflow gives T1's answer",
          legitT1 > 0 && legitT1 == legitT1Passed && wideEnough > 0 && legitDiffers == 0)

    var confirmViolations = 0, confirmPassed = 0, confirmStopped = 0
    for long in [false, true] {
        let t = long ? clipTo : to
        for (kind, target) in [("to", t), ("to.au", t + ".au"), ("prefix", String(t.dropLast(3)))] {
            let lines = ["⏺ Done.", rule] + confirmLines(title: "  Copy this session to \(target)?")
            for width in 12 ... 120 {
                for drawn in [reflow(lines, width: width), clip(lines, width: width), inkWrap(lines, width: width)] {
                    let text = drawn.joined(separator: "\n") + "\n"
                    if case .success = ownerDialogProof(text, accounts: OwnerCopyAccounts(from: nil, to: t)) {
                        confirmPassed += 1
                        if kind != "to" { confirmViolations += 1 }
                    } else { confirmStopped += 1 }
                }
            }
        }
    }
    check("proof grid: the confirmation's title proves only the move's target, folded or cut as it may be",
          confirmViolations == 0 && confirmPassed > 0 && confirmStopped > 0)

    #if TALLY_OWNER_DIFF
    OwnerDiff.scope = "other"
    #endif
    // MARK: - The proof reads no value (source locks)

    let dialogSource = (try? String(contentsOfFile: "TallyCLI/SessionOwnerDialog.swift", encoding: .utf8)) ?? ""
    check("proof lock: the lenient reader carries no `started` / `loggedIn` field",
          !dialogSource.isEmpty
              && dialogSource.range(of: #"(let|var)\s+(started|loggedIn)\b"#, options: .regularExpression) == nil)
    let code = ["SessionOwnerDialog", "SessionOwnerDialogProof", "SessionOwnerDialogDrive"].map { name -> String in
        ((try? String(contentsOfFile: "TallyCLI/\(name).swift", encoding: .utf8)) ?? "")
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }
    check("proof lock: no non-comment line of the three owner-dialog files names `started` or `loggedIn`",
          code.allSatisfy { !$0.isEmpty && $0.range(of: #"started\b|loggedIn"#, options: .regularExpression) == nil })
    check("proof lock: the press walks `ownerDialogProof` and nothing of the lenient reader but its stage",
          code[2].contains("ownerDialogProof(") && !code[2].contains("ownerDialogScreen("))
}
