import Foundation

// DECIDING WHAT A SESSION IS DOING, which only the supervisor can do.
//
// The record and its file are in SessionState.swift, which both targets compile. Everything here
// is the supervisor's alone: the transcript it is tailing, the open tool call, the subagent walk
// and the terminal atime are facts nothing outside this process can read, and the app is
// deliberately given a reading rather than the ingredients (the drift badge and the pending notice
// are published on exactly these terms).

/// Whether a notice Claude Code left is still worth keeping on disk. HOUSEKEEPING ONLY: what a window
/// is doing is decided by the Rust judge (ClaudeWindowState.swift), which reads the notice itself and
/// ages it out; this only unlinks a file the conversation has clearly moved past, so the slot does
/// not hold a stale line forever. The conversation moving (`conversationMovedAt`, a stamped main-chain
/// user or assistant event, never the file's mtime) or a keyboard burst in that terminal closes it.
func userNoticeStillOpen(_ notice: UserNotice?, conversationMovedAt: Date?,
                         keyboardBurstAt: Date?) -> Bool {
    guard let notice else { return false }
    return noticeStillOpen(at: notice.at.timeIntervalSince1970,
                           conversationMovedAt: conversationMovedAt?.timeIntervalSince1970,
                           keyboardBurstAt: keyboardBurstAt?.timeIntervalSince1970)
}

/// The identity half of a published state: everything a board row needs to NAME a session, as
/// opposed to what it is doing. Grouped so the writer takes one argument rather than six, and so a
/// caller cannot fill the project while forgetting the account.
struct SessionIdentity: Equatable, Codable {
    var accountID: String?
    var directory: String?
    var project: String?
    var worktree: String?
    var model: String?
    var childPid: Int?
    /// Which BUILD is watching this session, which is the one field here that names the supervisor
    /// rather than the conversation - and it is here for the reason the group exists: it is carried
    /// on every write, it only changes on an image handoff, and a caller that had to pass
    /// it beside the state word is a caller that can forget to
    /// (`SessionStateRecord.supervisorVersion` states why a forgotten one is invisible).
    var supervisorVersion: String?
    /// The conversation the child is in, when the supervisor can name it: part of what a send address
    /// is bound to (SessionSendBridge.swift), so a `/clear` or a fork revokes a binding resolved
    /// against the old conversation.
    var conversationID: String? = nil
    /// The conversation the send address (and so a pinned send) is bound to when no transcript is being tailed yet
    /// (a window nobody has typed in): the child's own status-line report. NOT what recovery, the resume claim and
    /// the pane restore record take: a conversation with no transcript behind it cannot be resumed.
    var addressConversationID: String? = nil
}

/// Keeps the state file in step with the session, writing only when something in it actually
/// changed.
///
/// The supervisor polls every 2 seconds and most ticks change nothing, so an unconditional write
/// would be a file replace every 2s per session for the whole life of the machine. Holding the last
/// value in memory also preserves `since`: as long as the state WORD reads the same, it is the same
/// stretch of working or waiting, and it keeps its start time.
///
/// THE IN-MEMORY COPY IS SEEDED FROM THE FILE, for the reason `PendingNoticeWriter` spells out at
/// length: a self-update replaces this process with `execv`, keeping the pid, so the new image
/// starts with nothing held while a record written by the image it replaced is still on disk. Left
/// unseeded, the first tick would either rewrite an identical record (losing `since`) or, worse,
/// hold a state it never decided.
struct SessionStateWriter {
    private var current: SessionStateRecord?
    /// What was last published as this window's send address, so the crate is asked only when one of
    /// its inputs moved (SessionSendBridge.swift).
    private var publishedAddress: String?
    /// This window's state judge (ClaudeWindowState.swift). It lives here because the writer is the one
    /// per-window value every tick already carries, seeded once and kept for the life of the supervisor.
    let judge: ClaudeWindowJudge

    private struct LiveSnapshot: Codable {
        var current: SessionStateRecord?
        var publishedAddress: String?
        var judge: Data
    }

    func liveSnapshot() -> Data? {
        guard let judgeState = judge.liveSnapshot() else { return nil }
        return try? JSONEncoder().encode(LiveSnapshot(current: current,
            publishedAddress: publishedAddress, judge: judgeState))
    }

