import Foundation

// The ownership-dialog reader moved to Rust (rust/crates/owner-dialog, B-5936). Two things here:
//
//  * two checks in every run: each reason the Rust reader can stop on has its own word, the word the log
//    carries (a word Rust could not choose, so a case added there cannot reach the log unnamed); and
//    the Swift files hold no reading of their own any more, only the calls into Rust;
//  * with `-D TALLY_OWNER_DIFF` (tests/ownerparity/run.sh): the shell in
//    TallyCLI/SessionOwnerDialog.swift also asks the OLD Swift reader, taken from git, on every call
//    this whole suite makes, and the answers must be equal. The calls are counted per scope so the
//    numbers can be checked against what the test files draw, not against what the run happened to do.

func runOwnerParityChecks() {
    let skips: [FfiOwnerSkip] = [.notDialog, .target, .source, .noCopy, .shape, .cursor, .unreadable]
    let words = skips.map { OwnerCopySkip($0).rawValue }
    check("parity: every reason the Rust reader stops on has its own log word",
          words == ["no-dialog", "target-mismatch", "source-mismatch", "no-copy-row", "unknown-shape",
                    "cursor-not-reached", "screen-unreadable"] && Set(words).count == skips.count)
    // The two Swift files keep no reading of their own: every line of code that is not a comment is free of
    // what the old walk was made of, and each of them calls into Rust.
    let banned = ["PackedScreen", "ProofWalk", "packedWord", "holdsRow", "lowercased(", "isWhitespace", "ownerDialogRegion"]
    let code = ["SessionOwnerDialog", "SessionOwnerDialogProof"].map { name -> String in
        ((try? String(contentsOfFile: "TallyCLI/\(name).swift", encoding: .utf8)) ?? "")
            .components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }
    check("parity lock: the two owner-dialog Swift files carry no reading, only the calls into Rust",
          code.allSatisfy { text in !text.isEmpty && banned.allSatisfy { !text.contains($0) } }
              && code[0].contains("ownerDialogReadStage(") && code[1].contains("ownerDialogReadProof("))
    #if TALLY_OWNER_DIFF
    runOwnerParityDifferentialChecks()
    #endif
}

#if TALLY_OWNER_DIFF

enum OwnerDiff {
    static var scope = "other"
    static var lenientCalls: [String: Int] = [:]
    static var lenientMisses: [String: Int] = [:]
    /// Length and scope only, never the screen.
    static var samples: [String] = []
    static var note = ""

    static var proofCalls: [String: Int] = [:]
    static var proofMisses: [String: Int] = [:]

    /// One call of the proof shell: the Rust answer, reason word included, against the old Swift walk's.
    /// It also reads the screen through the lenient shell, so the lenient population stays what it was
    /// when the proof still made that read in Swift.
    static func proof(_ text: String, accounts: OwnerCopyAccounts, got: OwnerDialogReading) {
        let want = legacyOwnerDialogProof(text, accounts: accounts)
        proofCalls[scope, default: 0] += 1
        if want != got {
            proofMisses[scope, default: 0] += 1
            if samples.count < 5 { samples.append("PROOF \(scope) \(note) bytes=\(text.utf8.count) legacy=\(want) rust=\(got)") }
        }
        _ = ownerDialogScreen(text)
    }

    /// One call of the lenient shell: the Rust answer against the old Swift reader's.
    static func lenient(_ text: String, got: OwnerDialogScreen?) {
        let want = legacyOwnerDialogScreen(text)
        lenientCalls[scope, default: 0] += 1
        if want != got {
            lenientMisses[scope, default: 0] += 1
            if samples.count < 5 { samples.append("\(scope) \(note) bytes=\(text.utf8.count) legacy=\(String(describing: want?.stage)) rust=\(String(describing: got?.stage))") }
        }
    }
}

private let ownerAskBase = [
    "⏺ Done.", String(repeating: "─", count: 44),
    "  This session belongs to another account", "", "  Started as    another account",
    "  Logged in as  albert6@bigdata.com.tw", "", "  ❯ Exit Claude Code", "    Change login",
    "    Copy to albert6@bigdata.com.tw and continue", "", "  Enter to confirm · Esc to exit",
]
private let ownerConfirmBase = [
    "⏺ Done.", String(repeating: "─", count: 44),
    "  Copy this session to albert6@bigdata.com.tw?", "",
    "  Continuing this conversation in a new account shares its history, including the files that Claude",
    "  read, with that account.", "", "    Continue", "  ❯ Go Back", "", "  Enter to confirm · Esc to cancel",
]

