import Foundation

// The fake `/model` menu the walk in SessionModelPick.swift is driven against, shared by
// sessionmodelchecks.swift and sessionmodelreceiptchecks.swift. Why it is to be distrusted, and the
// real captures that keep it honest, are in sessionmodelchecks.swift.

/// The footer under an entry. The two reworded ones are releases that do not exist: a footer
/// nothing can be read off, with and without the cancel words.
enum FakeFooter {
    case v2_1_325, v2_1_332, rewordedWithEsc, rewordedNoEsc
}

let fakeTop = ["Default (recommended)", "Opus 5.5", "Fable 5.2", "Sonnet 5.5", "Haiku 5.5"]
let fakeMore = ["Fable 5.1", "Haiku 4.5", "Sonnet 5", "Opus 5", "Fable 5", "Opus 4.8",
                "Opus 4.7", "Opus 4.6", "Sonnet 4.6"]
let fakeEffortWords = ["Low", "Medium", "High", "xHigh", "Max"]

final class FakeModelMenu {
    var top = fakeTop
    var more = fakeMore
    var current = "Opus 5.5"
    var startEffort = 1
    var noEffort: Set<String> = []
    /// Earlier picks' confirmations, each under its own `❯ /model` echo.
    var staleReceipts: [String] = []
    /// How many lines the closed screen shows: every line printed scrolls the whole window up by one,
    /// as a full tmux pane does. The open menu is drawn whole (its reading has the real captures).
    var paneHeight: Int?
    /// How many reads after `s` closes the menu show this pick's echo without its result line yet.
    var resultLag = 0
    private(set) var resultLagLeft = 0
    /// `s` is refused by a PreModelSwitch hook giving this reason.
    var blockedReason: String?
    var paneReadable = true
    var opens = true
    var frozen = false
    var silentClose = false
    var savedDefault = false
    var footerStyle = FakeFooter.v2_1_325
    var omitEffortInReceipt = false
    /// A window mid-turn: an Esc that reaches it with no menu open interrupts the work.
    var busy = false
    var interruptions = 0
    /// Faults, one per way out of the walk.
    var injectRefused = false
    var hidesCursor = false
    var freezeAfterDowns: Int?
    var ignoresEffortKeys = false
    var ignoresSessionKey = false
    var refusesSessionByte = false
    var brokenItemFooter = false
    private var downs = 0
    /// How much longer than asked every wait takes, to run the walk into its time limit.
    var timeScale = 1.0
    /// `/model` is not taken, and the screen then ends on a bare "Select model" line of output.
    var echoesTitle = false
    /// Text in the transcript above the prompt (a quoted menu). The closed screen then draws the
    /// composer's border too, so the quote sits above it as it does in a real window.
    var quote: String?
    /// How many reads after `/model` opens the menu still show the screen from before it.
    var paintLag = 0
    private var lagLeft = 0
    private(set) var firstByte: UInt8?
    /// What a wide pane prints in the right-hand column of the confirmation's own row.
    var rightColumn = ""
    /// How many `record()` reads after a menu closes do not see its records yet.
    var recordLag = 0
    private var recordLagLeft = 0
    private var recordsShownBefore = 0
    /// A transcript that never gets this run's records (a wrong file bound, a release that stopped
    /// writing them): every `record()` read is `.none`.
    var recordsNothing = false
    /// Every record is a command with no output of its own (pending), or written twice (several).
    var recordsCommandOnly = false
    var recordsTwice = false
    /// The screen cannot be read once `s` has been pressed (a failing capture after the menu closed).
    var unreadableAfterS = false
    /// Changes every closed screen read after the first one that follows `s`: a line printed under the
    /// confirmation, or the whole thing scrolled away.
    var laterScreen: ((String) -> String)?
    private var postSReads = 0
    /// The transcript past the mark, as Claude Code writes it: a `/model` command record and its
    /// output record per closed menu, in step with the echo and result on the screen.
    private var records: [String] = []

    private(set) var open = false
    private var expanded = false
    private var cursor = 0
    private var viewStart = 0
    private var effortIndex = 1
    private var effortTouched = false
    /// What this run printed: each closed menu's `❯ /model` echo and its `⎿` result line.
    private var transcript: [String] = []
    private var pending: [UInt8] = []

    var pushes = 0, injects = 0, sPresses = 0, escapes = 0, lefts = 0, rights = 0
    /// Enter on a collapsed More models row: the one safe place.
    var safeEnters = 0
    /// Enter anywhere else, which saves the default (or collapses): the violation count.
    var unsafeEnters = 0

