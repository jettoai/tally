import Foundation

// The Claude side's per-tick wait memory, split off SessionStateSync.swift on size: the tick
// (`syncSessionState`) computes the readings, this turns the change between ticks into events.

/// Remembers, across ticks, whether a wait request is standing and turns the change from the last
/// tick's belief into `SessionWaitEvent`s (plan §4.1a/§4.1b/§6.8). Seeded from disk for the same
/// reason `SessionStateWriter` (SessionStateSync.swift) is: a self-update replaces
/// this process with `execv`, keeping the pid, so the new image must recover a request the image it
/// replaced already believed was standing rather than start blind. `CodexWaitTracker`
/// (CodexWaitEvents.swift) is this struct's sibling on the Codex side; the two diverge only in this
/// one's file seed, which Codex does not need (plan §9 blind spot 11).
struct SessionWaitTracker: Codable {
    private var identity: SessionWaitIdentity
    /// What the last tick published as standing, or nil. The `previous` side of every reconcile.
    private var open: SessionWaitRequest?
    /// What `open` was the LAST TIME this tracker actually wrote the seed file, so `reconcile` can
    /// skip the write on every tick where nothing about the standing request changed (it ticks every
    /// 2s, for the life of every supervised session, and most ticks change nothing). `SessionWaitRequest`
    /// is already `Equatable`, so this compares the whole value rather than just `id`: a confidence
    /// upgrade or a tool/summary filled in (the same changes that earn a `wait.updated` event) also
    /// have to reach the seed, or a restart mid-wait would recover the stale reading.
    private var seeded: SessionWaitRequest?
    /// The window generation the standing request was opened under (in memory only). A request that
    /// goes away across a generation change was not answered by anybody: its window was replaced.
    private var openGeneration: UInt64?
    /// A seed read at construction whose `session.key` did not match this generation's own (plan
    /// §4.3): resolved `session-ended` under ITS OWN identity on the first `reconcile` call, rather
    /// than folded into an ordinary resolve/open pair under the new one.
    private var staleSeed: SessionWaitSeed?
    private let pid: String?
    private let dir: URL

    private struct SessionWaitSeed: Codable {
        var identity: SessionWaitIdentity
        var request: SessionWaitRequest
    }

    /// `pid` optional only so a test can build a tracker with nothing to seed or reseed, mirroring
    /// `SessionStateWriter`'s own escape hatch. `supervisorPid`/`supervisorStartedAt` are this
    /// generation's own, folded into `identity.key` once here and never rebuilt.
    init(pid: String? = nil, supervisorPid: Int = 0, supervisorStartedAt: Int = 0,
        dir: URL = supervisorStateDir) {
        self.pid = pid
        self.dir = dir
        identity = SessionWaitIdentity(key: "claude:\(supervisorPid):\(supervisorStartedAt)",
                                       supervisorPid: supervisorPid, supervisorStartedAt: supervisorStartedAt,
                                       childPid: nil, transcriptSessionId: nil, launchNonce: nil,
                                       account: nil, directory: nil, project: nil, worktree: nil)
        guard let pid, let seed = SessionWaitTracker.readSeed(pid: pid, dir: dir) else { return }
        if seed.identity.key == identity.key {
            open = seed.request
            // The file we just read IS this value, so the in-memory "last written" copy starts in
            // step with it rather than nil, which would otherwise force one redundant write on the
            // very first `reconcile` even though nothing changed.
            seeded = seed.request
        } else {
            staleSeed = seed
        }
    }

    private static func seedFile(pid: String, dir: URL) -> URL {
        dir.appendingPathComponent("\(pid).waitopen")
    }

    private static func readSeed(pid: String, dir: URL) -> SessionWaitSeed? {
        guard let data = try? Data(contentsOf: seedFile(pid: pid, dir: dir)) else { return nil }
        return try? sessionWaitEventDecoder().decode(SessionWaitSeed.self, from: data)
    }

