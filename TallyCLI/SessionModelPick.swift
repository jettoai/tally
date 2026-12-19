import Foundation

// CHANGING ONE WINDOW'S MODEL WITHOUT TOUCHING THE SHARED SETTINGS: the supervisor half of `tally
// session model`. Claude Code's `/model` menu has two ways out. Enter makes the pick the default for
// every new session (it writes the shared settings.json), `s` applies it to that window only. Typing
// `/model <name>` takes the first way, which is the one this verb exists to avoid, so the menu is
// driven by hand: open it, walk the cursor to the target, adjust the effort, press `s`.
//
// IT CAN ONLY BE DRIVEN BY LOOKING. Keys go in through TIOCSTI like every other byte this supervisor
// types, but TIOCSTI cannot read the screen back, and "walk to the entry" and "say what the menu
// offered when there is no such entry" both need the screen. So the screen is read with `tmux
// capture-pane` on the pane this supervisor runs in (or a read over the herdr core socket for its herdr terminal),
// and a session in neither is refused with nothing typed. The alternative (typing the name) is the
// very thing being avoided.
//
// THE CURSOR IS WALKED, NOT COUNTED. The menu wraps, More models hides ten entries behind a
// scrolling window ("... +4 models"), and the list differs by plan and by release, so a table of
// key counts would rot. Every step re-reads the row under the cursor; Enter is pressed only on a
// collapsed More models row (anywhere else it would save the default), and a lap that never
// reaches the target ends in Esc with the menu text returned to the caller.
//
// ONE SHAPE OF FAILURE ONLY: when a screen anchor is missing (Claude Code words these strings, not
// us), the answer is a refusal and an Esc, never a guess. The reading is SessionModelScreen.swift,
// measured on 2.1.325 and again on 2.1.332, whose reworded footer left every pick's menu open.
// WHATEVER CAN BE SEEN IS CLOSED: every way out after `/model` was typed goes through `closeOurMenu`,
// which presses Esc only on a screen just read as showing a menu (in a busy window an Esc with no
// menu open interrupts the turn) and reads back that it is gone. Not covered: a menu that first
// appears after the pick has answered.
//
// COST: this runs synchronously on the poll thread, so the tick is late by up to
// `sessionModelPickLimit` seconds, against 1.1s for the worst plain send. The child is unaffected
// (it keeps running); only badges and restart decisions wait, the argument SessionInput.swift makes.

/// The request intent `tally session model` writes (`SessionInputRequest.intent`).
let sessionModelRequestIntent = "model"

/// The levels the menu's effort row steps through, lowest first. Both ends clamp rather than wrap.
let sessionModelEffortLadder = ["low", "medium", "high", "xhigh", "max"]

private let keyDown: [UInt8] = [0x1B, 0x5B, 0x42]
private let keyRight: [UInt8] = [0x1B, 0x5B, 0x43]
private let keyLeft: [UInt8] = [0x1B, 0x5B, 0x44]
private let keyEscape: [UInt8] = [0x1B]
private let keyEnter: [UInt8] = [13]
private let keySession: [UInt8] = [0x73]

/// How long the whole walk may take before it gives up with an Esc.
let sessionModelPickLimit: TimeInterval = 20
/// How long a redraw is waited for after a key.
let sessionModelRedrawWait: TimeInterval = 1
/// How long the menu may take to appear after `/model`, and the result after `s`. The second is the
/// transcript record's wait (SessionModelRecord.swift): 170 picks put the record at most 6.81s, p95
/// 5.96s, after the tick began, the walk included (B-5943, 2026-12-02).
let sessionModelOpenWait: TimeInterval = 3
let sessionModelReceiptWait: TimeInterval = 8
/// Between two screen reads while waiting, and after a lone Esc (which a TUI holds back while it
/// waits to see whether an escape sequence follows).
let sessionModelPollGap: TimeInterval = 0.06
let sessionModelEscapeGap: TimeInterval = 0.15
/// Most key presses spent on locating or reaching an entry (a full lap is 15).
let sessionModelStepLimit = 40

/// What a model pick's answer says beyond its outcome, as ONE line for ~/.tally/logs/input.log
/// (grep `input=model-detail`). The caller of a pick that was queued has left long before it is
/// served, so the menu text of a refusal reaches nobody but this file.
func sessionModelDetailLine(pid: String, outcome: String, detail: String, receiptRead: String? = nil,
                            now: Date = Date()) -> String {
    let flat = detail.components(separatedBy: "\n").joined(separator: " | ")
    return "\(ISO8601DateFormatter().string(from: now)) pid=\(pid) input=model-detail "
        + "outcome=\(outcome) " + (receiptRead.map { "receipt-read=\($0) " } ?? "")
        + "detail=\(String(flat.prefix(1500)))\n"
}

