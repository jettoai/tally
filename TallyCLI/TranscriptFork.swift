import Foundation

// MARK: - Following a fork

// A running claude process can move the conversation to a NEW transcript without exiting: `/clear`
// (and a resume that forks) starts `<newID>.jsonl` while the old file stops growing. The pin below
// then watched a dead file, so `isQuiet` measured nothing, cap detection read nothing, and the next
// relaunch resumed the id from BEFORE the move - every turn written since was orphaned in a file
// nothing pointed at. That happened twice in one afternoon (2026-07-26, ~2000 turns lost), which is
// why the watcher follows the move instead of trusting the pin forever.
//
// A fork is told from a sibling session INSIDE the file, never by timestamps: each line carries both
// `"session_id"` (the id the writing process was launched with) and `"sessionId"` (the file it is
// writing now), and they differ exactly when the conversation has moved. A real orphaned line from
// that afternoon, trimmed to the fields that matter:
//
//   {"type":"assistant","timestamp":"2026-07-26T04:51:24.333Z",
//    "session_id":"3ee0aca7-ffac-4c79-b24b-3ab66a9cbe68",   <- the id the supervisor still resumed
//    "sessionId":"31705403-4fc5-43ea-9be3-de52034b08be"}    <- the file the turns were going to
//
// Checked against every transcript on this machine (207 files, 2026-07-26): 19 carry a foreign
// `session_id`, each naming exactly one earlier session in the same directory, and every sibling
// session stamps its own id or none. A sibling can therefore never be adopted.
//
// The marker names the id the writing process was LAUNCHED with, and that id is a per-process
// CONSTANT: one child that moves the conversation three times stamps all three new files with the
// same launch id. It is not a chain of parent ids. Proven 2026-07-29 by three sibling files in one
// directory, born 7/23, 13:16 and 14:34, every one of them carrying `session_id=2e61b02c`; the
// 14:34 file does not carry the id of the 13:16 file it followed.
//
// Joining on the BOUND file's id therefore only ever followed the first move. Once fork1 was
// adopted the watcher went looking for markers naming fork1, while claude kept stamping the launch
// id, so the second move was invisible for the rest of the child's life: every idle gate that goes
// through the bound file (transcript quiet, open turn, subagent) measured a file nothing was
// writing and so read quiet whatever the user was doing, and the next relaunch resumed it. On
// 2026-07-29 that cut a turn mid-flight during a self-update and orphaned about three hours of
// conversation in the file nothing pointed at.
//
// So the join key is `launchID`, fixed for the life of the watcher, while `resumeID` keeps moving
// with each adoption because it is what the next relaunch has to resume.
//
// MARK: - The third state: a candidate nothing can be said about yet
//
// A file is a fork or a sibling only ONCE IT HAS WRITTEN A TURN. `/clear` creates the new transcript
// immediately, but claude stamps `session_id` on the first real API turn and not before, so a
// conversation cleared and not yet typed into leaves a file holding `mode`,
// `file-history-snapshot`, `attachment`, the `/clear` user record, `system subtype=local_command`,
// `last-prompt` and `queue-operation` - no assistant event and no `session_id` anywhere (10 lines,
// 17 KB, read off the 2026-08-04 incident). There is nothing to adopt it on and nothing to rule it
// out on either, so the watcher stayed on the file the conversation had already left, every idle
// gate read that dead file as quiet, and the queued non-urgent relaunch resumed the id from before
// the clear: the conversation snapped back and the new file was orphaned along with the prompt just
// typed into it.
//
// So an unclassifiable candidate written MORE RECENTLY than the bound file holds: `isQuiet` answers
// false while one exists, which defers every non-urgent relaunch (follow, self-update, reload,
// rebalance, pin, degradation rescue, fallback profile all go through that one gate) and touches
// nothing else. The cap handoff deliberately does not consult it and must not: a session with no
// turn in it cannot have hit a cap, and the bound file is the right thing to resume there.
//
// "Carries no marker" is NOT the test, and this is the part that had to be measured: of the 367
// recent transcripts on this machine (2026-08-04), 49 hold real assistant turns and no `session_id`
// at all, so a missing marker alone would hold on every one of them forever. The test is that the
// file shows NEITHER an assistant event NOR any `session_id` - only true of a session before its
// first turn. That makes the ambiguity self-resolving: the first turn either stamps our launch id
// (adopted, `.fork`) or it does not (`.sibling`), and either way the hold ends.
//
// The cost, accepted knowingly: a brand-new session opened in this cwd and then left untouched
// defers non-urgent relaunches until somebody uses it. Deferral is already their default posture -
// each one waits for a quiet transcript, a quiet keyboard and a finished tool call as it is.
//
// The flag behind that hold is set by the fork scan, which is why the scan is NOT rate-limited. It
// used to skip a directory pass for 10s after each one, and that window was a hole straight through
// the hold: a `/clear` landing inside it left the flag false while the 5s bar (the pin switch, the
// degradation rescue, the fallback profile) was already satisfied, so the tick restarted on the id
// from before the clear and the conversation snapped back exactly as it had before the hold existed.
//
// Unthrottled, the answer every planner reads is current, and THAT is what makes their bookkeeping
// safe: a planner that decides on its own writes its state (the reload's served epoch, the
// fallback's one-shot flag, the rebalance's cross-supervisor cycle claim) only AFTER its own
// `isQuiet` said yes, so a live hold stops it before there is anything to undo. Held back at the
// execution point instead, it would have committed already and a stood-down tick would lose the
// work - a `tally reload` swallowed for the life of the session (2026-08-04). The follow adoption
// is the one that still needs catching, because folding onto a plan somebody else made asks no gate
// of its own; StandDown.swift gives that baseline back.
//
// The cost is one directory pass per ask, and the ask is per planner rather than per tick: up to
// eight on a tick where every gate runs. Measured here 2026-08-04 on the largest project directory
// on this machine (240 transcripts): 0.83 ms mean, 1.03 ms worst, so a fully-gated tick spends
// under 7 ms of its 2s. The pass itself never reads file CONTENTS (the `created >= since` filter
// runs first and leaves 0 to 2 candidates on a normal session), a candidate already proven is O(1)
// through `forkMarked` / `forkSibling`, and one still unresolved reads only bytes no scan has read
// before - usually none. The one gate kept is the 5s silence of the bound file, which is a semantic
// gate rather than a budget: a conversation still being written to has not moved anywhere.
//
// A constant key opens one failure mode the chained key could not have: once the newest fork is
// bound, the earlier and now dead fork still carries the same marker and would be adopted straight
// back, bouncing the watcher onto a file that stopped growing. Hence a candidate is adopted only
// when it was written MORE RECENTLY than the bound file - the live transcript is by definition the
// one still growing. The "born after this child launched" gate stays as well, and answers a
// different question: it excludes a PREVIOUS child's forks, which are older than this launch and
// carry a different launch id.

