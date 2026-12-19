import Foundation

// WHAT THE SUPERVISOR DOES ABOUT CLAUDE CODE'S OWNERSHIP DIALOG (B-5936), the dialog itself being
// SessionOwnerDialog.swift. Two things, neither of which presses anything in it:
//
//  - THE 60-SECOND RECORD. When a conversation is resumed on an account other than its owner's (after
//    a move, or on a launch Tally's pick landed there), it can stop on
//    "This session belongs to another account" until a person picks Copy. On 2026-12-01 eighteen
//    windows sat there 2 to 25 minutes with nothing in any log saying so. A dialog still up a minute
//    after it was first seen leaves `owner-dialog-held` in input.log and handoff.log.
//  - THE OFFER FOLLOWS THE COPY. "Copy to <account> and continue" resumes the same process on a NEW
//    conversation id, so a cap resume or restart wake armed for the old id was dropped as
//    `other-conversation` the moment somebody pressed it (input.log 09:56:10Z, pid 13793). A
//    window whose transcript was copied from the offer's conversation carries the offer instead.
//
// Telling the terminal happens in one case only: a window with no screen to read gets one line before
// the child draws (`noteOwnerDialogUnwatched`, `owner-dialog-unwatched reason=no-screen`). Not covered:
// the wait event spool (its request kinds are a published contract), listed in B-5936's report.

/// A child that resumes a conversation on an account: what it may find itself asked about. A
/// handoff's move onto another account, or a resume of unknown origin (`from` is "unknown").
struct OwnerDialogMove: Codable, Equatable {
    let conversation: String
    let from: String
    let to: String
    /// The two config homes, from which the copy press reads the addresses the dialog names
    /// (SessionOwnerCopy.swift); nothing reads them while that switch is off.
    var fromHome: String? = nil
    var toHome: String? = nil
}

/// The move the next child's watch is armed with: the handoff's own, else, for any child that resumes
/// a conversation (a first launch Tally's pick landed on another account, a `tally restart`, a
/// same-account reload that finds the dialog already standing), a move of unknown origin onto this
/// account. Who typed the command is not asked: Tally chose the account, so it watches. `from` stays
/// "unknown" and `fromHome` nil, which leaves the dialog's source field to the placeholder
/// `another account` alone, and a source that cannot be read stops the walk
/// (`ownerDialogProof`), the fail-closed reading. No conversation to
/// resume (new, `--fork-session`, cleared and unused) means no move.
func ownerDialogMove(handoff: OwnerDialogMove?, resumeID: String?, label: String,
                     home: String?) -> OwnerDialogMove? {
    handoff ?? resumeID.map {
        OwnerDialogMove(conversation: $0, from: "unknown", to: label, fromHome: nil, toHome: home)
    }
}

/// What the terminal is told, before the child draws over it, when its screen cannot be read.
func ownerDialogUnwatchedNotice(target: String) -> String {
    "if Claude Code asks which account this conversation belongs to, choose "
        + "\"Copy to \(target) and continue\": this terminal cannot be read from here, so Tally cannot press it"
}

/// `input=owner-dialog-unwatched reason=no-screen`, so every launch that resumes a conversation lands
/// somewhere countable: seen and pressed, seen and skipped, seen and held, or not watchable.
/// True when it said so.
@discardableResult
func noteOwnerDialogUnwatched(_ watch: OwnerDialogWatch, environment: [String: String], pid: String,
                              now: Date = Date(), log: URL = sessionInputLog,
                              warn: (String) -> Void) -> Bool {
    guard let move = watch.move, paneSource(environment) == nil else { return false }
    warn(ownerDialogUnwatchedNotice(target: move.to))
    appendSessionInputLine(restartWakeLogLine(
        pid: pid, outcome: "owner-dialog-unwatched reason=no-screen",
        fields: "conversation=\(move.conversation.prefix(8)) to=\(move.to)", now: now), to: log)
    return true
}