// MARK: - What `s` must not touch

/// The keys Claude Code writes when a pick leaks out of one window (anthropics/claude-code#86873: `s`
/// kept the model to the window but still wrote the effort, under a receipt that says "this session
/// only"). Compared, never printed.
let sessionModelSettingsKeys = ["model", "effortLevel", "modelSettings"]

struct ModelSettingsFingerprint: Equatable {
    var keys: [String: Data]
    var file: Data
}

/// Those keys in the settings.json of the account `environment` names (`CLAUDE_CONFIG_DIR`, else
/// ~/.claude; symlinks resolved), or nil when it cannot be read. The CHILD's environment, not ours.
func modelSettingsFingerprint(environment: [String: String] = ProcessInfo.processInfo.environment)
    -> ModelSettingsFingerprint? {
    let home = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        ?? NSHomeDirectory() + "/.claude"
    let path = URL(fileURLWithPath: home).appendingPathComponent("settings.json").resolvingSymlinksInPath()
    guard let file = try? Data(contentsOf: path),
          let object = (try? JSONSerialization.jsonObject(with: file)) as? [String: Any] else { return nil }
    var keys: [String: Data] = [:]
    for key in sessionModelSettingsKeys {
        keys[key] = object[key].flatMap { try? JSONSerialization.data(withJSONObject: [$0], options: .sortedKeys) }
            ?? Data()
    }
    return ModelSettingsFingerprint(keys: keys, file: file)
}

// MARK: - Matching a name to an entry

/// A model name as comparable text: lower case, `claude-` dropped, dashes and underscores as
/// spaces, and a run of numeric words joined with dots, so `fable-5-1`, `claude-fable-5-1` and
/// `Fable 5.1` are one string.
func normalizeModelQuery(_ raw: String) -> String {
    var words = raw.lowercased().trimmingCharacters(in: .whitespaces)
        .replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        .split(separator: " ").map(String.init)
    if words.first == "claude" { words.removeFirst() }
    var joined: [String] = []
    for word in words {
        if let last = joined.last, last.allSatisfy({ $0.isNumber || $0 == "." }),
           word.allSatisfy({ $0.isNumber }) {
            joined[joined.count - 1] = last + "." + word
        } else {
            joined.append(word)
        }
    }
    return joined.joined(separator: " ")
}

/// Whether the entry `label` is what `query` names.
///   - `default` names only the Default row;
///   - a bare family (`opus`) names only a TOP-LEVEL entry of that family, because the entries
///     under More models are older releases;
///   - anything with a version must equal the entry's name, top level or not.
func modelMenuMatches(query: String, label: String, topLevel: Bool) -> Bool {
    let wanted = normalizeModelQuery(query)
    let name = normalizeModelQuery(label)
    if wanted == "default" { return name.hasPrefix("default") }
    if wanted.contains(where: { $0.isNumber }) { return name == wanted }
    return topLevel && name.split(separator: " ").first.map(String.init) == wanted
}

// MARK: - Driving it

struct SessionModelPickOutcome: Equatable {
    var outcome: SessionInputOutcome
    var detail: String?
    /// Whether `/model` reached the composer, which is what the draft note in the log turns on.
    var typed: Bool
    /// The menu as the screen showed it BEFORE it was closed, when a refusal had one open (the same
    /// text `detail` ends with, kept apart for `tally session model --json`).
    var menuText: String? = nil
    /// After `s`, where the result was read and how soon: `record:<seconds>s`, `screen:no-transcript`,
    /// `screen:no-record`, or `timeout:` and what the transcript held then (`no-transcript` without
    /// one). For input.log, so the wait can be tightened on real picks.
    var receiptRead: String? = nil
    /// What the pick's writes left in the composer or menu, read from the one permit every write of
    /// the pick shared: `/model` and each key. `.partial` is a key cut half-way or a menu left open.
    var written: FfiWriteState = .nothing
}