/// How long the bound transcript must have been silent before the fork check does more than one
/// stat. A live conversation appends every few seconds, so an active session never pays more.
let forkScanQuietSeconds: TimeInterval = 5

/// How much of one candidate a single scan reads before leaving the rest to the next one. The marker
/// sits on the candidate's first assistant event, which the SessionStart hook context pushes 56 to
/// 77 KB in (measured across six real forks here), so a megabyte is generous; transcripts are
/// append-only, so a scan that stops short resumes exactly where it stopped.
let forkScanBytes = 1 << 20

/// What one candidate transcript in this directory can be proven to be, so far.
enum ForkEvidence {
    /// Carries this child's launch id as its `session_id` while writing its own file: the
    /// conversation moved here.
    case fork
    /// Another conversation entirely. Proven by an assistant event (a turn this child never took)
    /// or by a `session_id` that is not ours, and never by the absence of a marker.
    case sibling
    /// Neither yet: no assistant event and no `session_id` anywhere in it. What a `/clear` leaves
    /// behind until its first real turn lands.
    case unresolved
}

// What the execution point does with this flag, and what a tick that stands down has to give back
// to the planners it is cancelling: StandDown.swift.

extension TranscriptWatcher {
    /// Whether the file this watcher is bound to was chosen by EVIDENCE, or merely guessed.
    ///
    /// A FIRST BINDING CAN BE WRONG, and `bindFile` says so itself: with no id to resume it takes the
    /// most recently written transcript in the directory, which "would otherwise pick the wrong file
    /// when the directory holds a second session (a sibling tab, an unrelated older conversation)".
    /// Two fresh sessions in one project directory, the other one mid-turn, and this watcher opens
    /// bound to somebody else's conversation. Nothing about that binding is a fact, and reasoning
    /// that takes it as one inherits the mistake (`adoptRequestedTranscript` states the one that did).
    ///
    /// DERIVED RATHER THAN STORED, from the field that already answers it. `resumeID` is what the
    /// next relaunch would resume, and it has exactly three writers, every one of which knew which
    /// conversation it meant: the launch that was told an id (`--resume`, bound directly above), the
    /// scan that proved where the conversation went, and a request that named it outright (both
    /// through `moveTo`). The heuristic is the one binding nobody vouched for, and it is precisely
    /// the one that writes `file` and leaves `resumeID` alone - so the two disagreeing IS the guess.
    ///
    /// A stored flag would be a second copy of that fact, and the failure mode of a second copy is a
    /// path that sets one and forgets the other. Here a future path that binds a file without saying
    /// which conversation it is reads as a GUESS, which is the safe direction: everything downstream
    /// of this only ever adds a refusal on the strength of it.
    var boundByEvidence: Bool {
        guard let file else { return false }
        return resumeID == file.deletingPathExtension().lastPathComponent
    }