/// How long the dialog may stand before it is put on the record.
let ownerDialogHeldAfter: TimeInterval = 60
// ponytail: the dialog came up 16-19s after the relaunch on 12-01, so the screen is read for a first
// sighting only this long after a launch, and only while the registry says somebody is awaited.
let ownerDialogSightingWindow: TimeInterval = 300
/// An empty composer counts as proof only this long after launch: before that the screen may still
/// show the frame of the child this one replaced (B-5936).
let ownerDialogComposerAfter: TimeInterval = 30
/// At most this many `owner-dialog-probe` lines per child, so a registry that flaps cannot fill the log.
let ownerDialogProbeLineLimit = 8

/// One child's watch for the dialog: per child, armed by a move (`ownerDialogMove`).
struct OwnerDialogWatch: Codable, Equatable {
    let move: OwnerDialogMove?
    let launchedAt: Date
    private(set) var seenAt: Date?
    private(set) var alarmed = false
    /// The last `owner-dialog-probe` word put on the record, so a wait is one line rather than one per tick.
    private(set) var probed: String?
    private(set) var probeLines = 0

    init(move: OwnerDialogMove?, launchedAt: Date) { self.move = move; self.launchedAt = launchedAt }

    /// Whether this tick reads the screen for it: a dialog already seen is followed until it is gone,
    /// past its alarm too, since a resume offer waits on it (CapResume.swift). The decision is Rust's
    /// (`tally_owner_dialog::wants_screen`): with a readable pane a child that resumes a conversation
    /// is also looked at from its start, `waiting` or not, until an empty composer is proven (B-5936).
    func wantsScreen(waiting: Bool, pane: Bool = false, now: Date) -> Bool {
        ownerDialogWantsScreen(hasMove: move != nil, seen: seenAt != nil, alarmed: alarmed, waiting: waiting,
                               pane: pane, composerProven: composerProven,
                               sinceLaunch: now.timeIntervalSince(launchedAt))
    }

    /// An empty composer was read on this child, after it had time to draw over the screen it was
    /// started on: nothing is left to look for.
    private(set) var composerProven = false
    mutating func noteComposer(_ text: String, now: Date) {
        guard now.timeIntervalSince(launchedAt) >= ownerDialogComposerAfter,
              claudeComposerRead(text: text) == .empty else { return }
        composerProven = true
    }

    /// True when `word` is new and under the line limit, i.e. it is to be written.
    mutating func noteProbe(_ word: String) -> Bool {
        guard word != probed, probeLines < ownerDialogProbeLineLimit else { return false }
        probed = word
        probeLines += 1
        return true
    }

    enum Event: Equatable {
        case seen(OwnerDialogScreen.Stage)
        case held(OwnerDialogScreen.Stage)
    }

    /// One screen that could be read. A screen without the dialog starts the count over.
    mutating func observe(_ screen: OwnerDialogScreen?, now: Date) -> Event? {
        guard move != nil else { return nil }
        guard let screen else { seenAt = nil; return nil }
        guard let since = seenAt else { seenAt = now; return alarmed ? nil : .seen(screen.stage) }
        guard !alarmed, now.timeIntervalSince(since) >= ownerDialogHeldAfter else { return nil }
        alarmed = true
        return .held(screen.stage)
    }
}

/// `input=owner-dialog-seen` / `input=owner-dialog-held`: fixed words, the conversation's first
/// eight characters and the two account labels the move was between, never screen text.
func ownerDialogLine(_ event: OwnerDialogWatch.Event, move: OwnerDialogMove, pid: String,
                     now: Date) -> String {
    let what: String
    switch event {
    case .seen(let stage): what = "owner-dialog-seen stage=\(stage.rawValue)"
    case .held(let stage):
        what = "owner-dialog-held after=\(Int(ownerDialogHeldAfter))s stage=\(stage.rawValue)"
    }
    return restartWakeLogLine(pid: pid, outcome: what,
                              fields: "conversation=\(move.conversation.prefix(8)) from=\(move.from) "
                                  + "to=\(move.to) action=copy-then-continue", now: now)
}

