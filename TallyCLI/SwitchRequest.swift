import Foundation

// How a `tally switch` reaches ONE running session: the request file it writes, the documents a
// supervisor publishes so it can be found, and whether that supervisor will read one at all. The
// decision a supervisor then makes about that request, and the command that writes it, live next
// door in SessionSwitch.swift; this side is what the CLI, the supervisor and the state-directory
// sweep all have to agree on (the same division ReloadRequest.swift keeps from Reload.swift).
//
// WHICH session a command belongs to is next door again, in SessionAddressing.swift: the lookup, the
// trust rule a second-hand marker is weighed by, and the witnesses that narrow it. It was carved out
// of this file rather than written apart from it, so the reasoning there is this file's own history.
//
// A reload speaks to EVERY session through one file. This speaks to one, so the file is named for
// its reader: the supervisor's pid, which that supervisor stamps into its child's environment
// (`TALLY_SUPERVISOR_PID`, Supervisor.swift) and every process the child spawns inherits - the
// agent's own shell included, which is the main path (Claude asked mid-conversation to move
// accounts runs the command itself). A shell opened separately in the project directory carries no
// such marker, and falls back to the registry of live supervisors and the directory each publishes.

// MARK: - The request file

/// One request file per supervised session, named for the supervisor pid that will read it.
/// A directory rather than a single file because these are addressed: two sessions can each have one
/// pending, and neither may read the other's.
let switchRequestDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/switch")

/// The account id that means "no account": `tally switch --auto`, asking the supervisor to drop the
/// session pin a previous switch left behind (SessionSwitch.swift).
///
/// The flag the user types and the token the file carries are ONE string on purpose: the request
/// file is the only channel between the command and the supervisor, so a second spelling would be a
/// second thing to keep in step for no gain. It cannot collide with a real account: an id is
/// `<provider>:<config-dir name>` (Snapshot.swift), so it always carries a colon and never starts
/// with a dash.
let switchAutoRequest = "--auto"

/// The account id that means "whichever account Tally would hand this session to": `tally account
/// --handoff`. The supervisor picks the target itself with the cap handoff's own rules
/// (AccountHandoff.swift), so the request names nobody. Same reasoning as `switchAutoRequest`: one
/// file, one reserved token that no `<provider>:<config-dir name>` id can equal. A supervisor from a
/// build before this reads it as an account that does not exist, which is why the CLI judges the
/// supervisor's version before it writes one.
let switchHandoffRequest = "--handoff"

/// Which surface wrote a switch request, carried on line 4 of the file.
///
/// It exists for ONE reader: the resume a supervisor offers after a move (SelfSwitchResume.swift),
/// which may only follow a move the conversation asked for ITSELF. Nothing else reads it, and every
/// value but `session` means "a person chose this" or "cannot say", which is the silent answer. A
/// file a build before B-558's runner left with `chrome-hook` on line 4 parses with no origin
/// (`parseSwitchRequest`), so it still moves the session and arms no carry-on line.
enum SwitchOrigin: String, Equatable {
    /// `tally account` run by a process whose own environment names this session
    /// (`TALLY_SUPERVISOR_PID`, adopted by the lookup): the agent's tool call is the main path.
    case session
    /// `tally account` from a shell that found the session by its directory.
    case shell
    /// A `/tally` or `/tally-account` prompt hook, which answers a person's prompt with no turn.
    case promptHook = "prompt-hook"
    /// The native picker: a person choosing a row on a panel.
    case picker
}

/// What a request records about its writer. `session` survives only when the marker in this
/// process's environment is the one the lookup landed on; a command that found its session by
/// looking is somebody else's shell.
func switchRequestOrigin(surface: SwitchOrigin, adopted: String?) -> SwitchOrigin {
    surface == .session && adopted == nil ? .shell : surface
}