/// What a pane or a font can do to a drawing, as text inserted into one line.
private let ownerInsertions = [
    "\u{301}", " \u{301}", "\u{FE0F}", "\u{A0}", "\u{3000}", "\u{2028}", "\u{85}", "\u{B}", "\u{C}", "\t",
    "🇹🇼", "👩\u{200D}💻", "\u{200B}", "\u{1100}\u{1161}", "\u{212A}", "Σ", "İ", "\u{387}", "e\u{301}", "\r",
]

/// Accounts that fit what each base screen shows.
private func ownerCorpusAccounts(_ name: String) -> OwnerCopyAccounts {
    switch name {
    case "owner-dialog-altscreen-clip-2026-12-09": return OwnerCopyAccounts(from: "albert.long.name@example.com", to: "a6@example.com.tw")
    case "herdr-owner-dialog-read-2026-12-08": return OwnerCopyAccounts(from: nil, to: "account-b@example.com")
    case "owner-dialog-tmux-2026-12-08": return OwnerCopyAccounts(from: nil, to: "user@example.com")
    default: return OwnerCopyAccounts(from: "other@x.example", to: "albert6@bigdata.com.tw")
    }
}

/// An ask screen whose login (and so its Copy row) and source read as given, with the move's accounts:
/// spellings of one address that only the case folding or the Character model can tell apart.
private func ownerAccountCorpus() -> [(String, String, OwnerCopyAccounts)] {
    let cases: [(String, String, String, String, String?)] = [
        ("nfd screen, nfc to", "cafe\u{301}@x.example", "caf\u{e9}@x.example", "another account", nil),
        ("nfc screen, nfd to", "caf\u{e9}@x.example", "cafe\u{301}@x.example", "another account", nil),
        ("final sigma spaced on screen", "\u{3b1} \u{3a3}@x.example", "\u{3b1}\u{3a3}@x.example", "another account", nil),
        ("final sigma in the source", "albert6@bigdata.com.tw", "albert6@bigdata.com.tw", "\u{3b1} \u{3a3}@y.example", "\u{3b1}\u{3a3}@y.example"),
        ("dotted capital I on screen", "\u{130}stanbul@x.example", "i\u{307}stanbul@x.example", "another account", nil),
        ("dotted capital I in to", "i\u{307}stanbul@x.example", "\u{130}STANBUL@x.example", "another account", nil),
        ("kelvin sign on screen", "\u{212a}@x.example", "k@x.example", "another account", nil),
        ("kelvin sign in to", "k@x.example", "\u{212a}@x.example", "another account", nil),
        ("hangul jamo", "\u{1100}\u{1161}@x.example", "\u{1100}\u{1161}@x.example", "another account", nil),
        ("zero width space on screen only", "al\u{200b}bert@x.example", "albert@x.example", "another account", nil),
        ("flag in the address", "a\u{1f1f9}\u{1f1fc}@x.example", "a\u{1f1f9}\u{1f1fc}@x.example", "another account", nil),
        ("combining mark on screen only", "albert\u{301}@x.example", "albert@x.example", "another account", nil),
    ]
    // The ask stage ends its login line with the address, so a non-ASCII one always stops there (rule R3);
    // the confirmation has a `?` after it, which is where such an address can be proved at all.
    return cases.flatMap { name, login, to, source, from -> [(String, String, OwnerCopyAccounts)] in
        let ask = ownerAskBase.map { line -> String in
            let drawn = line.replacingOccurrences(of: "albert6@bigdata.com.tw", with: login)
            return drawn.hasPrefix("  Started as") ? drawn.replacingOccurrences(of: "another account", with: source) : drawn
        }
        let confirm = ownerConfirmBase.map { $0.replacingOccurrences(of: "albert6@bigdata.com.tw", with: login) }
        let accounts = OwnerCopyAccounts(from: from, to: to)
        return [("ask / \(name)", ask.joined(separator: "\n"), accounts), ("confirm / \(name)", confirm.joined(separator: "\n"), accounts)]
    }
}

private func ownerCorpusScreens() -> [(String, String)] {
    var screens: [(String, String)] = [("ask", ownerAskBase.joined(separator: "\n")),
                                       ("confirm", ownerConfirmBase.joined(separator: "\n"))]
    for name in ["owner-dialog-tmux-2026-12-08", "herdr-owner-dialog-read-2026-12-08", "owner-dialog-altscreen-clip-2026-12-09"] {
        if let text = try? String(contentsOfFile: "tests/supervisor/fixtures/\(name).txt", encoding: .utf8) { screens.append((name, text)) }
    }
    return screens
}

