import Foundation

// A MENU ON THE SCREEN IS NOT A PROMPT. `/model`, `/config`, `/resume`, `/permissions`, `/help` and
// the history search take the composer's place, so a line typed then goes into the menu and its
// Return is a choice: on `/model` it saves the row under the cursor as the default of every new
// session. The other readings do not stop that: Claude Code 2.1.332's registry calls the slash
// command menus `dialog open`, and a requested line is typed into a known dialog to answer it, while
// the history search reads as `idle` and so passes every writer. This is the reading off the screen
// itself, and both composer gates ask it: the automatic writers through `dialogHeld`, a requested
// line through the `.menu` hold.

/// The one footer a permission prompt and a question print too, so it alone cannot tell them from a
/// menu.
let sessionScreenSharedFooterMark = "Esc to cancel"

/// Footer words a Claude Code overlay prints when it has taken the composer's place (2.1.332;
/// `Esc to exit` is the ownership dialog's, 2.1.333). The shared one stays last, so a footer
/// holding it and another reads as the other. Matched with the case folded (`screenLines`): from 2.1.341
/// every footer is lower case, and the 12-11 captures of 14 menus all read `esc to close`, `esc to
/// cancel` or `esc to go back`.
let sessionScreenMenuFooterMarks = ["Esc to close", "Esc to go back", "Esc to clear", "Esc to exit",
                                    sessionScreenSharedFooterMark]

/// What says a menu or dialog is drawn in front of the composer on this screen: the ownership
/// dialog (`ownerDialogMark`, SessionOwnerDialog.swift), the `/model` title, or the footer mark
/// found; nil with none. Always one of those fixed strings, never screen text,
/// because it goes into the log.
///
/// ONLY WHAT STANDS UNDER THE LAST COMPOSER BORDER IS READ, so footer words quoted in the
/// conversation do not count: with a composer on screen only its status line is down there. A screen
/// with no border at all is read by its last two non-blank lines. Either is matched as one run of
/// text (`screenLines`). Not covered: an overlay that words its footer some other way.
func sessionScreenMenuMark(_ text: String) -> String? {
    if ownerDialogPresent(text) { return ownerDialogMark }
    // An empty baseline makes any title a new one: a menu already open is seen even if its footer
    // drops the cancel words.
    if modelMenuPresent(text, baseline: "") { return modelMenuTitleWords }
    let lines = text.components(separatedBy: "\n")
    let drawn = lines.map { $0.trimmingCharacters(in: .whitespaces) }
    let footer: [String]
    if let border = lines.lastIndex(where: modelMenuComposerBorder) {
        footer = drawn[(border + 1)...].filter { !$0.isEmpty }
    } else {
        footer = drawn.filter { !$0.isEmpty }.suffix(2)
    }
    return sessionScreenMenuFooterMarks.first { screenLines(footer, hold: $0) }
}

/// Whether a menu or dialog is drawn in front of the composer on this screen.
func sessionScreenMenuOpen(_ text: String) -> Bool { sessionScreenMenuMark(text) != nil }

/// The shape of one screen as numbers only (non-blank lines, composer borders, and whether a `❯`
/// line opens what stands between the last two), so a half-drawn frame that closed a menu shows.
func sessionScreenShape(_ text: String) -> String {
    let drawn = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    let borders = drawn.indices.filter { modelMenuComposerBorder(drawn[$0]) }
    let last = borders.suffix(2)
    let composer = last.count == 2 && drawn[(last.first! + 1) ..< last.last!].first?.hasPrefix("❯") == true
    return "lines\(drawn.count).borders\(borders.count).composer\(composer ? 1 : 0)"
}

/// How far apart two readings without a menu must be to close one: past a single redraw.
let sessionScreenSettleGap: TimeInterval = 1.5
/// How long a screen in tmux may stay unreadable before the registry alone is asked again.
let sessionScreenUnreadableLimit: TimeInterval = 300
// ponytail: readings are taken only when a writer asks, so failed ones further apart than this are
// two stretches, not one. A machine whose ticks are slower than this never gives up (it holds).
let sessionScreenUnreadableBreak: TimeInterval = 60

/// What the gates make of a reading.
enum ScreenVerdict: Equatable {
    case menu(String)   // the mark on screen
    case settling       // a menu was open and has not been seen gone twice
    case clear
    case unreadable     // in tmux, could not read
    case noScreen       // outside tmux, or given up: the registry alone speaks
}

/// What one child's readings have added up to.
struct ScreenMenuEpisode: Codable {
    /// When the menu now on record was first seen.
    var since: Date?
    /// The first reading without it, while `since` stands.
    var firstClearAt: Date?
    var unreadableSince: Date?
    var unreadableAt: Date?
    var unreadableReason: String?
    var gaveUp = false
    var hasRead = false
}