    /// The witness this binding rests on, in the words of Rust's table (`terminal-host` identity.rs):
    /// the status line that reported this very file, or what moved the watcher onto it (`request`,
    /// `fork`), or the id the launch was told (`argv`), or `mtime`: the guess, a place to LOOK that
    /// vouches for nothing. A file time, however measured, never raises it.
    var evidenceKind: String {
        if vouchedAt != nil { return "statusline" }
        if let movedEvidence { return movedEvidence }
        return boundByEvidence ? "argv" : "mtime"
    }

    /// The conversation id this binding may be ACTED ON under, for one act (`carry`, `pin`, `publish`,
    /// `send`, `joinkey`), or nil when its evidence does not vouch for that act. `transcriptSessionID`
    /// stays the id to LOOK at (display, who-holds-it questions); anything that copies, resumes, pins,
    /// publishes or types asks here, and Rust's table answers.
    func sessionID(for act: String) -> String? {
        guard !identityHeld, let id = transcriptSessionID else { return nil }
        return terminalHostIdentityPermits(evidence: evidenceKind, act: act) ? id : nil
    }

    /// Whether the bound file says this child is past its startup: only a binding some witness
    /// vouched for. An observed guess may hold a window busy, never declare it located or skip the
    /// age bar (what `carryableSession` and the quiet gates ask).
    var hasOwnTranscript: Bool {
        sessionID(for: "carry") != nil
    }

    /// What this conversation was told about its account's weekly reset, once its file is vouched for.
    /// The observer writes the account's shared record and the hold and the typing act on it, so a line
    /// read in a file that may be a sibling's is not a reading about this window's account.
    var confirmedLimitReset: (outcome: LimitResetOutcome, at: Date)? {
        sessionID(for: "cap") != nil ? lastLimitReset : nil
    }