/// A parsed switch request: when it was made, and the account it names.
struct SwitchRequest: Equatable {
    /// MILLISECONDS since the unix epoch, unlike the reload stamp's seconds. The supervisor acts
    /// only on a stamp strictly newer than the one it has served, and this request is typed by hand
    /// INSIDE the session it moves: "switch to A" and, on seeing the wrong account, "switch to B" a
    /// moment later are one sequence a person really performs, and at second resolution the second
    /// one reads as already served and vanishes silently.
    let epoch: Int
    /// The account id the snapshot lists, not the name that was typed: the CLI resolves the name
    /// against the live fleet at write time (the same rule `tally project set --account` follows),
    /// so a label renamed while the request sat here still moves the session to the right account.
    let accountID: String
    /// The conversation this was typed into, as Claude Code itself reported it, or nil when the
    /// surface that wrote it had no such report (a person's own shell). What it is FOR, and why a
    /// request has to carry it at all, is RequestTranscript.swift.
    ///
    /// A `var` with a default so the memberwise initialiser keeps working unchanged, which is the
    /// same additivity the file format below promises the other way round.
    var transcriptID: String?
    /// Who wrote it (`SwitchOrigin`), or nil when the file has no fourth line: a request from a
    /// build before it existed, which reads as "cannot say".
    var origin: SwitchOrigin? = nil

    /// This request releases the session pin rather than naming somewhere to go.
    var isUnpin: Bool { accountID == switchAutoRequest }
    /// This request asks the supervisor to choose the account (`switchHandoffRequest`).
    var isHandoff: Bool { accountID == switchHandoffRequest }
}

/// Parse the file body: the stamp on line 1, the account id on line 2, the conversation it was typed
/// into on line 3 (empty, or absent altogether, meaning "nothing can say"). Pure, so the format is
/// testable without a home directory. Anything unparseable is nil - no request - rather than a
/// partial one: a truncated write must never read as a switch to an account nobody named.
///
/// LINE 3 IS ADDITIVE IN BOTH DIRECTIONS, which is the whole of its compatibility story: a file
/// written before it existed simply has no third line and parses exactly as it always did, and a
/// supervisor from such a build reads lines 1 and 2 of a new file and ignores what follows. An
/// unusable value (one that could not name a transcript, `isTranscriptSessionID`) reads as ABSENT
/// rather than as a broken request: it says nothing about the account, which is the instruction.
/// LINE 4 names the writer (`SwitchOrigin`) on the same additive terms.
func parseSwitchRequest(_ raw: String) -> SwitchRequest? {
    let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    guard let epoch = lines.first.flatMap({ Int($0) }),
          let accountID = lines.dropFirst().first, !accountID.isEmpty else { return nil }
    let transcript = lines.dropFirst(2).first.flatMap { isTranscriptSessionID($0) ? $0 : nil }
    // LINE 4, additive on the terms line 3 is: absent or unknown reads as nil.
    let origin = lines.dropFirst(3).first.flatMap { SwitchOrigin(rawValue: $0) }
    return SwitchRequest(epoch: epoch, accountID: accountID, transcriptID: transcript,
                         origin: origin)
}

func switchRequestFile(sessionKey: String, dir: URL = switchRequestDir) -> URL {
    dir.appendingPathComponent(sessionKey)
}

/// This session's pending request, or nil when there is none (or it cannot be read).
func readSwitchRequest(sessionKey: String, dir: URL = switchRequestDir) -> SwitchRequest? {
    guard let raw = try? String(contentsOf: switchRequestFile(sessionKey: sessionKey, dir: dir),
                                encoding: .utf8) else { return nil }
    return parseSwitchRequest(raw)
}