/// Turn a reading into a verdict, writing a line when a menu or an unreadable stretch starts or ends:
/// the reason every automatic writer held in between, written ahead of whatever is typed next.
func settleScreenReading(_ reading: PaneReading, elapsed: TimeInterval,
                         episode: inout ScreenMenuEpisode, pid: String,
                         now: Date = Date(), log: URL = sessionInputLog) -> ScreenVerdict {
    func note(_ what: String, _ detail: String) {
        appendSessionInputLine(sessionScreenLine(what, pid: pid, detail, now: now), to: log)
    }
    /// A failed read: held until `sessionScreenUnreadableLimit` of them, then the registry alone.
    func failed(_ reason: String, _ rc: Int32?) -> ScreenVerdict {
        if let last = episode.unreadableAt, !episode.gaveUp,
           now.timeIntervalSince(last) > sessionScreenUnreadableBreak {
            episode.unreadableSince = nil
            episode.unreadableReason = nil
        }
        let since = episode.unreadableSince ?? now
        episode.unreadableSince = since
        episode.unreadableAt = now
        if episode.gaveUp { return .noScreen }
        if now.timeIntervalSince(since) >= sessionScreenUnreadableLimit {
            episode.gaveUp = true
            let seen: String
            if episode.since != nil && episode.firstClearAt == nil {
                seen = "menu"
            } else if episode.hasRead {
                seen = "clear"
            } else {
                seen = "none"
            }
            note("unreadable", "reason=\(reason) gave-up "
                 + "after=\(Int(sessionScreenUnreadableLimit))s last=\(seen)")
            return .noScreen
        }
        if reason != episode.unreadableReason {
            episode.unreadableReason = reason
            note("unreadable", "reason=\(reason)\(rc.map { " rc=\($0)" } ?? "") "
                 + "ms=\(Int(elapsed * 1000)) episode=\(episode.since == nil ? "none" : "open")")
        }
        return .unreadable
    }
    /// What `text` says about a menu: `.menu` when it shows one, `.settling` while one on record has not
    /// been seen gone `sessionScreenSettleGap` apart on whole screens, nil when none is on record (or it
    /// closes here). A partial screen (`whole: false`) cannot show a menu is gone: with one on record it
    /// is `.settling` and neither starts nor ends the count.
    func menu(in text: String, whole: Bool) -> ScreenVerdict? {
        if let mark = sessionScreenMenuMark(text) {
            episode.firstClearAt = nil
            if episode.since == nil {
                episode.since = now
                appendSessionInputLine(
                    sessionMenuEpisodeLine(pid: pid, mark: mark, after: nil, now: now), to: log)
            }
            return .menu(mark)
        }
        guard let since = episode.since else { return nil }
        guard whole else { return .settling }
        // Timed, not counted: `forget` can have one tick read twice inside the same redraw.
        let first = episode.firstClearAt ?? now
        episode.firstClearAt = first
        guard now.timeIntervalSince(first) >= sessionScreenSettleGap else { return .settling }
        appendSessionInputLine(
            sessionMenuEpisodeLine(pid: pid, mark: "", after: now.timeIntervalSince(since),
                                   shape: sessionScreenShape(text), now: now), to: log)
        episode.since = nil
        episode.firstClearAt = nil
        return nil
    }
    switch reading {
    case .outsideTmux:
        return .noScreen
    case .unreadable(let reason, let rc):
        return failed(reason, rc)
    // A PARTIAL SCREEN CAN SHOW A MENU AND CANNOT SHOW THERE IS NONE. A menu on it holds, and a menu on
    // record stays on record, whether or not the reads were given up on: only a whole screen without one
    // closes it. Without a menu on record it is a failed read. It is never a read: the giving up stands,
    // `hasRead` stays, and no `screen-readable` line is written, or a window the core marks inexact for
    // good would start the 300 seconds over after every menu.
    case .partial(let text):
        return menu(in: text, whole: false) ?? failed("partial", nil)
    case .text(let text):
        if let since = episode.unreadableSince {
            note("readable", "after=\(Int(now.timeIntervalSince(since)))s")
            episode.unreadableSince = nil
            episode.unreadableAt = nil
            episode.unreadableReason = nil
            episode.gaveUp = false
        }
        episode.hasRead = true
        return menu(in: text, whole: true) ?? .clear
    }
}

/// At most one screen reading per tick, taken only when a writer is about to type: it spawns a tmux
/// process, and on most ticks of most sessions nothing is due.
///
/// OUTSIDE TMUX THERE IS NO SCREEN, and holding on that would stop every line in every such session
/// for good, so what stands in there is the registry, which both gates ask besides this. The same
/// after `sessionScreenUnreadableLimit` of failed reads in tmux. Until then a failed read holds. A menu
/// read off a partial herdr screen, or one on record while the screen stays partial, holds even then.
final class ScreenMenuProbe {
    private let capture: () -> PaneReading
    /// Rules on each reading as it is taken, before the writer that asked has typed anything. Told
    /// how long the read took.
    private let judge: (PaneReading, TimeInterval) -> ScreenVerdict
    private var cached: ScreenVerdict?
    /// The screen this tick's verdict was read off, nil when it could not be read.
    private(set) var text: String?

    init(capture: @escaping () -> PaneReading,
         judge: @escaping (PaneReading, TimeInterval) -> ScreenVerdict) {
        self.capture = capture
        self.judge = judge
    }