    static func liveSnapshotValid(_ data: Data) -> Bool {
        guard let state = try? JSONDecoder().decode(LiveSnapshot.self, from: data) else { return false }
        return ClaudeWindowJudge.liveSnapshotValid(state.judge)
    }

    init?(liveSnapshot data: Data) {
        guard let state = try? JSONDecoder().decode(LiveSnapshot.self, from: data),
              let restored = ClaudeWindowJudge(liveSnapshot: state.judge) else { return nil }
        current = state.current
        publishedAddress = state.publishedAddress
        judge = restored
    }

    /// `pid` is optional only so a test can build a writer with nothing to reconcile; the
    /// supervisor always passes its own, because the file it may have to take over is named for it.
    init(pid: String? = nil, dir: URL = supervisorStateDir) {
        judge = ClaudeWindowJudge()
        current = pid.flatMap { readSessionState(pid: $0, dir: dir) }
    }

    /// Idempotent: the same state and the same identity in, nothing happens.
    ///
    /// `noticeType` and `quiet` are the tick's own diagnosis rather than part of the decision
    /// (SessionState.swift says what they are for). They join the delta below like every other
    /// field, so a session sitting blocked while its subagents start and stop writing costs one
    /// write per flip - which is the price of being able to answer "why is this red" at all.
    mutating func sync(_ state: SupervisedState, reason: String?, noticeType: String? = nil,
                       quiet: Bool? = nil, loginRequiredAt: Date? = nil, loginLastFailedAt: Date? = nil,
                       startupScreen: CodexStartupScreenRecord? = nil, claude: FfiWindowSnapshot? = nil,
                       card: String? = nil, background: String? = nil, reasonCode: String? = nil,
                       identity: SessionIdentity,
                       pid: String, dir: URL = supervisorStateDir, now: Date = Date(),
                       backgroundCount: Int? = nil,
                       notify: (String) -> Void = postSessionStateChanged) {
        let word = state.rawValue
        // AFTER the state record is on disk, whichever way this returns: the board's word is the time
        // critical write, and the address is a second file (a handful of milliseconds under load).
        defer { publishSendAddressIfMoved(word, identity: identity, pid: pid, dir: dir) }
        let record = SessionStateRecord(
            state: word,
            // The age of THIS state, not of this tick: preserved while the word holds steady.
            since: current?.state == word ? (current?.since ?? now) : now,
            updatedAt: now, reason: reason, loginRequiredAt: loginRequiredAt,
            loginLastFailedAt: loginLastFailedAt, noticeType: noticeType, quiet: quiet,
            accountID: identity.accountID,
            directory: identity.directory, project: identity.project, worktree: identity.worktree,
            model: identity.model, childPid: identity.childPid,
            supervisorVersion: identity.supervisorVersion, startupScreen: startupScreen,
            card: claude?.cardKey ?? card, background: claude?.backgroundKey ?? background,
            backgroundCount: claude?.backgroundCount.map(Int.init) ?? backgroundCount, reasonCode: claude?.reasonCode ?? reasonCode)
        // WHOLE-VALUE, with `updatedAt` normalised away: that field moves on every tick by
        // construction, so comparing it would make every tick a write. Written this way rather than
        // as a chain of field comparisons so a field added to the record LATER joins this test for
        // free - a chain is a list somebody has to remember to extend, and the symptom of
        // forgetting is a change that is decided and then never published.
        if var unchanged = current {
            unchanged.updatedAt = record.updatedAt
            if unchanged == record { return }
        }
        let moved = current?.state != word || current?.loginRequiredAt != loginRequiredAt
            || current?.loginLastFailedAt != loginLastFailedAt
            || current?.startupScreen?.screenID != startupScreen?.screenID
            || current?.card != record.card || current?.background != record.background
            || current?.backgroundCount != record.backgroundCount
        // NOTHING IS BELIEVED UNTIL IT IS ON DISK. The guard above judges the next write against
        // `current`, so updating it after a publish that failed would suppress every retry for the
        // rest of the session: the state would be decided correctly, every tick, and never
        // published again. Leaving `current` where it was makes the next tick try once more, which
        // is what "best-effort" has to mean for a writer that remembers.
        guard writeSessionState(record, pid: pid, dir: dir) else { return }
        current = record
        // Notify after publishing a state or authentication change. A session can remain blocked
        // while its reason changes from permission to login, which the app must hear immediately.
        guard moved else { return }
        notify(pid)
    }
}