/// Stamp a request for one session. Atomic (Foundation writes temp + rename), so a supervisor
/// polling mid-write reads either the previous request or this one, never half of either.
///
/// The third line is written even when there is nothing to put on it, the way the model request
/// writes its own unnamed effort: one shape on disk is one shape to read back, and a reader old
/// enough to know only the first two lines is unaffected either way.
func writeSwitchRequest(accountID: String, sessionKey: String, transcriptID: String? = nil,
                        origin: SwitchOrigin? = nil, now: Date = Date(),
                        dir: URL = switchRequestDir) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let body = "\(Int(now.timeIntervalSince1970 * 1000))\n\(accountID)\n"
        + "\(transcriptRequestLine(transcriptID))\n\(origin?.rawValue ?? "")\n"
    try body.write(to: switchRequestFile(sessionKey: sessionKey, dir: dir), atomically: true,
                   encoding: .utf8)
}

/// The request is served (or found to be about nothing): unlink it. The served stamp in memory is
/// what makes the decision idempotent; this only keeps the directory from collecting husks.
func clearSwitchRequest(sessionKey: String, dir: URL = switchRequestDir) {
    try? FileManager.default.removeItem(at: switchRequestFile(sessionKey: sessionKey, dir: dir))
}

/// Drop requests addressed to supervisors that are gone: a session can exit with one still pending
/// (it was queued behind a turn that never ended), and the OS reuses pids. Swept by the CLI as it
/// writes, which is the only moment anything here grows.
///
/// Named for the SESSION rather than for the switch, and the directory is a required argument, so
/// every per-session request directory sweeps through this one loop: `tally model` writes into its
/// own (ModelRequest.swift) under the same naming rule, and a second copy of this loop would be a
/// second answer to "is that pid still alive".
///
/// Its own function rather than `sweepDeadSupervisorState` pointed at these directories, though the
/// two loops look alike: that one reads names through `supervisorStatePid`, which accepts the
/// suffixed documents the state directory holds, and NOTHING here is ever suffixed. Sharing it would
/// make these directories' naming contract the other one's, so a document added there could start
/// being deleted from here.
func sweepDeadSessionRequests(dir: URL, keeping kind: String? = nil) {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir,
        includingPropertiesForKeys: nil)) ?? []
    for file in files {
        guard let pid = pid_t(file.lastPathComponent), !supervisorAlive(pid), !restartSlotKept(file, kind: kind) else { continue }
        try? FileManager.default.removeItem(at: file)
    }
}

// MARK: - Which session is asking

/// The suffix under which a supervisor publishes the directory its session runs in, beside its
/// presence entry in `supervisorStateDir` (the track the drift badge and the pending notice share).
///
/// It exists only for the fallback below - a shell opened separately in a project directory, with no
/// session marker in its environment. The supervisor's own cwd cannot change while it runs, so this
/// is written once at startup and never again.
let supervisorCwdSuffix = ".cwd"

func supervisorCwdFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + supervisorCwdSuffix)
}

/// Publish this supervisor's working directory. Best-effort, like everything else on this track:
/// failing to write it costs the fallback, never the session.
func writeSupervisorCwd(_ cwd: String, pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? realpathString(cwd).write(to: supervisorCwdFile(pid: pid, dir: dir), atomically: true,
                                   encoding: .utf8)
}

/// The suffix of the file naming the Claude Code a supervisor is running.
let supervisorChildSuffix = ".child"

func supervisorChildFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + supervisorChildSuffix)
}

/// Publish the pid of the Claude Code this supervisor just spawned.
///
/// A FILE OF ITS OWN, beside the directory this supervisor runs in and for the same reason: it is
/// known at spawn and it is true from that instant, where the context reading next door does not
/// exist until the conversation has had a turn with usage in it (`SessionContextWriter.sync`
/// returns on a nil token count, deliberately - inventing a number nobody measured would be worse
/// than silence). Riding this witness on that document made it arrive LATE, and a bare
/// `/tally-model` typed as the first thing in a fresh session is the single commonest way to reach
/// this feature: the witness has to be there before the first turn, not after it (codex review of
/// 49dcdcd). It also has to be replaced at a relaunch, which is why it is written at the spawn
/// rather than once at start-up.
///
/// Best-effort like everything else on this track: failing to write it costs the fallback witnesses,
/// never the session.
func writeSupervisorChild(_ child: pid_t, pid: String, dir: URL = supervisorStateDir) {
    let file = supervisorChildFile(pid: pid, dir: dir)
    // TAKEN AWAY FIRST, and the order is the guard. A publish that fails at a relaunch (a full
    // disk, a permission that changed under us) used to leave the PREVIOUS child's pid in place,
    // and a stale pid here is worse than no pid at all: it reads as a confident "not this session",
    // which removes the only real candidate and skips the fallbacks with it - so every `/tally-*`
    // in that session fails until it restarts (codex review of bc606c4). Removing first turns that
    // failure into an ABSENT file, which every witness reads as "cannot say" and passes on.
    try? FileManager.default.removeItem(at: file)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? String(child).write(to: file, atomically: true, encoding: .utf8)
}