/// One try at reading the screen. A failed read in tmux is not the same as having no screen to read,
/// and a herdr screen the core marked partial is neither.
enum PaneReading: Equatable {
    case text(String)
    case outsideTmux
    /// `reason` is a fixed word for the log: `spawn`, `timeout`, `exit` or `empty`.
    case unreadable(_ reason: String, rc: Int32? = nil)
    /// The core marked this screen incomplete (a herdr Core terminal taken back after a crash): it
    /// can show a menu, never that there is none, so it is not a `.text` and `text` stays nil.
    case partial(String)

    var text: String? { if case .text(let text) = self { return text }; return nil }
}

/// What a `capture-pane` run says about the screen.
func paneReading(_ run: CommandRun) -> PaneReading {
    switch run {
    case .output(let text): return text.isEmpty ? .unreadable("empty") : .text(text)
    case .spawnFailed: return .unreadable("spawn")
    case .timedOut: return .unreadable("timeout")
    case .exited(let rc): return .unreadable("exit", rc: rc)
    }
}

/// The refusal for a supervisor outside tmux, or nil when it runs in a pane. Asked before a terminal
/// is opened, so nothing can have been typed.
func sessionModelPickNoTmux(environment: [String: String]) -> SessionModelPickOutcome? {
    guard sessionModelPaneMissing(environment) else { return nil }
    return SessionModelPickOutcome(
        outcome: .refusedModelNoTmux,
        detail: "this window runs outside tmux and herdr, so its screen cannot be read; nothing was typed",
        typed: false)
}

/// Production wiring: real screen, real terminal, real clock, and the child's transcript (nil when
/// the supervisor has not bound one, which leaves the screen as the only read).
func runSessionModelPick(_ request: SessionInputRequest, draft: SessionInputDraftGuard,
                         environment: [String: String], transcript: URL? = nil) -> SessionModelPickOutcome {
    // The SUPERVISOR's environment, not `environment` (the child's, for the settings guard): the
    // screen read goes through the supervisor's own TMUX_PANE or HC_TERMINAL_ID (`tmuxPaneCapture`).
    if let refused = sessionModelPickNoTmux(environment: ProcessInfo.processInfo.environment) { return refused }
    let fd = open("/dev/tty", O_RDWR)
    guard fd >= 0 else {
        let code = errno
        return SessionModelPickOutcome(
            outcome: .failedTTY, detail: "errno \(code): \(String(cString: strerror(code)))",
            typed: false)
    }
    defer { close(fd) }
    // ONE PERMIT FOR THE WHOLE PICK: `/model` and every key write through it, so its state is what the
    // pick left behind and a key cut half-way is visible to it (60 s outlasts the pick's own limit).
    let permit = unrequestedWritePermit()
    return runSessionModelPick(
        request, capture: { tmuxPaneCapture().text },
        push: { TtyInjectSink.inject(fd, $0) },
        inject: { injectSessionInput("/model", draft: draft, permit: permit) },
        settings: { modelSettingsFingerprint(environment: environment) },
        record: modelPickRecordReader(transcript: transcript), permit: permit,
        sleep: { usleep(useconds_t($0 * 1_000_000)) }, now: Date.init)
}

