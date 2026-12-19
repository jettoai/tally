import Darwin
import Foundation

// Safeguard model-drift observation: the value types, the pure episode state machine, the audit-log
// writers, and the per-supervisor state file the status line reads. Split from
// SupervisorRuntime.swift for file size, with the poll-loop wiring (`observeDrift`) at the end:
// Supervisor.swift is at its own size cap, and the loop only needs the one call.

// MARK: - Safeguard model drift (Fable falls back to Opus and stays there)

/// One Fable safeguard fallback event from the transcript (`model_refusal_fallback`): the model it
/// swapped away from, the model it landed on, the API's refusal category, when it happened, and the
/// uuid of the user message that triggered it (for looking up a log excerpt). A structured system
/// event, shape-distinct from a quota cap, so the two never cross-classify.
struct SafeguardFlag: Equatable, Codable {
    let at: Date
    let from: String
    let to: String
    let category: String
    let refusedUUID: String?
    /// The event's OWN uuid: the pointer a restore is deduped and logged against
    /// (SafeguardDrift.swift). Optional because a pointer is a convenience - a transcript carrying
    /// none still drifts, and the flag's timestamp names the same line.
    let uuid: String?
}

/// A model id trimmed to its family for a compact display: drop a leading `claude-`, keep the first
/// dash-separated segment (`claude-fable-5` -> `fable`, `claude-opus-4-8` -> `opus`).
func shortModelName(_ id: String) -> String {
    var name = id.lowercased()
    if name.hasPrefix("claude-") { name.removeFirst("claude-".count) }
    return String(name.prefix { $0 != "-" })
}

/// Pure state machine tracking one supervised session's drift episode, so the poll loop's wiring
/// (log, state file, gate) is testable without spawning a child. It is fed the newest safeguard
/// flag, the actual serving model, and the session's expected primary each tick; it emits a
/// `started`/`cleared` edge and answers `isActive` (the gate the quota-degradation paths read). A
/// drift persists until the actual model returns to the primary (the user ran `/model` to switch
/// back); a session with no declared primary clears against the model the flag drifted from, so the
/// episode always has an exit. Nothing here restarts a child - observation only.
struct DriftMonitor: Codable {
    enum Event: Equatable {
        case started(SafeguardFlag)
        case cleared(TimeInterval)   // episode duration in seconds
    }

    private(set) var isActive = false
    /// The model the session drifted away from: the badge's `/model <from>` hint names it, and the
    /// restore aims the session back at the depth it was declared with.
    private(set) var activeFrom: String?
    /// The newest flag consumed. Strictly-newer comparison dedups a flag re-read on later scans and,
    /// held past a clear, stops the same flag from re-opening a closed episode.
    private var lastFlagAt: Date?
    private var episodeStart: Date?
    /// True once THIS episode's restore has been announced and logged, so the note is written once
    /// however long the session stays busy before it can be restarted (SafeguardDrift.swift). Held
    /// here rather than in the poll loop because it is episode state: a new flag re-arms it below,
    /// and a cleared episode leaves nothing queued.
    private(set) var restoreQueued = false

    /// Fold this tick's inputs into the episode, returning an edge event or nil. A strictly-newer
    /// flag opens an episode (or, mid-episode, re-arms the restore it had already announced); the
    /// actual model matching the primary again closes it.
    mutating func tick(flag: SafeguardFlag?, actualModel: String?, primary: String?,
                       now: Date = Date()) -> Event? {
        if let flag, lastFlagAt.map({ flag.at > $0 }) ?? true {
            lastFlagAt = flag.at
            // A newer flag is a new switch with a pointer of its own, so it is announced and
            // deduped on its own merits rather than being swallowed by the previous one.
            restoreQueued = false
            if !isActive {
                isActive = true
                activeFrom = flag.from
                episodeStart = flag.at
                return .started(flag)
            }
            return nil
        }
        if isActive, let actual = actualModel?.lowercased(),
           let expected = (primary ?? activeFrom)?.lowercased(), actual.contains(expected) {
            let duration = now.timeIntervalSince(episodeStart ?? now)
            isActive = false
            activeFrom = nil
            episodeStart = nil
            restoreQueued = false
            return .cleared(duration)
        }
        return nil
    }

    mutating func markRestoreQueued() { restoreQueued = true }