    private func writeSeed(pid: String) {
        let file = SessionWaitTracker.seedFile(pid: pid, dir: dir)
        guard let open else { try? FileManager.default.removeItem(at: file); return }
        let seed = SessionWaitSeed(identity: identity, request: open)
        guard let data = try? sessionWaitEventEncoder().encode(seed) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// The stale seed's `session-ended` (plan §4.3), under ITS OWN identity, handed out once.
    private mutating func takeStaleSeedEvents(now: Date) -> [SessionWaitEvent] {
        guard let stale = staleSeed else { return [] }
        staleSeed = nil
        return reconcileWaitRequests(previous: stale.request, current: nil, resolution: .sessionEnded,
                                     identity: stale.identity, provider: "claude", now: now)
    }

    /// One tick (plan §4.1b), driven by `syncSessionState`. A request stands exactly while the state
    /// judge (ClaudeWindowState.swift) says a person is being waited for: a confirmed dialog from the
    /// registry, or the transcript's open question. A soft notice, a silent transcript and a hook
    /// notice nothing has confirmed open nothing.
    ///
    /// THE REQUEST'S IDENTITY COMES FROM THE JUDGE'S OWN `interventionSince`, not from the notice: the
    /// registry shows a dialog the moment it opens and Claude Code's notification follows about six
    /// seconds later, and a request keyed on the notice would change id when it arrived and report the
    /// same dialog twice. The notice only lends its sentence, which a later tick may fill in
    /// (`wait.updated`). `notice` is a stand-in typed `permission_prompt`: a registry that names the
    /// structured question dialog (`registryWaitingFor`) turns it into a question inside
    /// `openWaitRequest`, the way it always did.
    ///
    /// A request that goes away is `answered` (the registry left `waiting`, or the question's call
    /// closed: only a person closes either), unless the window itself was replaced meanwhile.
    mutating func reconcile(childPid: Int?, transcriptSessionId: String?, accountID: String?,
                            directory: String?, project: String?, worktree: String?, notice: UserNotice?,
                            verdict: FfiWindowSnapshot, question: String?, registryWaitingFor: String?,
                            now: Date) -> [SessionWaitEvent] {
        identity.childPid = childPid
        identity.transcriptSessionId = transcriptSessionId
        identity.account = accountID
        identity.directory = directory
        identity.project = project
        identity.worktree = worktree

        var events = takeStaleSeedEvents(now: now)

        var current: SessionWaitRequest?
        if verdict.waitingOnPerson {
            let since = verdict.interventionSince.map { Date(timeIntervalSince1970: $0) } ?? open?.since ?? now
            let said = notice.flatMap { noticeIsHard(kind: $0.type) ? $0.message : nil }
            // The notice only lends its sentence and `since`: the judge's confirmed dialog is what stands.
            let standIn = UserNotice(message: said ?? "", at: since, type: nil, sessionID: nil)
            current = openWaitRequest(provider: "claude", sessionKey: identity.key, notice: standIn, waiting: true,
                                      question: question, questionSince: since,
                                      permissionTool: nil, dialogWaitingFor: registryWaitingFor,
                                      confirmedDialog: true)
        }
        var resolution: SessionWaitResolution?
        if current == nil, open != nil {
            // A request recovered from a seed has no generation of its own (`nil`): same supervisor, same child.
            resolution = claudeCloseResolution(openGeneration: openGeneration, generation: verdict.windowGeneration)
        }
        events += reconcileWaitRequests(previous: open, current: current, resolution: resolution,
                                        identity: identity, provider: "claude", now: now)
        open = current
        openGeneration = current == nil ? nil : verdict.windowGeneration
        if let pid, open != seeded {
            writeSeed(pid: pid)
            seeded = open
        }
        return events
    }

    /// Supervisor shutdown (plan §4.1b's fifth rule, §6.11): a standing request resolves
    /// `session-ended` first, then `session.ended` closes the session itself.
    mutating func finish(now: Date, reason: SessionEndReason? = nil) -> [SessionWaitEvent] {
        var events = takeStaleSeedEvents(now: now)
        events += reconcileWaitRequests(previous: open, current: nil, resolution: .sessionEnded,
                                        identity: identity, provider: "claude", now: now)
        open = nil
        openGeneration = nil
        events.append(makeSessionWaitEvent(.ended, request: nil, resolution: nil, identity: identity,
                                           provider: "claude", now: now, reason: reason))
        if let pid { try? FileManager.default.removeItem(at: SessionWaitTracker.seedFile(pid: pid, dir: dir)) }
        return events
    }
}