/// The parent of a live process, straight from the kernel: the one field of `processIdentity`
/// (TranscriptIdentity.swift, which states why this is a `sysctl` and not the `ps` table next door)
/// that this track asks for. nil when the pid is gone or cannot be asked about.
func parentProcessID(_ pid: pid_t) -> pid_t? { processIdentity(pid)?.parent }

/// The Claude Code that supervisor is running, or nil when there is no answer to be had.
///
/// TWO THINGS ARE CHECKED, and neither is the file's contents. A publish that fails leaves the
/// previous child's pid behind (the removal above narrows that, and a directory which has become
/// unwritable defeats both halves of it), so the value on disk cannot be taken as a fact:
///
///   - THE PROCESS MUST BE RUNNING. A relaunch terminates the old child before spawning the new
///     one, so a stale value names a process that has exited - and reading it as a fact is exactly
///     the failure this guard exists to prevent: it makes the one real candidate look "provably not
///     it", removing it and skipping the fallbacks behind it.
///   - AND IT MUST BE THIS SUPERVISOR'S OWN CHILD. Liveness alone is not enough, because pids are
///     reused: the OS can hand a stale pid to something else entirely, and that process is alive.
///     The child is spawned directly by the supervisor (`spawnChild`, posix_spawnp), so its parent
///     IS the supervisor, and a reused pid would have to land under the very same parent to fool
///     this. Nothing sweeps the residue for us - the sweep is keyed on the SUPERVISOR's pid, and a
///     supervisor that is still alive keeps its own stale `.child` file forever (a claim to the
///     contrary stood in this comment until codex read it, 3c0635a) - so this check is the whole
///     defence rather than a narrowing of one.
func readSupervisorChild(pid: String, dir: URL = supervisorStateDir) -> Int? {
    guard let raw = try? String(contentsOf: supervisorChildFile(pid: pid, dir: dir),
                                encoding: .utf8),
          let child = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          let running = pid_t(exactly: child), supervisorAlive(running),
          let supervisor = pid_t(pid), parentProcessID(running) == supervisor else { return nil }
    return child
}

func readSupervisorCwd(pid: String, dir: URL = supervisorStateDir) -> String? {
    supervisorStateLine(supervisorCwdFile(pid: pid, dir: dir))
}