    private struct Row { var number: Int?; var label: String }
    private var rows: [Row] {
        var all = top.enumerated().map { Row(number: $0.offset + 1, label: $0.element) }
        all.append(Row(number: nil, label: "More models"))
        if expanded { all += more.enumerated().map { Row(number: top.count + $0.offset + 1, label: $0.element) } }
        return all
    }
    private var effortShown: Bool { rows[cursor].number != nil && !noEffort.contains(rows[cursor].label) }

    func inject() -> SessionInputInjection {
        injects += 1
        // The line ends in Return, and with a menu already open it is the menu that takes it.
        if open { plain(13); return .done }
        guard opens else { return .done }
        open = true
        lagLeft = paintLag
        expanded = more.contains(current)
        cursor = rows.firstIndex { $0.label == current } ?? 0
        viewStart = 0
        settleView()
        effortIndex = startEffort
        effortTouched = false
        return injectRefused ? .failed(5, .nothing) : .done
    }

    func push(_ byte: UInt8) -> Bool {
        pushes += 1
        if firstByte == nil { firstByte = byte }
        if refusesSessionByte, byte == 0x73 { return false }
        if pending == [0x1B] {
            if byte == 0x5B { pending.append(byte); return true }
            pending = []
            escape()
        } else if pending.count == 2 {
            pending = []
            arrow(byte)
            return true
        }
        if byte == 0x1B { pending = [byte] } else { plain(byte) }
        return true
    }

    /// A lone Esc is only an Esc once the terminal has waited long enough for a sequence to follow.
    func slept(_ seconds: TimeInterval) {
        if pending == [0x1B], seconds >= 0.15 { pending = []; escape() }
    }

    private func settleView() {
        if cursor < viewStart { viewStart = cursor }
        if cursor > viewStart + 10 { viewStart = cursor - 10 }
    }

    private func escape() {
        guard open else {
            if busy { interruptions += 1 }
            return
        }
        escapes += 1
        close("Kept model as \(rows[cursor].label)")
    }

    private func close(_ result: String?) {
        open = false
        transcript.append("❯ /model")
        if let result { transcript.append("  ⎿  " + result) }
        guard !recordsNothing else { return }
        recordsShownBefore = records.count
        for _ in 0 ..< (recordsTwice ? 2 : 1) {
            let id = "fake-command-\(records.count)"
            records.append(fakeRecordLine(["type": "user", "uuid": id, "isSidechain": false,
                                           "message": ["content": "<command-name>/model</command-name>"]]))
            if let result, !recordsCommandOnly {
                records.append(fakeRecordLine(["type": "user", "uuid": id + "-out", "parentUuid": id,
                                               "isSidechain": false,
                                               "message": ["content": "<local-command-stdout>\(result)</local-command-stdout>"]]))
            }
        }
        recordLagLeft = recordLag
    }

    /// What the transcript past the mark says, read the way the supervisor reads it.
    func record() -> ModelPickRecord? {
        var seen = records
        if recordLagLeft > 0 {
            recordLagLeft -= 1
            seen = Array(records.prefix(recordsShownBefore))
        }
        return modelPickRecord(added: seen.map { $0 + "\n" }.joined())
    }

    private func arrow(_ byte: UInt8) {
        guard open else { return }
        switch byte {
        case 0x42:
            guard !frozen, downs < freezeAfterDowns ?? Int.max else { return }
            downs += 1
            cursor = (cursor + 1) % rows.count
            if cursor == 0 { viewStart = 0 }
            settleView()
        case 0x43 where effortShown && !ignoresEffortKeys:
            rights += 1
            effortIndex = min(effortIndex + 1, 4)
            effortTouched = true
        case 0x44 where effortShown && !ignoresEffortKeys:
            lefts += 1
            effortIndex = max(effortIndex - 1, 0)
            effortTouched = true
        default: break
        }
    }

    private func plain(_ byte: UInt8) {
        guard open else { return }
        let row = rows[cursor]
        if byte == 13 {
            if row.number == nil, !expanded {
                expanded = true
                safeEnters += 1
            } else {
                unsafeEnters += 1
                if row.number == nil { expanded = false } else {
                    close("Set model to \(row.label) and saved as your default for new sessions")
                }
            }
        } else if byte == 0x73 {
            sPresses += 1
            guard !ignoresSessionKey else { return }
            guard row.number != nil else { return }
            guard !silentClose else { return close(nil) }
            if let blockedReason {
                return close("Model switch to \(row.label) was blocked by a PreModelSwitch hook: " + blockedReason)
            }
            resultLagLeft = resultLag
            let level = effortTouched && !omitEffortInReceipt ? " with \(fakeEffortWords[effortIndex].lowercased()) effort" : ""
            // The real wording of a pick that was saved as the default (nativemodelchecks.swift `real`).
            close((savedDefault
                ? "Set model to \(row.label) and saved as your default for new sessions" + level
                : "Set model to \(row.label) for this session only" + level) + rightColumn)
        }
    }