/// Walk the menu to `request.model` (and `request.effort`) and press `s`. Everything outside is
/// injected so a suite can drive it against a fake menu with no terminal and no clock.
///
/// NOTHING IS TYPED UNLESS THE SCREEN CAN BE READ and shows no menu, and nothing but `/model` is
/// typed unless the menu is then seen open. After that no ending leaves a menu it can see open, and
/// a refusal says which it was (`menu-closed=`, grep input.log).
func runSessionModelPick(_ request: SessionInputRequest, capture: () -> String?,
                         push: (UInt8) -> Bool, inject: () -> SessionInputInjection,
                         settings: (() -> ModelSettingsFingerprint?)? = nil,
                         record: (() -> ModelPickRecord?)? = nil,
                         permit: FfiWritePermit = unrequestedWritePermit(),
                         sleep: (TimeInterval) -> Void, now: () -> Date) -> SessionModelPickOutcome {
    var typed = false
    var receiptRead: String?
    // What `inject` itself reported, for a caller whose `/model` did not go through `permit`; the
    // permit's own state is read first because it covers `/model` and every key after it.
    var injected = FfiWriteState.nothing
    func finish(_ outcome: SessionInputOutcome, _ detail: String?, menuText: String? = nil)
        -> SessionModelPickOutcome {
        SessionModelPickOutcome(outcome: outcome, detail: detail, typed: typed, menuText: menuText,
                                receiptRead: receiptRead,
                                written: permit.state() == .nothing ? injected : permit.state())
    }
    guard let model = request.model, !model.isEmpty else {
        return finish(.refusedModelMissing, "the request names no model")
    }
    let wanted = request.effort?.lowercased()
    if let wanted, !sessionModelEffortLadder.contains(wanted) {
        return finish(.refusedModelMissing, "\"\(wanted)\" is not an effort level the /model menu "
            + "offers (\(sessionModelEffortLadder.joined(separator: ", ")))")
    }
    guard let base = capture() else {
        return finish(.refusedModelScreen, "cannot read this session's screen (it has to run inside "
            + "tmux or herdr); nothing was typed")
    }
    // The loose reading: `/model` ends in Return, which on a menu saves the default. Whoever opened
    // this one may still be choosing, so it is not closed either. An empty baseline lets a title with
    // entries under it count, for a footer that lost the cancel words.
    guard !modelMenuPresent(base, baseline: "") else {
        return finish(.refusedModelScreen, "a /model menu is already open in that window; nothing was typed")
    }
    let deadline = now().addingTimeInterval(sessionModelPickLimit)

    /// One key per call, its bytes back to back: a wait inside an arrow's escape sequence lets the
    /// TUI read a lone Esc (closing the menu) and leave the rest in the composer as typed text.
    func press(_ key: [UInt8], gap: TimeInterval = sessionInputByteGap) -> Bool {
        pressUnrequestedKey(key, gap: gap, push: push, permit: permit, sleep: sleep)
    }
    var lastText = base
    /// Read the screen until `accept` likes it. nil on timeout, and `lastText` keeps the last read.
    /// `unread` is asked on a read that failed, and a true from it ends the wait with no screen.
    func wait(_ timeout: TimeInterval, _ accept: (String, ModelMenuScreen?) -> Bool,
              unread: (() -> Bool)? = nil) -> (String, ModelMenuScreen?)? {
        let stop = now().addingTimeInterval(timeout)
        while true {
            if let text = capture() {
                lastText = text
                let screen = modelMenuScreen(text)
                if accept(text, screen) { return (text, screen) }
            } else if unread?() == true {
                return (lastText, nil)
            }
            guard now() < stop else { return nil }
            sleep(sessionModelPollGap)
        }
    }
    func menuText(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        let from = lines.lastIndex { $0.contains("Select model") } ?? max(0, lines.count - 15)
        return lines[from...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: "\n")
    }
    func menuGone(_ text: String) -> Bool { !modelMenuPresent(text, baseline: base) }
    /// Closes a menu if the screen shows one, with at most two Escs, each pressed only on a fresh
    /// read that shows it. `seen` is the menu as first found (nil: none was seen, no key pressed);
    /// `closed` is false when it is still there, or the screen could not be read to tell.
    func closeOurMenu() -> (seen: String?, closed: Bool) {
        var seen: String?
        for _ in 0 ..< 2 {
            guard let text = capture() else { return (seen, false) }
            lastText = text
            if menuGone(text) { return (seen, true) }
            seen = seen ?? menuText(text)
            // Its own permit: the shared one may have run out its 60 s, and its state stays the walk's.
            _ = pressUnrequestedKey(keyEscape, gap: sessionModelEscapeGap, push: push,
                                    permit: unrequestedWritePermit(), sleep: sleep)
            if wait(sessionModelRedrawWait, { text, _ in menuGone(text) }) != nil { return (seen, true) }
        }
        return (seen, false)
    }
    func closedNote(_ closed: Bool) -> String {
        closed ? "menu-closed=true"
            : "menu-closed=false (the /model menu may still be open; two Esc at most were sent)"
    }
    /// For an ending that saw no menu: silent, unless the screen could not be read to be sure.
    func unreadNote(_ closed: Bool) -> String { closed ? "" : "\n" + closedNote(false) }
    /// A refusal with the menu open: close it, and hand back the menu as it was before that.
    func bail(_ outcome: SessionInputOutcome, _ detail: String) -> SessionModelPickOutcome {
        // A screen not read since `/model` was typed is only the conversation: kept out of the log.
        let shown = lastText == base ? "" : menuText(lastText)
        return finish(outcome, detail + "\n" + closedNote(closeOurMenu().closed) + "\n" + shown,
                      menuText: shown.isEmpty ? nil : shown)
    }

    typed = true
    let line = inject()
    injected = line.written
    guard case .done = line else {
        // Unless the terminal held the whole line, part of it, Return included, may have landed.
        return bail(.refusedModelScreen, "the terminal did not take the /model line")
    }
    guard var screen = wait(sessionModelOpenWait, { $1 != nil })?.1 else {
        // One more look: it may be open and unreadable, or have arrived late.
        let left = closeOurMenu()
        guard let menu = left.seen else {
            let screenText = menuText(lastText)
            return finish(.refusedModelScreen, "the /model menu did not open (the line may be left in "
                + "the composer)" + unreadNote(left.closed) + "\n" + screenText,
                          menuText: lastText == base ? nil : screenText)
        }
        return finish(.refusedModelScreen, "the /model menu opened but could not be read (Claude Code "
            + "may have reworded it)\n" + closedNote(left.closed) + "\n" + menu, menuText: menu)
    }
    var seen: [Int: String] = [:]
    var topCount: Int?
    func note(_ screen: ModelMenuScreen) {
        for row in screen.rows { if case .item(let number) = row.kind { seen[number] = row.label } }
        topCount = modelMenuTopCount(screen) ?? topCount
    }
    note(screen)

    /// One move along the list: expand a collapsed More models row (the one place Enter is safe),
    /// otherwise step down. Returns the redrawn screen, or nil when it did not redraw.
    func advance() -> ModelMenuScreen? {
        guard let row = screen.cursor else { return nil }
        let expanding = row.kind == .moreCollapsed
        guard press(expanding ? keyEnter : keyDown) else { return nil }
        let next = wait(sessionModelRedrawWait) { _, redrawn in
            guard let at = redrawn?.cursor else { return false }
            return expanding ? at.kind == .moreExpanded : at.key != row.key
        }?.1
        if let next { note(next) }
        return next
    }

    // A full lap, to learn what the menu holds and to catch an ambiguous name before any key that
    // matters is pressed.
    guard let start = screen.cursor else { return bail(.refusedModelScreen, "no cursor row on the menu") }
    var steps = 0
    var movedDown = false
    while steps < sessionModelStepLimit, now() < deadline {
        let expanding = screen.cursor?.kind == .moreCollapsed
        guard let next = advance() else {
            return bail(.refusedModelScreen, "the menu did not redraw after a key")
        }
        screen = next
        steps += 1
        movedDown = movedDown || !expanding
        if movedDown, screen.cursor?.key == start.key { break }
    }
    guard now() < deadline else { return bail(.refusedModelScreen, "timed out reading the menu") }

    let top = topCount ?? Int.max
    let hits = seen.filter { modelMenuMatches(query: model, label: $0.value, topLevel: $0.key <= top) }
        .sorted { $0.key < $1.key }
    let listing = "entries seen:\n" + seen.sorted { $0.key < $1.key }
        .map { "\($0.key). \($0.value)" }.joined(separator: "\n")
    guard let target = hits.first else {
        return bail(.refusedModelMissing, "no entry named \"\(model)\"\n" + listing)
    }
    guard hits.count == 1 else {
        return bail(.refusedModelMissing, "ambiguous: \"\(model)\" names "
            + hits.map { $0.value }.joined(separator: ", ") + "\n" + listing)
    }

    var reach = 0
    while screen.cursor?.key != String(target.key) {
        guard reach < sessionModelStepLimit, now() < deadline else {
            return bail(.refusedModelMissing, "could not reach \"\(target.value)\"\n" + listing)
        }
        guard let next = advance() else {
            return bail(.refusedModelScreen, "the menu did not redraw after a key")
        }
        screen = next
        reach += 1
    }

    if let wanted {
        guard screen.effort != nil else {
            return bail(.refusedModelMissing, "\"\(target.value)\" offers no effort setting")
        }
        // Left to the floor, then right to the level: the row clamps at both ends.
        for _ in 0 ..< sessionModelEffortLadder.count - 1 { _ = press(keyLeft) }
        for _ in 0 ..< (sessionModelEffortLadder.firstIndex(of: wanted) ?? 0) { _ = press(keyRight) }
        guard let adjusted = wait(sessionModelRedrawWait, { $1?.effort == wanted })?.1 else {
            return bail(.refusedModelMissing, "the effort row did not settle on \(wanted)")
        }
        screen = adjusted
    }
    guard let fresh = wait(sessionModelRedrawWait, { $1?.cursor?.key == String(target.key) })?.1,
          fresh.footer == .setDefault else {
        return bail(.refusedModelScreen, "the cursor is not on \"\(target.value)\" with the "
            + "session-only footer; refusing to press s")
    }

    let settingsBefore = settings?()
    guard press(keySession) else { return bail(.refusedModelScreen, "the terminal refused `s`") }
    let pressedAt = now()
    // WHOSE RESULT, FROM THE TRANSCRIPT (SessionModelRecord.swift): the record past the mark is this
    // pick's, and it is read whether or not the screen can be (a stdout record is written only once the
    // menu has closed). The screen decides only with no transcript, or with nothing past the mark by
    // the time limit, and then by the FIRST screen that showed the menu gone with this pick's
    // confirmation, not the last one: a line or a scroll after it must not take it back, but a refusal the
    // last screen shows does (the first may be an older pick's). A command with
    // no output yet, or two commands, is refused whatever the screen showed.
    var read = ModelPickRecord.none
    var firstConfirmed: String?
    func readRecord() -> Bool {
        guard let record else { return false }
        read = record() ?? ModelPickRecord.none
        if case .result = read { return true }
        return false
    }
    let closed = wait(sessionModelReceiptWait, { text, _ in
        guard menuGone(text) else { return false }
        guard record != nil else { return modelMenuNewReceipt(text, before: base) }
        if firstConfirmed == nil, modelMenuNewReceipt(text, before: base) { firstConfirmed = text }
        return readRecord()
    }, unread: readRecord)
    var receipt = ""
    if closed != nil, case .result(let line) = read {
        receiptRead = "record:" + String(format: "%.1f", now().timeIntervalSince(pressedAt)) + "s"
        guard let confirmed = modelPickReceipt(line) else {
            return finish(.refusedModelScreen, "the pick was not applied: " + line)
        }
        receipt = confirmed
    } else if let closed {
        receiptRead = "screen:no-transcript"
        receipt = modelMenuReceipts(closed.0).last ?? ""
    } else if record != nil, read == .none, let firstConfirmed, !modelMenuRefused(lastText) {
        receiptRead = "screen:no-record"
        receipt = modelMenuReceipts(firstConfirmed).last ?? ""
    } else {
        var why = "no new confirmation line appeared; the window may have changed, inspect it"
        receiptRead = record == nil ? "timeout:no-transcript" : "timeout:\(read)"
        if read == .pending { why = "the transcript has this pick's /model but not its result" }
        if read == .several { why = "more than one /model ran in that window during the pick; whose "
            + "result is whose cannot be told" }
        let left = closeOurMenu()
        guard let menu = left.seen else { return finish(.refusedModelScreen, why + unreadNote(left.closed)) }
        return finish(.refusedModelScreen, why + "\n" + closedNote(left.closed) + "\n" + menu, menuText: menu)
    }
    // THE RECEIPT IS NOT PROOF THE SHARED FILE WAS LEFT ALONE (see sessionModelSettingsKeys): a key
    // that moved is the saved-default failure whatever the receipt says. Key names only, no values.
    var settingsNote = ""
    if let settings {
        if let before = settingsBefore, let after = settings() {
            let moved = sessionModelSettingsKeys.filter { before.keys[$0] != after.keys[$0] }
            if !moved.isEmpty {
                return finish(.modelSavedDefault, "settings.json changed during the pick: "
                    + moved.joined(separator: ", ") + " (values not shown); " + receipt)
            }
            if before.file != after.file { settingsNote = "; settings.json changed, but not those keys" }
        } else {
            settingsNote = "; settings.json not checked (unreadable)"
        }
    }
    if receipt.contains("saved as") || receipt.contains("as your default")
        || receipt.contains("set as default") {
        return finish(.modelSavedDefault, receipt)
    }
    let clean = receipt.replacingOccurrences(of: "`", with: "")
    let named = clean.components(separatedBy: "Set model to ").last?
        .components(separatedBy: " for this session only").first ?? ""
    let nameOK = normalizeModelQuery(model) == "default"
        || normalizeModelQuery(named) == normalizeModelQuery(target.value)
    let effortOK = wanted.map { clean.lowercased().contains("with \($0) effort") } ?? true
    guard nameOK, effortOK else {
        return finish(.refusedModelScreen, "the confirmation does not match the request: " + clean)
    }
    return finish(.modelSet, clean.replacingOccurrences(of: "Set model to ", with: "")
        .replacingOccurrences(of: " for this session only", with: "") + settingsNote)
}