/// Publish the account this supervisor just launched its child on.
///
/// THE SAME REASON THE CHILD PID IS A FILE OF ITS OWN, one question over: it is known at the spawn
/// and true from that instant, where the context reading next door does not exist until the
/// conversation has had a turn with usage in it. A roster built from the reading alone therefore
/// omits every session that has not answered yet, which is exactly the session somebody is looking
/// for when they ask what is running (codex review of d2d620e). Written at each spawn rather than
/// once at start-up, so a handoff republishes the account its next child actually runs on.
///
/// WRITTEN AT BOTH MOMENTS THE ACCOUNT MOVES, which is what makes it the first witness on this axis.
/// A handoff writes it where it decides, beside the reading's own republish
/// (`SessionContextWriter.accountChanged`, Supervisor.swift), and the spawn writes it again for the
/// child that actually starts. It used to be written only at the spawn, and this comment used to
/// claim the two documents could not disagree: they could, for the whole of a child tear-down, and
/// the reader was made to prefer the reading because of it (codex review of 005b5f2).
///
/// AND WHY IT LEADS THE READING NOW THAT THEY MOVE TOGETHER: the reading is published best-effort
/// through a writer that keeps an in-memory copy of what it believes is on disk, so a write that
/// silently fails leaves the OLD account in the file while the copy moves on - after which the
/// thousand-token delta suppresses every retry and an idle session keeps naming an account it has
/// left for as long as it runs (codex review of ff5b2a0). This file has no such memory: each write
/// replaces the whole of it, and a failed one leaves nothing rather than something stale (below).
/// So the inventory asks this first and falls back to the reading, which is all a supervisor from a
/// build before this file ever published.
///
/// TAKEN AWAY FIRST, like the child pid beside it and for the same reason (`writeSupervisorChild`
/// carries the incident): `write(atomically:)` renames a temporary over the destination, so a
/// publish that fails at a relaunch would leave the PREVIOUS account in place - and for a session
/// that has no reading yet, there is no second witness to refuse it, so it would be reported on an
/// account it has left until it exits. Removing first turns that into an absent file, which every
/// reader takes as "cannot say".
///
/// Best-effort like everything else on this track: failing to write it costs the entry's account,
/// never the session.
func writeSupervisorAccount(_ accountID: String, pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.removeItem(at: supervisorAccountFile(pid: pid, dir: dir))
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? accountID.write(to: supervisorAccountFile(pid: pid, dir: dir), atomically: true,
                         encoding: .utf8)
}

/// The live supervisors running in `cwd`, sorted so the answer is stable. Fully resolved on both
/// sides (/tmp -> /private/tmp), which is how the supervisor wrote it.
func supervisorsInDirectory(_ cwd: String, dir: URL = supervisorStateDir) -> [String] {
    let target = realpathString(cwd)
    return liveSupervisorPids(dir: dir)
        .filter { readSupervisorCwd(pid: String($0), dir: dir) == target }
        .map(String.init)
        .sorted()
}

/// The conversations being written in `cwd` right now, which is what a launch must not resume into
/// (LaunchResume.swift): two processes on one transcript is how turns get orphaned, and Claude Code
/// does not refuse it for you.
///
/// TWO WITNESSES, and each covers what the other cannot. The supervisor's own publish follows a
/// `/clear` and a fork but only exists once the conversation has had a turn with a usage reading in
/// it; the status line's report (TranscriptIdentity.swift) lands within a render of the session
/// starting, long before that. Taken together rather than ranked, because this is a UNION and not a
/// choice: an id either witness names is one somebody is writing.
///
/// The report is admitted only while the Claude Code that filed it is still that process, which is
/// the same stamp comparison `adoptReportedTranscript` makes and it matters here for the opposite
/// reason: over-naming a conversation as live would push this launch onto an older one, which is the
/// very regression the caller exists to end.
///
/// A THIRD WITNESS, AND IT IS NOT A SUPERVISOR'S. Both readings above are keyed by a supervisor pid,
/// and four launch paths never get a supervisor at all - an exported `CLAUDE_CONFIG_DIR`, an
/// `--account` pin, `--no-handoff`, a denormalized pin - so the sessions they start were invisible
/// here however plainly they were writing (codex review of fcf2037). Those launches register
/// themselves before they exec (UnmanagedLaunch.swift), out of a directory of their own, and this is
/// a UNION with the supervised witnesses for the same reason those two are a union with each other:
/// an id anybody names is one somebody is writing.
///
/// `excluding` IS FOR THE ONE CALLER THAT IS ITSELF ONE OF THE WITNESSES: a handoff asking whether
/// the conversation it is about to resume is already being written would otherwise read its own
/// publish and refuse every resume there is (HandoffResume.swift). A launch names nobody, because a
/// launch has no session of its own yet. Only the two supervisor-keyed witnesses are dropped: the
/// unmanaged register below is keyed by nothing this session could have written, since a supervised
/// session never appears in it (UnmanagedLaunch.swift).
func liveConversations(in cwd: String, excluding: String? = nil, dir: URL = supervisorStateDir,
                       unmanagedDir: URL = unmanagedLaunchDir) -> Set<String> {
    Set(conversationHolders(in: cwd, excluding: excluding, dir: dir, unmanagedDir: unmanagedDir).keys)
}