extension SessionStateWriter {
    /// Keep the window's send address in step with the tick (best-effort, and a no-op while nothing
    /// it is bound to changed). Which provider this is comes from the same marker the roster uses.
    fileprivate mutating func publishSendAddressIfMoved(_ phase: String, identity: SessionIdentity,
                                                        pid: String, dir: URL) {
        let provider = SessionMonitoring.isMarked(pid: pid, dir: dir) ? "codex" : "claude"
        let key = [provider, phase, identity.directory ?? "", identity.childPid.map(String.init) ?? "",
                   identity.conversationID ?? "", identity.addressConversationID ?? ""].joined(separator: "\u{1f}")
        guard key != publishedAddress else { return }
        if publishSendAddress(pid: pid, provider: provider, checkout: identity.directory, phase: phase,
                              childPid: identity.childPid, conversationID: identity.conversationID,
                              // A Claude window is reached at a conversation a witness vouched for (c11); the
                              // tailed file still feeds the lock and recovery, which only name what it writes.
                              addressConversationID: identity.addressConversationID,
                              addressOnly: provider == "claude",
                              accountID: identity.accountID, dir: dir) != nil {
            // Once per image: the first answer is frozen in Rust, later calls only read it back.
            if publishedAddress == nil, let supervisor = pid_t(pid) { claimWindowParent(supervisor: supervisor, dir: dir) }
            publishedAddress = key
        }
    }
}