    func capture() -> String? {
        guard paneReadable, !(unreadableAfterS && sPresses > 0) else { return nil }
        var lines = ["▐▛███▛█   Claude Code v2.1.325", "❯ an earlier prompt"]
        if let quote { lines += quote.components(separatedBy: "\n") }
        for receipt in staleReceipts { lines += ["❯ /model", "  ⎿  " + receipt] }
        var printed = transcript
        if !open, resultLagLeft > 0 {
            resultLagLeft -= 1
            printed.removeLast()
        }
        lines += printed
        if busy { lines.append("✻ Running… (esc to interrupt)") }
        func closedScreen() -> String {
            let echo = echoesTitle && injects > 0 ? ["  Select model"] : []
            let rule = String(repeating: "─", count: 60)
            let prompt = quote == nil ? ["❯ "] : [rule, "❯ ", rule]
            let screen = (lines + prompt + echo).suffix(paneHeight ?? Int.max).joined(separator: "\n")
            guard sPresses > 0, let laterScreen else { return screen }
            postSReads += 1
            return postSReads > 1 ? laterScreen(screen) : screen
        }
        guard open else { return closedScreen() }
        if lagLeft > 0 {
            lagLeft -= 1
            return closedScreen()
        }
        lines += ["▔▔▔▔ tmux detected · scroll with PgUp/PgDn ▔", "   Select model",
                  "   Switch between Claude models. Your pick becomes the default for new sessions.",
                  "   specify with --model."]
        let all = rows
        let end = min(all.count, viewStart + 11)
        for index in viewStart ..< end {
            let prefix = index == cursor && !hidesCursor ? "❯ " : (index == viewStart && viewStart > 0 ? "↑ "
                : (index == end - 1 && end < all.count ? "↓ " : "  "))
            let row = all[index]
            if let number = row.number {
                let name = (row.label + (row.label == current ? " ✔" : "")).padding(toLength: 26, withPad: " ", startingAt: 0)
                lines.append("   \(prefix)\("\(number).".padding(toLength: 4, withPad: " ", startingAt: 0))\(name)Some description")
            } else {
                lines.append("   \(prefix)\(expanded ? "▾" : "▸")   More models")
            }
        }
        if end < all.count { lines.append("      … +\(all.count - end) models") }
        if effortShown { lines.append("   ◐ \(fakeEffortWords[effortIndex]) effort (default) ←/→ to adjust") }
        let onMore = all[cursor].number == nil
        let moreFooter = expanded ? "Enter to collapse · Esc to cancel" : "Enter to expand · Esc to cancel"
        let footer: String
        switch footerStyle {
        case .v2_1_325:
            footer = onMore ? moreFooter : "Enter to set as default · s to use this session only · Esc to cancel"
        case .v2_1_332:
            footer = onMore ? moreFooter : "s to use this session only · Enter to save · Esc to cancel"
        case .rewordedWithEsc: footer = "Press Return to confirm · Esc to cancel"
        case .rewordedNoEsc: footer = "Press Return to confirm"
        }
        lines.append("   " + (brokenItemFooter && !onMore ? moreFooter : footer))
        return lines.joined(separator: "\n")
    }
}

struct PickRun {
    var outcome: SessionModelPickOutcome
    var menu: FakeModelMenu
}

func runPick(_ model: String?, effort: String? = nil,
             menu: FakeModelMenu = FakeModelMenu(),
             settings: (() -> ModelSettingsFingerprint?)? = nil, record: Bool = false) -> PickRun {
    var clock = 0.0
    let request = SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6,
                                      intent: sessionModelRequestIntent, composerOnly: true,
                                      model: model, effort: effort)
    let outcome = runSessionModelPick(
        request, capture: { menu.capture() }, push: { menu.push($0) }, inject: { menu.inject() },
        settings: settings, record: record ? { menu.record() } : nil,
        sleep: { clock += $0 * menu.timeScale; menu.slept($0) },
        now: { Date(timeIntervalSince1970: 1_800_000_000 + clock) })
    return PickRun(outcome: outcome, menu: menu)
}

/// One JSONL line of a fake transcript, slashes left as they are: Claude Code writes with
/// `JSON.stringify`, which does not escape them, and the reader's byte prefilter looks for the tags as is.
func fakeRecordLine(_ object: [String: Any]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: object,
                                                  options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(),
           as: UTF8.self)
}