/// Who is holding a conversation: the pid a person can find, and whether Tally supervises it.
struct ConversationHolder: Equatable {
    let pid: String
    let supervised: Bool
}

/// `liveConversations` with the holder of each id kept, which is what a refusal has to name. One
/// rule for both: the set above is exactly this map's keys.
///
/// A supervised witness is named by its supervisor pid (the key `tally status` lists); an unmanaged
/// one by its Claude Code pid. On a collision the unmanaged entry wins, since its pid is the actual
/// `claude` process the person can look up in a terminal.
func conversationHolders(in cwd: String, excluding: String? = nil, dir: URL = supervisorStateDir,
                         unmanagedDir: URL = unmanagedLaunchDir) -> [String: ConversationHolder] {
    var holders: [String: ConversationHolder] = [:]
    for pid in supervisorsInDirectory(cwd, dir: dir) where pid != excluding {
        let holder = ConversationHolder(pid: pid, supervised: true)
        if let id = readSessionContext(pid: pid, dir: dir)?.transcriptSessionID { holders[id] = holder }
        if let report = readTranscriptIdentity(pid: pid, dir: dir),
           processStamp(report.claudeCode.pid) == report.claudeCode { holders[report.id] = holder }
    }
    for (id, pid) in unmanagedHolders(in: cwd, dir: unmanagedDir) {
        holders[id] = ConversationHolder(pid: String(pid), supervised: false)
    }
    return holders
}

/// The account a supervised session is running on RIGHT NOW, or nil when nothing can say.
///
/// The supervisor publishes it beside its presence entry, rewritten by every handoff
/// (SessionContext.swift), which makes it the only answer that describes the session being asked
/// about rather than the shell doing the asking. It appears once that session has had a turn with a
/// usage reading in it, so a conversation that has not said anything yet has none.
///
/// TWO WITNESSES, and the answer is only given when they do not contradict each other.
///
/// From ANOTHER shell in the project directory there is only one: that shell's own config home
/// describes whatever launched IT, so the published reading is all there is. Its staleness window is
/// stated rather than hidden - from a handoff until the supervisor publishes again, it can name the
/// account the session just left - and the supervisor narrows it by republishing at the relaunch
/// itself (`SessionContextWriter.accountChanged`).
///
/// From INSIDE the session (`isThisSession`) there are two, and each is fresh in a way the other is
/// not. The environment IS that session's, exported when the supervisor spawned the child this shell
/// descends from... unless this shell is OLDER than the last handoff. A long-lived background
/// process started before the move still carries the pre-handoff `CLAUDE_CONFIG_DIR` and still sees
/// a live `TALLY_SUPERVISOR_PID` (the pid does not change when the child does), so on its own the
/// environment would answer "already on A" for a session that has since moved to B - dropping a
/// deliberate "switch back to A" as a no-op. The published file is fresh in the opposite direction:
/// written on a poll tick and at every relaunch, it follows the moves and lags the seconds after
/// one.
///
/// So they are required to AGREE. Agreement means both describe the same account, and either being
/// silent (nothing published yet; a home that matches no account) leaves the other to answer alone.
/// A disagreement is exactly the case where neither can be trusted, and it answers nil.
///
/// nil is not "not there": the caller reads it as "do not decide here", writes the request anyway,
/// and the supervisor settles it against the account the session is really on at that moment (its
/// `alreadyThere` branch consumes the request and restarts nothing).
func sessionAccountID(sessionKey: String, isThisSession: Bool, provider: Provider,
                      accounts: [Snapshot.Account],
                      dir: URL = supervisorStateDir,
                      environment: [String: String] = ProcessInfo.processInfo.environment)
    -> String? {
    let published = readSessionContext(pid: sessionKey, dir: dir)?.accountID
    guard isThisSession else { return published }
    let home = environment[provider.envKey] ?? defaultHome(provider)
    let fromEnvironment = accounts.first { $0.provider == provider.id && $0.launchHome == home }?.id
    guard let fromEnvironment else { return published }
    guard let published else { return fromEnvironment }
    return fromEnvironment == published ? fromEnvironment : nil
}