/// One tick's worth of "what is this session doing", written to the board.
///
/// The whole of it lives here rather than in the poll loop for the reason `syncPendingNotice` does:
/// Supervisor.swift is over its size cap, so the loop hands over the state it already holds and
/// everything else (the clearing rules, the decision, whether the file needs touching at all)
/// happens on this side.
///
/// `watcher` is inout because deciding costs a locate and a stat, which is the same scan the tick's
/// other gates run; `keyboardBurstAt` is the tracker's own reading rather than a fresh stat,
/// because a burst only exists across successive polls (KeyboardIdle.swift).
///
/// IT RETURNS WHAT IT DECIDED, for the one consumer that needs the state as of THIS tick rather than
/// as of the file: `applySessionInput` (SessionInput.swift) gates on it, and reading the file back
/// would be reading a record this call may have just declined to rewrite. Discardable because every
/// other caller is here to publish, not to ask.
///
/// `configHome` is where Claude Code's session registry is read from; nil derives it from the watcher's
/// project directory (`<config home>/projects/<slug>`), which is the only production spelling.
/// A parameter for the same reason `dir` and `loginRenewedRoot` are: a test lays its own registry.
///
/// `supervisorVersion` HAS NO DEFAULT, and the missing default is the whole guard on it: it is the
/// build the caller CAPTURED at startup, this file must never read a fresh one (the record's own
/// field says why), and a defaulted nil would publish "cannot say" for the life of a session with
/// nothing going red. The same reason `appendHandoffLine` names no default sink.
@discardableResult
func syncSessionState(_ writer: inout SessionStateWriter, pid: String, project: PickProject,
                      accountID: String, childPid: Int?, model: String?,
                      supervisorVersion: String?,
                      watcher: inout TranscriptWatcher, keyboardBurstAt: Date?,
                      tracker: inout SessionWaitTracker,
                      dir: URL = supervisorStateDir, now: Date = Date(),
                      loginRenewedRoot: URL = loginRenewedAccountDir,
                      configHome: URL? = nil,
                      childStart: (Int) -> String? = { processIdentity(pid_t($0)).map { String($0.startedAt) } },
                      emit: ([SessionWaitEvent]) -> Void = { $0.forEach { appendSessionWaitEvent($0) } }) -> SessionTick {
    let quietness = watcher.quietness(sessionStateQuietSeconds)
    let quiet = quietness == .quiet
    // AFTER the locate `quietness` runs, so this is the file the conversation is actually in: a
    // `/clear` or a fork moves it (TranscriptFork.swift owns that rule).
    let file = watcher.file
    let modified = transcriptModified(file)
    // What closes a notice is a stamped user or assistant event, which the tick's scan (`sawCapHit`,
    // run earlier in the same tick) has already folded in.
    let movedAt = watcher.lastConversationEventAt
    let notice = readUserNotice(pid: pid, dir: dir)
    // Claude Code's own registry, read on EVERY tick with a child, notice or not. The watcher's
    // project dir is `<config home>/projects/<slug>`, the registry is its sibling.
    let configHome = configHome ?? watcher.projectDir.deletingLastPathComponent().deletingLastPathComponent()
    let reading: ClaudeRegistryReading? = childPid.flatMap { readClaudeRegistry(configHome: configHome, childPid: $0) }
    // THE ONE CHANNEL THE HOOK CANNOT COVER: Claude Code fires no notification for `AskUserQuestion`
    // or a plan awaiting approval through 2.1.233, and from 2.1.280 writes the call late. The
    // transcript says it outright (the call is open and only a person closes it); the judge takes it
    // as a fact of this conversation.
    let question = watcher.openUserQuestion(asOf: modified)
    var questionSince: Date?
    if question != nil, let file, let modified {
        questionSince = watcher.openTurn(of: file, modified: modified)?.startedAt
    }
    // A renewed login (the session's own `/login`, or Tally's renewal for this account) closes the
    // failure episode here, in the one place both the card and the account row read it from (B-4530).
    if let renewed = loginRenewedAt(pid: pid, accountID: accountID, dir: dir, root: loginRenewedRoot) {
        watcher.loginSignals.renewed(at: renewed)
    }
    let loginRequiredAt = watcher.loginRequiredAt
    // THE VERDICT. Everything above is a reading; this is the only place a window's state is decided.
    let verdict = writer.judge.observe(ClaudeWindowJudge.Reading(
        supervisorPid: pid, childPid: childPid, childStart: childPid.flatMap(childStart),
        conversationID: watcher.transcriptSessionID,
        configHome: configHome, now: now, registry: reading, notice: notice,
        loginRequiredAt: loginRequiredAt, loginLastFailedAt: watcher.loginLastFailedAt,
        openQuestionSince: questionSince, stateDir: dir, transcript: file))
    let state = verdict.supervisedState
    // What the notice means and whether it is kept is decided in claude-state/src/notice.rs.
    let standing = noticeStanding(
        notice: notice.map { FfiNoticeFacts(kind: $0.type, at: $0.at.timeIntervalSince1970) },
        waitingOnPerson: verdict.waitingOnPerson,
        registry: reading.map { FfiRegistryFacts(isWaiting: $0.isWaiting,
                                                 statusUpdatedAt: $0.statusUpdatedAt?.timeIntervalSince1970) },
        conversationMovedAt: movedAt?.timeIntervalSince1970,
        keyboardBurstAt: keyboardBurstAt?.timeIntervalSince1970)
    // The standing notice when it is a hard one (a dialog, or a type nobody has taught this), else nil.
    let hardNotice = standing.hard ? notice : nil
    // What to SAY about a call for somebody: Claude Code's own sentence leads, because it names the
    // tool it wants permission for, which nothing on this side knows; the question's tool fills in
    // when there is no notice. An empty message is nil rather than "".
    let said = hardNotice.flatMap { $0.message.isEmpty ? nil : $0.message }
    let noticeOpen = standing.open
    // An answered event is taken away rather than left to age out: the file's presence is what the
    // pending-notice readers see, so a stale one would outlive the moment it described.
    if let notice, !noticeOpen { clearAnsweredUserNotice(notice, pid: pid, dir: dir) }
    let restartHold = standing.restartHold
    // The conversation the send address binds: the tailed one, else the one this child's status line
    // reported (a window nobody has typed in has no transcript file to tail yet). Decided in Rust.
    let sendAddressConversation = sendNativePublishedConversation(
        tailing: watcher.sessionID(for: "carry"), reported: readTrustedTranscriptIdentity(pid: pid, dir: dir)?.ffi,
        child: childPid.flatMap { child in
            childStart(child).flatMap(Int64.init).map { FfiProcessStamp(pid: UInt32(clamping: child), startedAt: $0) }
        })
    let spoken: String? = verdict.loginFailed ? "Sign in again in this session (/login)."
        : (verdict.waitingOnPerson ? said ?? question.flatMap { userQuestionTools[$0] } : nil)
    writer.sync(state, reason: spoken, noticeType: noticeOpen ? notice?.type : nil, quiet: quiet,
                loginRequiredAt: loginRequiredAt, loginLastFailedAt: watcher.loginLastFailedAt,
                claude: verdict,
                identity: SessionIdentity(accountID: accountID, directory: project.path,
                                          project: project.name, worktree: project.worktree,
                                          model: model, childPid: childPid,
                                          supervisorVersion: supervisorVersion,
                                          conversationID: watcher.identityHeld ? nil : watcher.transcriptSessionID,
                                          addressConversationID: sendAddressConversation),
                pid: pid, dir: dir, now: now)
    // The wait events follow the judge's CONFIRMED call for a person and nothing else: a window that
    // is merely idle, running or unsure of its dialog opens none.
    emit(tracker.reconcile(childPid: childPid, transcriptSessionId: watcher.transcriptSessionID,
                           accountID: accountID, directory: project.path, project: project.name,
                           worktree: project.worktree, notice: notice, verdict: verdict,
                           question: question,
                           registryWaitingFor: reading.flatMap { $0.isWaiting ? $0.waitingFor : nil }, now: now))
    // `reading`, taken on every tick with a child: without the notification hook the registry is the
    // one witness a dialog has, and the input gates hold on it directly.
    return SessionTick(state: state, quiet: quietness, wait: verdict.waitingOnPerson ? .hard : nil,
                       dialogRegistry: reading.map { $0.isWaiting }, dialogMaybe: verdict.dialogPossible,
                       dialogWaitingFor: reading.flatMap { $0.isWaiting ? $0.waitingFor : nil },
                       restartHold: restartHold)
}