    /// This tick's verdict.
    var verdict: ScreenVerdict {
        if let cached { return cached }
        let start = ProcessInfo.processInfo.systemUptime
        let reading = capture()
        text = reading.text
        let verdict = judge(reading, ProcessInfo.processInfo.systemUptime - start)
        cached = verdict
        return verdict
    }

    /// Whether a menu is on this tick's screen.
    var open: Bool { if case .menu = verdict { return true }; return false }

    /// Whether the screen is a reason not to type: a menu, one not yet confirmed gone, or no read.
    var holds: Bool {
        switch verdict {
        case .menu, .settling, .unreadable: return true
        case .clear, .noScreen: return false
        }
    }

    /// For after Tally has driven a menu itself: the next writer reads the screen again.
    func forget() { cached = nil }
}

/// The requested line's menu question.
///
/// The registry's name for a local menu (`SessionTick.localDialog`) holds the line whatever the
/// screen reads, since a capture can come back with a footer it cannot match. The cost: a startup
/// dialog reported as `dialog open` holds it too, in tmux or not, which errs toward not typing. Not
/// covered outside tmux: the history search, which the registry reads as `idle`.
///
/// Otherwise the screen decides. A dialog the line may be answering (`SessionTick.answerableDialog`)
/// takes it past the shared footer only. That reading also covers a `waiting` with no name and a
/// hard wait with no registry, so a `/model` menu or any other footer on screen still holds, and so
/// does a screen that could not be read or has not settled.
func sessionInputMenuOpen(answerableDialog: Bool, localDialog: Bool, probe: ScreenMenuProbe) -> Bool {
    // Read ahead of the registry's answer, so a stretch it holds is on the record too.
    let verdict = probe.verdict
    if localDialog { return true }
    // A menu's footer may be the one a prompt shares; every other verdict is `holds`'s own answer.
    if case .menu(let mark) = verdict {
        return !answerableDialog || mark != sessionScreenSharedFooterMark
    }
    return probe.holds
}

// MARK: - Where the screen comes from

/// The command that prints a tmux pane's screen.
struct PaneCaptureCommand: Equatable {
    var executable: String
    var arguments: [String]
}

/// Where this supervisor's screen is read from.
enum PaneSource: Equatable {
    /// The tmux pane this supervisor runs in, read with `capture-pane`.
    case tmux(PaneCaptureCommand)
    /// The herdr Core terminal it runs in, asked over the core's socket. No process is run: `hc`
    /// starts a core when none is listening, so a read through it could bring one back.
    case herdrCore(terminal: String, socket: String)
}

/// The longest one herdr screen read waits, the limit a tmux read gets.
let herdrScreenReadTimeoutMs: UInt32 = 1000

/// Where the screen comes from in production, or nil when there is none to read: the tmux pane this
/// supervisor runs in, else the herdr terminal (`HC_TERMINAL_ID`) whose socket file still exists.
/// A herdr read is the current screen only, plain text like `capture-pane -p`.
func paneSource(_ environment: [String: String],
                fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> PaneSource? {
    if let pane = environment["TMUX_PANE"], !pane.isEmpty {
        return .tmux(PaneCaptureCommand(executable: "/usr/bin/env",
                                        arguments: ["tmux", "capture-pane", "-p", "-t", pane]))
    }
    guard let terminal = environment["HC_TERMINAL_ID"], !terminal.isEmpty, !terminal.hasPrefix("-"),
          let socket = environment["HC_TERMINAL_SOCKET"], !socket.isEmpty, fileExists(socket) else { return nil }
    return .herdrCore(terminal: terminal, socket: socket)
}

/// One herdr Core read as a reading: `ok` is the screen (empty reads as `empty`, as a capture does),
/// `partial` keeps the text the core gave apart (`.partial`), anything else is a failed read.
func herdrCoreScreen(_ answer: FfiHerdrAnswer) -> PaneReading {
    let text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
    switch answer.status {
    case "ok": return text.isEmpty ? .unreadable("empty") : .text(text)
    case "partial": return .partial(text)
    default: return .unreadable("exit", rc: 1)
    }
}

/// One read of `source`'s screen; `.outsideTmux` when there is none, because this window has
/// neither a tmux pane nor a herdr terminal.
func screenReading(_ source: PaneSource?,
                   run: (String, [String], TimeInterval) -> CommandRun = runCommand,
                   herdrRead: (String, String) -> FfiHerdrAnswer = {
                       terminalHostHerdrRead(socket: $0, terminal: $1, timeoutMs: herdrScreenReadTimeoutMs)
                   }) -> PaneReading {
    switch source {
    case nil: return .outsideTmux
    case .tmux(let command)?: return paneReading(run(command.executable, command.arguments, 1))
    case .herdrCore(let terminal, let socket)?: return herdrCoreScreen(herdrRead(socket, terminal))
    }
}

func tmuxPaneCapture(environment: [String: String] = ProcessInfo.processInfo.environment) -> PaneReading {
    screenReading(paneSource(environment))
}

/// Whether `environment` names no screen to read: the one judgement the screen read and the refusal share.
func sessionModelPaneMissing(_ environment: [String: String]) -> Bool {
    paneSource(environment) == nil
}