/// One tick of the watch. The probe is the one every writer shares, so a screen read here is the
/// screen they read, and one read a writer already took is not taken again.
///
/// Every wait before the first sighting leaves one `input=owner-dialog-probe state=<word>` line (once per
/// change): `not-waiting` (no read, nobody is awaited), `no-text` (the screen could not be read),
/// `no-dialog` (read, and it is not the dialog), `window-closed` (past the sighting window). On 12-11 a
/// window stood 32 minutes on the dialog with no line at all, and the cause took a day to find.
func applyOwnerDialogWatch(_ watch: inout OwnerDialogWatch, waiting: Bool, pane: Bool = false,
                           probe: ScreenMenuProbe, pid: String, now: Date, log: URL = sessionInputLog,
                           handoffLog: URL) {
    guard let move = watch.move else { return }
    func note(_ word: String) {
        guard watch.noteProbe(word) else { return }
        appendSessionInputLine(restartWakeLogLine(
            pid: pid, outcome: "owner-dialog-probe state=\(word)",
            fields: "conversation=\(move.conversation.prefix(8)) to=\(move.to)", now: now), to: log)
    }
    guard watch.wantsScreen(waiting: waiting, pane: pane, now: now) else {
        if !watch.alarmed {
            note(now.timeIntervalSince(watch.launchedAt) > ownerDialogSightingWindow ? "window-closed" : "not-waiting")
        }
        return
    }
    _ = probe.verdict
    guard let text = probe.text else { note("no-text"); return }
    let dialog = ownerDialogScreen(text)
    // A WHOLE screen only: a partial read cannot show that no dialog is there.
    if dialog == nil, case .clear = probe.verdict { watch.noteComposer(text, now: now) }
    guard let event = watch.observe(dialog, now: now) else {
        if watch.seenAt == nil { note("no-dialog") }
        return
    }
    let line = ownerDialogLine(event, move: move, pid: pid, now: now)
    appendSessionInputLine(line, to: log)
    if case .held = event { appendHandoffLine(line, to: handoffLog) }
}

// MARK: - The offer follows the Copy

/// How much of a transcript's head is read for the Copy's mark: `forkedFrom` sits at the END of
/// each copied line, after the message (55973faf, 12-01: the first one is 16996 bytes).
// ponytail: a first copied line longer than this reads as no copy, and the offer drops as before.
let ownerCopyHeadBytes = 1 << 20

/// The conversation a transcript was copied from, read off its head: the first line is the
/// `session-owner` the copy wrote, and the copied lines carry `forkedFrom.sessionId`. `/branch`
/// runs the same code and reads the same, which is the same conversation's work either way.
func transcriptCopiedFrom(head: Data) -> String? {
    let text = String(decoding: head, as: UTF8.self)
    guard let first = text.split(separator: "\n", maxSplits: 1).first,
          let owner = try? JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any],
          owner["type"] as? String == "session-owner" else { return nil }
    // A quote cannot reach this: inside a JSON string every `"` is escaped.
    guard let mark = text.range(of: "\"forkedFrom\":{\"sessionId\":\"") else { return nil }
    let id = text[mark.upperBound...].prefix { $0 != "\"" }
    return id.isEmpty ? nil : String(id)
}

func transcriptCopiedFrom(_ file: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: ownerCopyHeadBytes)).flatMap { transcriptCopiedFrom(head: $0) }
}

/// Before a resume door asks which conversation is in the window: if it is a copy of the offer's,
/// the offer is rebound to it rather than dropped as `other-conversation`. `copiedFrom` reads the
/// window's transcript, and only when the ids differ.
func followOwnerCopy(_ state: inout CapResumeState, conversation: String?,
                     copiedFrom: () -> String?, pid: String, outcome: String, now: Date = Date(),
                     log: URL = sessionInputLog) {
    guard let offer = state.offer, let conversation, conversation != offer.conversation,
          copiedFrom() == offer.conversation else { return }
    state.rebind(to: conversation)
    appendSessionInputLine(restartWakeLogLine(
        pid: pid, outcome: "\(outcome)-rebound",
        fields: "from=\(offer.conversation.prefix(8)) to=\(conversation.prefix(8))", now: now), to: log)
}