/// Compatibility for every caller before this package existed (mainly `tests/supervisor/`, which
/// has no interest in wait events): builds a throwaway, unseeded tracker and discards what it
/// returns, the same escape hatch `SessionWaitTracker`'s own `pid: nil` names for a test.
@discardableResult
func syncSessionState(_ writer: inout SessionStateWriter, pid: String, project: PickProject,
                      accountID: String, childPid: Int?, model: String?,
                      supervisorVersion: String?,
                      watcher: inout TranscriptWatcher, keyboardBurstAt: Date?,
                      dir: URL = supervisorStateDir, now: Date = Date(),
                      loginRenewedRoot: URL = loginRenewedAccountDir,
                      configHome: URL? = nil) -> SessionTick {
    var tracker = SessionWaitTracker()
    return syncSessionState(&writer, pid: pid, project: project, accountID: accountID, childPid: childPid,
                            model: model, supervisorVersion: supervisorVersion, watcher: &watcher,
                            keyboardBurstAt: keyboardBurstAt, tracker: &tracker, dir: dir, now: now,
                            loginRenewedRoot: loginRenewedRoot, configHome: configHome, emit: { _ in })
}

/// What one tick decided about a session: the word every surface reads, and the reading behind it.
///
/// THE READING TRAVELS WITH THE WORD because one consumer needs what the word deliberately throws
/// away. `working` is one answer to two different situations - this conversation is mid-turn, and
/// this conversation has finished speaking while the agents it dispatched write on - and the board
/// is right to call both of them working, since both are a session with work in flight. The input
/// gate is not: it types a line rather than killing anything, so the second case is one it may
/// serve (SessionQuiet states the whole argument, Albert 2026-08-17). Handing it the state alone
/// left it unable to tell them apart, and a `/clear` asked for by a head with one agent still
/// running waited out its whole life and was refused.
struct SessionTick: Equatable {
    /// What the board shows and what the state file says.
    let state: SupervisedState
    /// What the transcript said on this tick, in the three shapes `SessionQuiet` keeps apart.
    let quiet: SessionQuiet
    /// WHICH KIND OF WAIT is behind a `blocked`, which is the second thing the word throws away and
    /// the second consumer that cannot afford to lose it. `blocked` is one answer to two different
    /// situations - somebody has to answer a dialog, and Claude Code has finished speaking and
    /// nobody has typed for a minute - and the board is right to draw both, because both are a
    /// session with the floor. The movers that RESTART a child are not: only the first is a reason
    /// not to restart, and reading the word alone made the second one a veto too (see
    /// `waitingOnPerson`).
    let wait: UserWait?
    /// What Claude Code's own session registry said about a dialog on this tick: true while it reads
    /// `waiting`, false when readable and saying anything else, nil when it cannot be read (no
    /// child, no file, a build that writes none, a record for another pid). The one dialog reading
    /// that needs no hook: from 2.1.280 a structured question reaches the transcript only once
    /// answered (UserNotice.swift). Kept out of `wait` on purpose: `wait` feeds the board, the
    /// movers and the wait-event stream, and none of them is changed by it.
    var dialogRegistry: Bool? = nil
    /// The judge's own word that a dialog of some kind may be up (a confirmed one, or a notice nothing
    /// has confirmed). Only ever widens `dialogPossible`; it never makes `waitingOnPerson` true.
    var dialogMaybe = false
    /// The registry's own name for that dialog, while it reads `waiting`.
    var dialogWaitingFor: String? = nil
    /// A dialog the movers must not restart over although the judge has not confirmed it: the
    /// registry reads `waiting` whatever its version or label, or there is no registry and a hard
    /// notice stands unanswered. Never read by the board, the wait events or the input gates.
    var restartHold = false