    /// Take the announcement back: the queued restore lost its target while it waited, so the badge
    /// and the state must stop claiming one is coming. The episode itself is untouched - the session
    /// is still drifted, it just has nothing queued against it any more.
    mutating func clearRestoreQueued() { restoreQueued = false }
}

/// Normalize a trigger excerpt for the log: control whitespace collapsed to spaces, inner quotes
/// dropped (the field is quoted), capped at `limit`. nil in -> nil out; an empty result is nil.
func sanitizeExcerpt(_ raw: String?, limit: Int = 160) -> String? {
    guard let raw else { return nil }
    let flattened = raw
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\"", with: "'")
        .trimmingCharacters(in: .whitespaces)
    guard !flattened.isEmpty else { return nil }
    return String(flattened.prefix(limit))
}

/// Append a drift episode to the handoff log (grep `drift=`). The excerpt is sanitized and never
/// carries a token; a user prompt is trimmed to a snippet, not stored whole.
func logDrift(sessionID: String?, flag: SafeguardFlag, excerpt: String?, now: Date = Date(),
              log: URL = handoffLog) {
    let sid = sessionID.map { String($0.prefix(8)) } ?? "unknown"
    var line = "\(ISO8601DateFormatter().string(from: now)) session=\(sid) " +
        "drift=\(flag.from)->\(flag.to) category=\(flag.category)"
    if let excerpt = sanitizeExcerpt(excerpt) { line += " excerpt=\"\(excerpt)\"" }
    appendHandoffLine(line + "\n", to: log)
}

/// Append a drift-cleared line (grep `drift-cleared`) with the episode's duration in whole minutes.
func logDriftCleared(sessionID: String?, duration: TimeInterval, now: Date = Date(),
                     log: URL = handoffLog) {
    let sid = sessionID.map { String($0.prefix(8)) } ?? "unknown"
    appendHandoffLine("\(ISO8601DateFormatter().string(from: now)) session=\(sid) " +
        "drift-cleared after=\(Int(duration / 60))m\n", to: log)
}

// The per-supervisor state file itself (~/.tally/supervisor-state/<supervisorPID>) is declared in
// ReloadRequest.swift, which both targets compile: its EXISTENCE is the live-session registry a
// reload request counts, and its CONTENT is the drift episode written and read below. One file per
// supervisor pid so concurrent sessions never share a document, written atomically (temp + rename);
// emptied when an episode clears or on handoff, unlinked on exit.

/// What the status line needs to render the drift badge (`from -> to (category)`).
struct DriftState: Equatable {
    let from: String
    let to: String
    let category: String
    /// True while a safeguard restore is queued and waiting for the session to go idle
    /// (SafeguardDrift.swift). The badge says so, because the wait can be long and a restart nobody
    /// announced reads as the session dying on its own.
    let restorePending: Bool

    init(from: String, to: String, category: String, restorePending: Bool = false) {
        self.from = from
        self.to = to
        self.category = category
        self.restorePending = restorePending
    }
}

/// Write the active drift to this supervisor's state file. Tab-separated
/// `from\tto\tcategory\tepoch\trestore` (the epoch rides along for after-the-fact debugging; the
/// badge uses the first three plus the restore marker). Best-effort.
///
/// The fifth field is appended rather than woven in so a file written by an older supervisor still
/// reads (the reader takes four fields as a drift with no restore queued), which matters while an
/// app update is rolling: the status line is the NEW binary reading a file the OLD one wrote.
func writeDriftState(_ flag: SafeguardFlag, pid: String, restorePending: Bool = false,
                     dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let marker = restorePending ? "restoring" : ""
    try? "\(flag.from)\t\(flag.to)\t\(flag.category)\t\(flag.at.timeIntervalSince1970)\t\(marker)"
        .write(to: dir.appendingPathComponent(pid), atomically: true, encoding: .utf8)
}

/// Register this supervisor as live with no drift episode: an EMPTY state file. Written at startup
/// and again whenever an episode ends, so a healthy session is present in the registry too and not
/// just a drifting one. Best-effort.
func markSupervisorLive(pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? "".write(to: dir.appendingPathComponent(pid), atomically: true, encoding: .utf8)
}