/// Every base screen with each insertion at the start, after the first word and at the end of each line,
/// plus whole-screen rewrites. Returns (class, text) so a class can be asked whether it ever mattered.
private func ownerCorpus() -> [(String, String, String)] {
    var out: [(String, String, String)] = []
    for (name, base) in ownerCorpusScreens() {
        let lines = base.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() where !line.isEmpty {
            let firstWord = line.drop(while: { $0 == " " }).firstIndex(of: " ") ?? line.endIndex
            for ins in ownerInsertions {
                for at in [line.startIndex, firstWord, line.endIndex] {
                    var edited = line
                    edited.insert(contentsOf: ins, at: at)
                    var copy = lines
                    copy[i] = edited
                    out.append(("insert \(ins.unicodeScalars.map { String($0.value, radix: 16) })", name, copy.joined(separator: "\n")))
                }
            }
        }
        out.append(("crlf", name, base.replacingOccurrences(of: "\n", with: "\r\n")))
        out.append(("nfd", name, base.decomposedStringWithCanonicalMapping))
        out.append(("middle dot U+0387", name, base.replacingOccurrences(of: "·", with: "\u{387}")))
        out.append(("space to U+A0", name, base.replacingOccurrences(of: " ", with: "\u{A0}")))
        out.append(("space to U+3000", name, base.replacingOccurrences(of: " ", with: "\u{3000}")))
        out.append(("trailing U+0301 on every line", name, lines.map { $0 + "\u{301}" }.joined(separator: "\n")))
    }
    // A rewrite that leaves a screen as it was (NFD of plain ASCII) tests nothing. Compared by UTF-8: Swift's
    // `!=` calls a canonically equivalent string equal, which would drop the NFD and U+0387 rewrites, whose
    // bytes did change and which are exactly what the corpus is for.
    let bases = Dictionary(uniqueKeysWithValues: ownerCorpusScreens())
    return out.filter { Array($0.2.utf8) != Array(bases[$0.1]!.utf8) }
}