    /// A known dialog that a requested line may be answering, so the footer such a dialog shares with
    /// a menu does not hold it (SessionScreenMenu.swift). Every one except a local menu, which no
    /// line is an answer to: its Return would be a choice in it.
    var answerableDialog: Bool { dialogOpen && !localDialog }
    /// Whether the registry names the dialog as a menu a slash command opened.
    var localDialog: Bool { dialogWaitingFor == claudeLocalDialogWaitingFor }

    /// Whether a dialog is KNOWN to be open, from facts only: a hard wait, or the registry saying
    /// `waiting`. The requested line's draft reading, so a line sent into a dialog only the registry
    /// sees is typed key by key with nothing stashed.
    var dialogOpen: Bool { waitingOnPerson || dialogRegistry == true }

    /// Whether a dialog MAY be open, which every writer nobody asked for holds on
    /// (`automaticSessionInputHold`). An unreadable registry counts: without the notification hook
    /// it is the only witness a dialog has, and a line typed into an unseen dialog is an answer
    /// nobody gave (issue #2).
    var dialogPossible: Bool { dialogOpen || dialogRegistry == nil || dialogMaybe }

    /// What this tick saw, as an input log line records it.
    var seen: SessionInputSeen { SessionInputSeen(state: state, wait: wait, registry: dialogRegistry) }

    /// Whether a PERSON is being waited for: a dialog the state judge CONFIRMED (the registry says
    /// `waiting`, or the transcript holds an open question call). The board's reading; the movers that
    /// restart this child ask `holdsRestart`, which is this and a little more.
    ///
    /// WHY NOT `state == .blocked`: the board word is also `blocked` for a failed login, which asks
    /// for a `/login` and not for an answer, and a restart mover must not be vetoed by it as if a
    /// dialog were open. The word is projected from the judge's card; this is the judge's own flag,
    /// carried in `wait` (`.hard`) so every caller that already read it keeps reading it. A soft
    /// `idle_prompt` was once folded into `blocked` and vetoed the idle rebalance on every machine with
    /// the notification hook installed (codex review of e52a436); it is no longer an input to the
    /// judge at all.
    var waitingOnPerson: Bool { wait == .hard }

    /// The reading every mover that restarts this child asks, spelled once here: a confirmed person
    /// waiting, or the wider `restartHold` the judge's card is too strict to carry.
    var holdsRestart: Bool { waitingOnPerson || restartHold }

    /// What the restarts that wait for a quiet moment (the Herdr recheck) hold on: `holdsRestart`, or
    /// any dialog that MAY be open, an unreadable registry included.
    var holdsIdleRestart: Bool { holdsRestart || dialogPossible }
}

/// When a transcript was last written, or nil when there is none (or it cannot be stat'd).
///
/// A FRESH URL on purpose, the same guard `isBoundFileQuiet` carries: `resourceValues` are cached
/// per URL instance, and a cached mtime would report a conversation that has moved on as frozen at
/// the moment it was first asked about.
func transcriptModified(_ file: URL?) -> Date? {
    guard let file else { return nil }
    return (try? URL(fileURLWithPath: file.path)
        .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
}