    /// Re-point at the transcript the conversation moved to, when it moved (see the fork notes at
    /// the top of this file). Everything the watcher does from then on - quiet, cap detection, the
    /// subagent directory, and above all the id the next relaunch resumes - follows the live file.
    mutating func followFork(force: Bool = false, now: Date = Date()) {
        guard let current = file else { return }
        let boundID = current.deletingPathExtension().lastPathComponent
        // Fresh URL on purpose: resourceValues are cached per URL instance, and a stale mtime here
        // would either hide the file the conversation just moved to or let a dead one back in.
        let boundModified = (try? URL(fileURLWithPath: current.path)
            .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if !force {
            // The common case costs one stat: a conversation still appending to the bound file has
            // not moved anywhere, so nothing below needs to run. The ONLY gate, deliberately: a
            // rate limit here used to skip the directory for 10s at a time, and every planner that
            // asked inside that window got a stale answer to the one question the hold above rests
            // on (see the note at the top of this file, and the 0.83 ms it costs instead).
            guard let modified = boundModified,
                  now.timeIntervalSince(modified) > forkScanQuietSeconds else { return }
        }
        // Only a file written more recently than the bound one can be where the conversation went:
        // the process writes to exactly one transcript, so everything it left behind stopped
        // growing. Without this the constant join key would adopt an already dead fork of this same
        // child straight back, because it carries the very same marker as the live one.
        let live = boundModified ?? .distantPast
        // NO LAUNCH KEY, NO CHAIN: the join key must come from a witness (the launch's own id or the
        // status line), never from a file guessed by its mtime, or a stranger's id becomes the key and
        // that stranger's own `/clear` reads as ours (`launchKey`).
        guard let marker = launchKey(boundTo: boundID) else {
            hasUnresolvedFork = false
            return
        }
        let scan = scanCandidates(marker: marker, excluding: boundID)
        // Recomputed on every scan rather than latched, so a candidate that resolves (either way)
        // releases the hold on the next pass without any bookkeeping of its own.
        // A candidate born before the child's own status line last named the bound file is not where
        // the conversation went. A `/clear` file is born after that report was written, so it stays
        // held until the status line rewrites the report.
        hasUnresolvedFork = scan.unresolved.contains { candidate in
            candidate.modified > live && vouchedAt.map { candidate.created >= $0 } ?? true
        }
        // AND NEVER A FILE ANOTHER LIVE SESSION HERE IS WRITING, the rule `bindFile` already follows.
        // The marker proves a fork only when the join key is ours, and two paths make it somebody
        // else's: a first binding guessed onto a sibling's file (the key latches the sibling's id,
        // so the sibling's own `/clear` reads as our fork), and two processes launched with the same
        // `--resume <id>` (both stamp that id into every file they move to).
        let forks = scan.forks.filter {
            $0.modified > live && !isForeign($0.url.deletingPathExtension().lastPathComponent)
        }
        guard let newest = forks.first else { return }
        // Two candidates written since the bound file mean the child moved twice, and the newest is
        // the live one - the process writes to one transcript, so the other stopped growing. Only a
        // tie leaves nothing to order them by, and guessing there is what lost the turns in the
        // first place: keep the pin and say so.
        if forks.count > 1, forks[1].modified >= newest.modified {
            if !forkAmbiguityWarned {
                // To the log, not the terminal: this is a scan result in the middle of a tick that
                // relaunches nothing, and the child is drawing (PendingNotice.swift's rule).
                appendHandoffLine(forkAmbiguityLine(boundID: boundID), to: auditLog)
                forkAmbiguityWarned = true
            }
            return
        }
        moveTo(newest.url, evidence: "fork")
    }

    /// Re-point at `url` and drop everything that was true only of the file being left.
    ///
    /// ONE RESET, SHARED BY THE TWO WAYS a live child's transcript can change under it: the scan
    /// above proving where the conversation went, and a request that names the file outright
    /// (RequestTranscript.swift). A second copy of this list would be a second answer to "what
    /// survives a move", and the half that got left behind would be the half nobody tested.
    /// `evidence` is the witness that moved the watcher (`fork`, `request`, `statusline`); nil is a RE-GUESS (a picker window whose mtime guess was a sibling's): the same
    /// reset, but `resumeID` is not written, so the new file is still only a place to look.
    mutating func moveTo(_ url: URL, evidence: String?) {
        // The join key belongs to the file being LEFT and is latched before `resumeID` moves: it
        // names the id this child was LAUNCHED with, which every file the conversation moves into
        // carries forever (the notes at the top of this file). Resolved after the move it would latch
        // the id just adopted, and the next move would be invisible for the rest of the child's life.
        // A no-op on the scan's path, which has already asked.
        if let current = file, evidenceKind != "mtime" {
            _ = launchKey(boundTo: current.deletingPathExtension().lastPathComponent)
        } else {
            // UNLESS THE ORIGIN WAS A GUESS, in which case this move REPLACES it rather than dating
            // from it. A key latched off `bindFile`'s mtime guess names whatever conversation won
            // that race, and with a stranger's id as the join key that stranger's own stamped turn
            // reads as OUR fork: the scan adopts it right back, and the session relaunches onto a
            // conversation nobody here has anything to do with (measured, not predicted - this
            // whole-tick case failed exactly that way before this branch existed).
            //
            // The sibling verdicts go with it, for the same reason and no other: `forkSibling` is
            // deliberately kept across an ordinary move because being a sibling is a fact about the
            // file and this child's CONSTANT launch id. The key is not constant across THIS move, so
            // every verdict reached with the old one is a verdict about a question nobody asked -
            // including, in the other direction, our own later `/clear` filed away as a stranger.
            launchID = nil
            forkSibling.removeAll()
        }
        file = url
        vouchedAt = nil
        if let evidence {
            resumeID = url.deletingPathExtension().lastPathComponent
            movedEvidence = evidence
        } else {
            movedEvidence = nil
        }
        // Cap detection restarts at the top of the new file (its events are all post-launch, and
        // the `since` guards in `sawCapHit` still filter anything replayed from before it).
        offset = 0
        // A READING BELONGS TO THE FILE IT WAS READ IN: what the account's weekly reset was said to be
        // in the file being left (a guess may have been a sibling's) is not this file's to hand on. The
        // new file is scanned from its top, so a sentence it really carries is read again.
        lastLimitReset = nil
        forkScanOffsets.removeAll()
        forkMarked.removeAll()
        // AND THE TURN MAP GOES WITH THE FILE. A uuid identifies an event inside ONE transcript, so
        // carrying the map across a move leaves every new event's parent pointing at nothing (the
        // fail-safe holds and the wait never ends) or, worse, at a collision. `lastModelCommandAt`
        // deliberately survives - a `/model` chosen before a `/clear` still applies to the
        // conversation that follows - and `modelConfirmation` is dropped with the map for the same
        // fail-safe reason: an answer proved by events in a file this conversation has left is not
        // proof about the one it is in now, and re-waiting costs a badge while re-using it risks
        // pinning a model nobody chose here.
        turnRoots = TurnRoots()
        modelConfirmation = nil
        pendingConfirmation = nil
        // The first events in the new file hang off parents this map has never seen, so they cannot
        // resolve - which is expected here and must not read as the format drift the canary watches
        // for (`anchorGraceAfterMove`, TranscriptWatcher.swift).
        anchorGraceAfterMove = true
        unanchoredServed = 0
        anchorLossReported = false
    }

    /// The join key, resolved once and then held: the id this child was launched with, or, on a
    /// fresh launch that resumed nothing, the id of the first file the watcher bound to. Resolving
    /// it here rather than at init keeps every construction path (with a resume id, with a file
    /// handed straight in, or neither) on the same value, and reads `resumeID` before any adoption
    /// can move it.
    ///
    /// Not private, because the request adoption has to latch it against the file it is leaving too
    /// (RequestTranscript.swift). Idempotent by construction, so asking twice on one move is free.
    mutating func launchKey(boundTo boundID: String) -> String? {
        if let launchID { return launchID }
        // Only a witness may start a chain: the id the launch was told, or the one the status line
        // reported. A file guessed by its mtime, or moved onto by a request or a fork (they vouch for
        // a conversation, not for which id THIS child was launched with), starts nothing.
        guard terminalHostIdentityPermits(evidence: evidenceKind, act: "joinkey") else { return nil }
        let key = resumeID ?? boundID
        launchID = key
        return key
    }

    /// The candidates in this directory, split by what they can be proven to be: the files carrying
    /// `marker` (newest first - what adoption chooses between) and the two dates of the files
    /// nothing can be said about yet, which is all the hold needs from them.
    ///
    /// One enumeration feeds both: born after this child launched (a transcript that predates the
    /// launch cannot be where it moved to, and cannot be a session this one has to wait for), and
    /// not the bound file, which is not somewhere to move to and, under a constant marker, can be
    /// one of the matches itself.
    mutating func scanCandidates(marker: String, excluding boundID: String)
        -> (forks: [(url: URL, modified: Date)], unresolved: [(modified: Date, created: Date)]) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]
        // NOTHING IS PREFETCHED HERE, and the two dates are asked for below instead, one survivor at
        // a time. A prefetch attaches a `_FileCache` to every URL the enumeration returns - 320 of
        // the 979 bytes an entry costs - and most of what it returns is thrown away on the next line:
        // a project directory is `<id>.jsonl` files mixed with one subdirectory per session (62 of
        // 169 here, 2026-08-19). Asking per survivor stats exactly the files that are judged, and
        // reads them at the moment they are judged rather than at the moment the directory was
        // listed, which is if anything the fresher answer.
        let files = (try? FileManager.default.contentsOfDirectory(
            at: projectDir, includingPropertiesForKeys: nil)) ?? []
        var found: [(url: URL, modified: Date)] = []
        var unresolved: [(modified: Date, created: Date)] = []
        for url in files where url.pathExtension == "jsonl" {
            let id = url.deletingPathExtension().lastPathComponent
            guard id != boundID,
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  let created = values.creationDate,
                  let modified = values.contentModificationDate,
                  created >= since.addingTimeInterval(-5) else { continue }
            switch forkEvidence(url, id: id, launchedWith: marker) {
            case .fork: found.append((url, modified))
            case .unresolved: unresolved.append((modified, created))
            case .sibling: continue
            }
        }
        return (found.sorted { $0.modified > $1.modified }, unresolved)
    }

    /// What `url` can be proven to be, reading only the bytes no earlier scan has read.
    ///
    /// The substrings are prefilters only; every decision is made on a top-level parse, so an id or
    /// an event type merely QUOTED inside a tool result or an attachment (this repo's own
    /// transcripts are full of both) proves nothing in either direction - it neither adopts a
    /// sibling nor releases a hold that a real turn has not yet released.
    mutating func forkEvidence(_ url: URL, id: String, launchedWith parent: String) -> ForkEvidence {
        if forkMarked.contains(id) { return .fork }
        if forkSibling.contains(id) { return .sibling }
        // A file that cannot be opened is called a sibling, not unresolved: unresolved holds every
        // non-urgent relaunch, and a permanently unreadable file would hold them forever.
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .sibling }
        defer { try? handle.close() }
        let start = forkScanOffsets[id] ?? 0
        handle.seek(toFileOffset: start)
        // Nothing new since the last scan: whatever this file was, it still is, and a file that has
        // been read to its end with no turn in it is exactly the case the hold exists for.
        guard let raw = try? handle.read(upToCount: forkScanBytes), !raw.isEmpty else {
            return .unresolved
        }
        // Stop at the last complete line: decoding may not split a multi-byte character (these
        // transcripts are full of CJK), and the next scan then resumes on a line boundary.
        let complete: Data
        if let newline = raw.lastIndex(of: 0x0A) {
            complete = raw[raw.startIndex...newline]
        } else if raw.count == forkScanBytes {
            forkScanOffsets[id] = start + UInt64(raw.count)   // one line past a whole block: step over it
            return .unresolved
        } else {
            return .unresolved   // the last line is still being written; read it whole next time
        }
        forkScanOffsets[id] = start + UInt64(complete.count)
        // Decoded line by line, never as one block. A candidate can OPEN with a single line larger
        // than a whole block (a big attachment, a tool result), and the step-over above then leaves
        // the offset inside a multi-byte character; the next block starts on a truncated scalar, and
        // decoding it whole fails - taking every complete line behind it down with it, permanently,
        // because the offset has already moved past them. That is a hold nothing can ever release:
        // the file's real turn sits in bytes the scan will not read again. A transcript is valid
        // UTF-8, so only the straddling fragment fails to decode; skip it and read the rest.
        for chunk in complete.split(separator: 0x0A) {
            let bytes = Data(chunk)
            guard let line = String(data: bytes, encoding: .utf8) else { continue }
            guard line.contains("\"session_id\"") || line.contains("\"type\":\"assistant\""),
                  let object = try? JSONSerialization.jsonObject(with: bytes)
                      as? [String: Any] else { continue }
            let launchedWith = object["session_id"] as? String
            if launchedWith == parent, object["sessionId"] as? String == id {
                forkMarked.insert(id)
                return .fork
            }
            // Anything else this line can carry was written by another conversation: a launch id
            // (somebody else's, or ours stamped into a file that is not this one) or a turn, which
            // cannot be ours before the conversation has moved here. Either ends the ambiguity.
            if launchedWith != nil || object["type"] as? String == "assistant" {
                forkSibling.insert(id)
                return .sibling
            }
        }
        return .unresolved
    }
}