/// End the drift episode while the supervisor keeps running (episode cleared, or it is handing
/// off): the badge stops because an empty body reads as no drift, and the presence entry stays so
/// the live-session count still sees this supervisor.
func clearDriftState(pid: String, dir: URL = supervisorStateDir) {
    markSupervisorLive(pid: pid, dir: dir)
}

/// Unlink the whole state file: this supervisor is exiting, so it is neither drifting nor live.
/// Best-effort; a missing file is a no-op.
func removeSupervisorState(pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.removeItem(at: dir.appendingPathComponent(pid))
}

/// Read a supervisor's drift state, or nil when the file is absent or malformed.
func readDriftState(pid: String, dir: URL = supervisorStateDir) -> DriftState? {
    guard let raw = try? String(contentsOf: dir.appendingPathComponent(pid), encoding: .utf8)
    else { return nil }
    let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "\t", omittingEmptySubsequences: false)
    guard parts.count >= 4 else { return nil }
    return DriftState(from: String(parts[0]), to: String(parts[1]), category: String(parts[2]),
                      restorePending: parts.count > 4 && parts[4] == "restoring")
}

/// Unlink state files whose supervisor is gone or whose legacy pid now belongs to another process.
/// A SIGKILLed supervisor never runs its clear path, so files would otherwise accumulate, and once
/// the OS reuses that pid the liveness probe would repaint a stale badge (and count a session that is
/// long gone as one a reload request will restart). Files that are not named for a pid are left
/// alone (nothing of ours, or a future format).
///
/// Both files a supervisor can leave behind are swept, the presence/drift file and the pending
/// notice beside it (`supervisorStatePid` reads either name): a dead session's leftover "reload at
/// idle" would otherwise be repainted for the next process to inherit that pid, which is the same
/// stale-badge failure this exists to prevent. A DAMAGED monitored registration remains fail-closed:
/// only a proven generation mismatch removes it, preserving the live owner's refusal marker.
func sweepDeadSupervisorState(dir: URL = supervisorStateDir) {
    let files = (try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: nil)) ?? []
    let stale = Set(files.compactMap { supervisorStatePid(ofFile: $0.lastPathComponent) }.filter { pid in
        guard supervisorAlive(pid) else { return true }
        let key = String(pid)
        if SessionMonitoring.isMarked(pid: key, dir: dir) {
            return SessionMonitoring.staleGeneration(pid: key, dir: dir)
        }
        return !supervisorPresenceIsLive(pid: pid, dir: dir)
    })
    for file in files {
        guard let pid = supervisorStatePid(ofFile: file.lastPathComponent), stale.contains(pid) else { continue }
        try? FileManager.default.removeItem(at: file)
    }
}

// MARK: - Poll-loop wiring

/// One poll tick's drift observation, applied to the supervisor's state: fold this tick's transcript
/// evidence into the episode, log the edge, and keep the status-line state file in step.
/// Observation only - nothing here plans a relaunch; what the loop takes from it is
/// `drift.isActive`, which gates the quota-degradation paths so a deliberate safeguard switch is
/// never mistaken for a dry flagship window.
///
/// It says nothing on the terminal. The episode is not something the supervisor is about to act on,
/// so it belongs in the badge the status line paints for as long as the drift lasts, rather than in
/// a line printed over the child's input box (PendingNotice.swift explains the split). The badge
/// carries the `/model <from>` hint the announcement used to, and carries it for the whole episode
/// instead of once, which is also what the five-minute nudge was for.
///
/// Fail-open by construction: every branch writes best-effort state, so a drift episode can never
/// block a handoff, a reload, or an exit.
func observeDrift(_ drift: inout DriftMonitor, watcher: inout TranscriptWatcher,
                  primary: String?, pid: String, log: URL = handoffLog) {
    switch drift.tick(flag: watcher.lastFlag, actualModel: watcher.lastModel, primary: primary) {
    case .started(let flag)?:
        logDrift(sessionID: watcher.file?.deletingPathExtension().lastPathComponent,
                 flag: flag, excerpt: watcher.driftTriggerExcerpt, log: log)
        writeDriftState(flag, pid: pid)
    case .cleared(let duration)?:
        logDriftCleared(sessionID: watcher.file?.deletingPathExtension().lastPathComponent,
                        duration: duration, log: log)
        clearDriftState(pid: pid)
    case nil:
        break
    }
}