/// The session marker in this process's environment, or nil when there is none (or its supervisor
/// has died, which a marker inherited by something long-lived could outlive).
func liveSessionMarker(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard let value = env["TALLY_SUPERVISOR_PID"], let pid = pid_t(value),
          supervisorAlive(pid) else { return nil }
    return value
}

/// Whether the supervisor watching this session will act on a request at all, judged from the build
/// it stamped into the environment against the installed one - the same two values the status line's
/// supervision note compares (SupervisorRuntime.swift).
///
/// It exists because the failure it prevents is SILENT. A supervisor from a build without a given
/// feature registers, stamps its pid, and polls nothing for it: the request would be written, read
/// by nobody, and the session would sit as it was while the command reported success.
///
/// Named for the REQUEST rather than for the switch, because the question is about the supervisor
/// and not about the axis: `tally model` writes into a directory of its own and asks exactly this
/// before it does (ModelCommand.swift). A second copy would be a second answer to "is that
/// supervisor new enough".
enum RequestHonourability: Equatable {
    /// The supervisor reads these requests itself: the current build, or one deferring a routine update.
    case honoured
    /// An older build that replaces itself at the next idle moment and reads the
    /// request when it comes back. Worth saying, because that wait is the whole delay.
    case afterSelfUpdate
    /// No version stamp at all: a supervisor too old to self-update, so nothing will ever read it.
    case tooOld
}

extension RequestHonourability {
    var ffi: FfiHonourability {
        switch self {
        case .honoured: return .honoured
        case .afterSelfUpdate: return .afterSelfUpdate
        case .tooOld: return .tooOld
        }
    }
}

/// Read off the status line's own supervision note rather than comparing the two versions again
/// (SupervisorRuntime.swift): what "outdated" means is one rule, and a second copy of it here would
/// be free to drift into telling the user something the badge on their status line denies. Asked
/// only where a live session marker was found, so `steered` and `supervised` are true by
/// construction. `.ok` covers the case with no installed version to compare against (a standalone or
/// dev build of this CLI), which assumes it works rather than asserting a problem it cannot see.
func requestHonourability(supervisorVersion: String?, installedVersion: String?,
                          floor: String? = nil) -> RequestHonourability {
    switch supervisionStatus(steered: true, supervised: true, supervisorVersion: supervisorVersion,
                             installedVersion: installedVersion, floor: floor) {
    case .unknown: return .tooOld
    case .outdated: return .afterSelfUpdate
    case .ok, .deferred, .notSteered, .notSupervised: return .honoured
    }
}

/// The same question asked of the live world, which is what every command that writes a request has
/// to ask before it writes one (`attemptSwitch`, `attemptModel`).
///
/// `marker` is the session marker the caller already read for the lookup. It is asked ONLY when the
/// session named ITSELF: the environment carries that session's supervisor build, and a session
/// found through the directory fallback carries nothing to compare, so there is no version there to
/// judge and the request is written on the assumption that it will be read.
func liveRequestHonourability(marker: String?) -> RequestHonourability {
    guard marker != nil else { return .honoured }
    let installed = installedBuild()
    return requestHonourability(
        supervisorVersion: ProcessInfo.processInfo.environment["TALLY_SUPERVISOR_VERSION"],
        installedVersion: installed.version, floor: installed.floor)
}