/// The cap an `isApiErrorMessage` line reports, or nil when it is none or predates `since` (a resumed
/// conversation replays the cap that triggered the handoff). The one reading the scan acts on and
/// the one the gate in front of it asks, so the two cannot disagree about which line is a cap.
func capEvent(inLine text: Substring, since: Date) -> (at: Date?, scope: CapScope)? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let message = object["message"] as? [String: Any] else { return nil }
    let content = message["content"]
    let body = (content as? String)
        ?? ((content as? [[String: Any]])?.first?["text"] as? String) ?? ""
    guard body.hasPrefix("You've"), body.contains("limit") else { return nil }
    let when = (object["timestamp"] as? String).flatMap(parseISO)
    if let when, when < since { return nil }
    return (when, capScope(ofBody: body))
}

// Preserve the tuple API while checkpointing its named fields across an image change.
extension TranscriptWatcher {
    struct ResetReading: Codable {
        let outcome: LimitResetOutcome
        let at: Date
    }
    var lastLimitReset: (outcome: LimitResetOutcome, at: Date)? {
        get { storedResetReading.map { ($0.outcome, $0.at) } }
        set { storedResetReading = newValue.map { ResetReading(outcome: $0.outcome, at: $0.at) } }
    }
    struct ConfirmedModel: Codable {
        let model: String
        let at: Date
    }
    var modelConfirmation: (model: String, at: Date)? {
        get { storedConfirmedModel.map { ($0.model, $0.at) } }
        set { storedConfirmedModel = newValue.map { ConfirmedModel(model: $0.model, at: $0.at) } }
    }
    struct PendingModel: Codable {
        let model: String
        let at: Date
        let root: TurnRoot
    }
    var pendingConfirmation: (model: String, at: Date, root: TurnRoot)? {
        get { storedPendingModel.map { ($0.model, $0.at, $0.root) } }
        set { storedPendingModel = newValue.map { PendingModel(model: $0.model, at: $0.at, root: $0.root) } }
    }
}