func runOwnerParityDifferentialChecks() {
    OwnerDiff.scope = "unicode"
    let corpus = ownerCorpus()
    let baseScreens = Dictionary(uniqueKeysWithValues: ownerCorpusScreens())
    var bases: [String: Bool] = [:]
    var proofBases: [String: OwnerDialogReading] = [:]
    var mattered: [String: Int] = [:]
    var proofMattered: [String: Int] = [:]
    // OWNER_PARITY_DUMP=<file>: what the OLD reader answered on a sample of the corpus, for
    // rust/crates/owner-dialog/tests/unicode-golden.tsv (per class up to 3 screens the rewrite changed, 2 it did not).
    var dump: [String] = []
    var sampled: [String: (changed: Int, same: Int)] = [:]
    func hex(_ text: String) -> String { text.utf8.map { String(format: "%02x", $0) }.joined() }
    func word(_ reading: OwnerDialogReading) -> String {
        switch reading {
        case .success(let p): return "ok:\(p.stage.rawValue):\(p.rows.map(\.rawValue).joined(separator: ",")):\(p.cursor.rawValue)"
        case .failure(let skip): return "skip:\(skip.rawValue)"
        }
    }
    func record(_ kind: String, _ text: String, _ accounts: OwnerCopyAccounts, changed: Bool, always: Bool) {
        var taken = sampled[kind] ?? (0, 0)
        if always || (changed && taken.changed < 3) || (!changed && taken.same < 2) {
            if changed { taken.changed += 1 } else { taken.same += 1 }
            dump.append([kind, changed ? "1" : "0", hex(text), hex(accounts.to), accounts.from.map(hex) ?? "-",
                         word(legacyOwnerDialogProof(text, accounts: accounts))].joined(separator: "\t"))
        }
        sampled[kind] = taken
    }
    for (kind, name, text) in corpus {
        OwnerDiff.note = "\(kind) / \(name)"
        let base = baseScreens[name]!
        let accounts = ownerCorpusAccounts(name)
        let baseline = bases[name] ?? (legacyOwnerDialogScreen(base) != nil)
        let proofBase = proofBases[name] ?? legacyOwnerDialogProof(base, accounts: accounts)
        bases[name] = baseline
        proofBases[name] = proofBase
        if (legacyOwnerDialogScreen(text) != nil) != baseline { mattered[kind, default: 0] += 1 }
        let proofChanged = legacyOwnerDialogProof(text, accounts: accounts) != proofBase
        if proofChanged { proofMattered[kind, default: 0] += 1 }
        record(kind, text, accounts, changed: proofChanged, always: false)
        _ = ownerDialogScreen(text)
        _ = ownerDialogProof(text, accounts: accounts)
    }
    let accountCorpus = ownerAccountCorpus()
    var accountsMattered = 0
    for (name, text, accounts) in accountCorpus {
        OwnerDiff.note = "accounts: \(name)"
        if case .success = legacyOwnerDialogProof(text, accounts: accounts) { accountsMattered += 1 }
        record("accounts: \(name)", text, accounts, changed: true, always: true)
        _ = ownerDialogProof(text, accounts: accounts)
    }
    OwnerDiff.scope = "other"
    if let path = ProcessInfo.processInfo.environment["OWNER_PARITY_DUMP"] {
        try? (dump.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    let calls = OwnerDiff.lenientCalls, misses = OwnerDiff.lenientMisses
    let total = calls.values.reduce(0, +), missed = misses.values.reduce(0, +)
    print("parity buckets (lenient reads): " + calls.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    let proofs = OwnerDiff.proofCalls, proofMissed = OwnerDiff.proofMisses
    print("parity buckets (proof reads): " + proofs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    print("parity unicode corpus: \(corpus.count) screens, classes that changed the stage answer: \(mattered.count), the proof answer: \(proofMattered.count); \(accountCorpus.count) account spellings, \(accountsMattered) proved by the legacy walk")
    for s in OwnerDiff.samples { print("parity MISMATCH sample: \(s)") }
    check("parity: every lenient read equals the legacy reader's (\(total) reads, \(missed) differ)", total > 0 && missed == 0)
    check("parity: ownerproof static population is 25755 lenient reads (\(calls["proof.static"] ?? 0))", calls["proof.static"] == 25755)
    // 11 direct + 7 sessionScreenMenuMark + 1 sessionScreenMenuOpen (ownerdialogchecks.swift:94, a wrapper
    // of the mark the plan's count of 30 left out) + 12 ownerDialogProof, each making one lenient read.
    check("parity: ownerdialog static population is 31 lenient reads (\(calls["dialog.static"] ?? 0))", calls["dialog.static"] == 31)
    check("parity: the press, the replay and the rest of the suite were reached (drive \(calls["proof.drive"] ?? 0), replay \(calls["dialog.replay"] ?? 0), other \(calls["other"] ?? 0))",
          (calls["proof.drive"] ?? 0) > 0 && (calls["dialog.replay"] ?? 0) > 0 && (calls["other"] ?? 0) > 0)
    check("parity: unicode corpus agrees with the legacy reader (\(corpus.count) screens, \(misses["unicode"] ?? 0) differ)",
          corpus.count >= 2000 && calls["unicode"] == corpus.count + (proofs["unicode"] ?? 0) && (misses["unicode"] ?? 0) == 0)
    check("parity: unicode corpus premises (\(mattered.count) classes changed the legacy answer, want at least 3)",
          mattered.count >= 3)
    check("parity: every proof read equals the legacy proof, reason word included (\(proofs.values.reduce(0, +)) reads, \(proofMissed.values.reduce(0, +)) differ)",
          !proofs.isEmpty && proofMissed.values.reduce(0, +) == 0)
    check("parity: ownerproof static population is 25755 proof reads (\(proofs["proof.static"] ?? 0))", proofs["proof.static"] == 25755)
    check("parity: ownerdialog static population is 12 proof reads (\(proofs["dialog.static"] ?? 0))", proofs["dialog.static"] == 12)
    check("parity: the press and the rest of the suite read proofs too (drive \(proofs["proof.drive"] ?? 0), other \(proofs["other"] ?? 0))",
          (proofs["proof.drive"] ?? 0) > 0 && (proofs["other"] ?? 0) > 0)
    check("parity: unicode corpus proofs (\(proofs["unicode"] ?? 0) reads) premises: \(proofMattered.count) classes changed the legacy proof, \(accountsMattered) of \(accountCorpus.count) account spellings were proved",
          proofs["unicode"] == corpus.count + accountCorpus.count && proofMattered.count >= 3 && accountsMattered >= 3)
}

#endif
