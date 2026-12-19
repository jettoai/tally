import Darwin
import Foundation

// The window's conversation as the supervisor learns it from the spawn's own SessionStart hook and the
// status line, arbitrated in Rust (terminal-host `claude_start`). Swift only gathers the facts it
// already has (the child's pid, the status line's sidecar as it is now, the plan it made) and applies
// the answer; WHICH conversation the window is in, whether it is in doubt and whether a plan may still
// be done are decided in Rust and nowhere here.
//
// A window that holds no channel (not Claude, or the channel could not be made) keeps the status
// line's own adoption (`adoptReportedTranscript`) exactly as before.

/// How many processes may stand between the hook's `tally` and Claude Code (a shell the hook command
/// runs under). Rust only counts descendants of THIS spawn's child, so a larger number lets no stranger in.
let claudeHookMaxBetween: UInt32 = 2

/// Which newest request a plan was made against, as a counter and never a time: a request that
/// replaced the one a plan was made for is a different number, whatever millisecond it carries.
struct IdentityTokens: Codable {
    private(set) var latest: UInt64 = 0
    private var last: [UInt64?] = []

    mutating func observe(_ epochs: [UInt64?]) -> UInt64 {
        if epochs != last {
            last = epochs
            latest += 1
        }
        return latest
    }
}

/// A request Rust voided is removed only while its slot still holds the very request Rust judged: one written
/// since has a different epoch and is judged on the next look (the same comparison `ManualMoveState.commit` makes).
func voidedRequestStands(_ voided: UInt64?, onFile: Int?) -> Bool {
    guard let voided, let onFile else { return false }
    return UInt64(exactly: onFile) == voided
}

extension SupervisorSession {
    /// Before a Claude child is spawned: opens this spawn's channel and returns the arguments it is
    /// started with. The originals come back (and nothing is added to `environment`) whenever the
    /// settings cannot be merged safely or the channel cannot be made, and the window then has only the
    /// evidence it had before. `launchArgs` itself is never touched, so a relaunch builds its spawn
    /// from the original intent and the hook is never added twice.
    func prepareClaudeSpawn(environment: inout [String: String]) -> [String] {
        closeLaunchIdentity()
        identityHeld = false
        identityBoundID = nil
        identityRevision = 0
        identityHoldLogged = nil
        guard provider.id == "claude", let home = account.launchHome,
              let exe = supervisorExecutable?.resolvingSymlinksInPath().path else { return launchArgs }
        let prepared = claudeLaunchPrepare(exe: exe, base: "/private/tmp", cwd: cwd, configHome: home,
                                           maxBetween: claudeHookMaxBetween, args: launchArgs)
        if let why = prepared.error ?? prepared.skipped {
            appendHandoffLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(supervisorPID) "
                + "identity=channel-off why=\(why)\n", to: handoffLog)
        }
        launchIdentity = prepared.identity
        for pair in prepared.env { environment[pair.name] = pair.value }
        return prepared.args
    }

    /// The child exists. A child whose kernel stamp cannot be read is attributed nothing, and the
    /// window falls back to the status line's own adoption.
    func attachClaudeIdentity() {
        guard let identity = launchIdentity else { return }
        #if DEBUG
        // Debug builds only: a test holds the supervisor here until the named file exists (20 s at most), so a
        // report can arrive before the child is known, which no amount of waiting arranges (ptycheck `hook-early-pid`).
        if let gate = ProcessInfo.processInfo.environment["TALLY_TEST_ATTACH_GATE"] {
            for _ in 0..<400 where !FileManager.default.fileExists(atPath: gate) { usleep(50_000) }
        }
        #endif
        if !identity.attach(childPid: UInt32(clamping: childPID)) {
            closeLaunchIdentity()
        }
    }

    /// Closes this spawn's channel (socket and published record) and forgets it.
    func closeLaunchIdentity() {
        launchIdentity?.close()
        launchIdentity = nil
    }

    /// The status line's sidecar as it is right now, when it is this child's own report.
    private func identityStatusline(_ watcher: TranscriptWatcher) -> FfiStatusline? {
        statuslineWritten = (try? transcriptIdentityFile(pid: supervisorPID)
            .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let child = processStamp(childPID), let report = readTranscriptIdentity(pid: supervisorPID),
              report.claudeCode == child,
              let url = reportedTranscriptURL(report, watcher: watcher) else { return nil }
        return FfiStatusline(id: report.id, path: url.path)
    }

    /// Steps 1 to 4 of the tick: take what arrived, look at the files again, and bind the watcher to
    /// the answer or mask the old identity. Also notes what this tick's plans are made against.
    func arbitrateIdentity(_ watcher: inout TranscriptWatcher) {
        guard let identity = launchIdentity else {
            _ = adoptReportedTranscript(watcher: &watcher, sessionKey: supervisorPID, child: processStamp(childPID))
            return
        }
        applyIdentity(identity.poll(statuslineNow: identityStatusline(watcher)), identity, &watcher)
        identityPlanned = (identityBoundID, identityRevision, observeRequests(identity))
    }

    /// The newest request's token, handed to Rust with the look together with the epoch each slot holds: Rust
    /// knows which conversation a request was asked in (`claude_start::intent::Asked`).
    private func observeRequests(_ identity: FfiLaunchIdentity) -> UInt64 {
        let (token, epochs) = lookAtRequests()
        identity.noteRequest(switchEpoch: epochs[0], modelEpoch: epochs[1])
        return token
    }

    /// The requests on file now and the token they make. A look that also reads the reports (`recheck`) hands the
    /// epochs to Rust itself, which notes them AFTER taking the reports in: a request written since the last look
    /// is about the conversation the window is in once what arrived is counted, never the one it was leaving.
    private func lookAtRequests() -> (token: UInt64, epochs: [UInt64?]) {
        let epochs = requestEpochs()
        return (identityTokens.observe(epochs), epochs)
    }

    /// The execution station is about to open an empty window in place of this one (`tally session clear` moving
    /// it): Rust says which requests were asked in the window that ends, and they go with it. Looked at first, so
    /// what arrived since this tick's look is named too.
    func identityLeaving() {
        guard let identity = launchIdentity else { return }
        _ = observeRequests(identity)
        applyVoided(identity.leaveConversation())
    }

    /// The window is bound to another conversation than the last one: Rust says what that took away (the requests
    /// asked in the old one, the wall seen there; plan 6.1) and this side removes what it keeps.
    private func applyVoided(_ voided: FfiVoided) {
        var gone: [String] = []
        if voided.cap, pendingCap != nil { pendingCap = nil; gone.append("cap") }
        if voidedRequestStands(voided.switchEpoch, onFile: readSwitchRequest(sessionKey: supervisorPID)?.epoch) {
            clearSwitchRequest(sessionKey: supervisorPID)
            gone.append("switch")
        }
        if voidedRequestStands(voided.modelEpoch, onFile: readModelRequest(sessionKey: supervisorPID)?.epoch) {
            clearModelRequest(sessionKey: supervisorPID)
            gone.append("model")
        }
        if !gone.isEmpty {
            appendHandoffLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(supervisorPID) "
                + "identity=void intents=\(gone.joined(separator: ",")) cwd=\(cwd)\n", to: handoffLog)
        }
    }

    private func requestEpochs() -> [UInt64?] {
        [readSwitchRequest(sessionKey: supervisorPID).map { UInt64($0.epoch) },
         readModelRequest(sessionKey: supervisorPID).map { UInt64($0.epoch) }]
    }

    private func applyIdentity(_ adoption: FfiAdoption, _ identity: FfiLaunchIdentity, _ watcher: inout TranscriptWatcher) {
        switch adoption {
        case .noChange:
            watcher.identityHeld = false
        case .hold(let reason, let revision):
            // The old conversation is masked for every act until a witness names one again.
            watcher.identityHeld = true
            if identityRevision != revision || identityHoldLogged != reason {
                identityHoldLogged = reason
                // `sync` returns without tokens, so it cannot be trusted to take the old id away.
                sessionContext.conversationEnded(pid: supervisorPID)
                appendHandoffLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(supervisorPID) "
                    + "identity=hold reason=\(reason) revision=\(revision) cwd=\(cwd)\n", to: handoffLog)
                _ = identity.publish(dir: supervisorStateDir.path)
            }
            identityBoundID = nil
            identityRevision = revision
        case .bind(let id, let path, let evidence, let revision):
            watcher.identityHeld = false
            identityHoldLogged = nil
            applyVoided(identity.takeVoided())
            // A status line report is dated by the sidecar's own write, any other witness by now.
            _ = bindReportedTranscript(&watcher, id: id, url: URL(fileURLWithPath: path),
                                       written: evidence == "statusline" ? statuslineWritten ?? Date() : Date(),
                                       evidence: evidence, sessionKey: supervisorPID)
            identityBoundID = id
            identityRevision = revision
            appendHandoffLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(supervisorPID) "
                + "identity=bind evidence=\(evidence) session=\(id.prefix(8)) revision=\(revision) cwd=\(cwd)\n",
                              to: handoffLog)
            _ = identity.publish(dir: supervisorStateDir.path)
        }
        identityHeld = watcher.identityHeld
    }

    /// Steps 7 and 9 of the tick: look again right before the child would be stopped (and again before
    /// the pin is written), and say whether the plan made earlier may still be done. Only `replan` and
    /// `cancel` end a plan here: a `wait` is the `blocked` fact `resumeDecision` already reads, and
    /// "nothing bound yet" is not a wait (the evidence the window had before this channel still counts).
    func identityMayProceed(_ plan: RelaunchPlan, _ watcher: inout TranscriptWatcher, final: Bool = false) -> Bool {
        guard let identity = launchIdentity, let planned = identityPlanned else { return true }
        // A plan that opens an empty window carries no conversation, so Rust asks nothing of the window's
        // identity for it (`Kind::Fresh`); this still looks again, so a binding made meanwhile is applied.
        if plan.fresh {
            let (_, epochs) = lookAtRequests()
            let answer = identity.recheck(statuslineNow: identityStatusline(watcher),
                                          planned: FfiIntent(kind: "fresh", id: "", revision: 0, token: 0),
                                          latestToken: 0, capActive: false,
                                          switchEpoch: epochs[0], modelEpoch: epochs[1])
            applyIdentity(answer.adoption, identity, &watcher)
            return answer.verdict == .apply
        }
        guard let id = planned.id else {
            // Planned while nothing was bound (or the window was held): a binding since is news the
            // plan did not see. A hold that stands is `blocked`, which `resumeDecision` answers.
            let adoption = identity.poll(statuslineNow: identityStatusline(watcher))
            applyIdentity(adoption, identity, &watcher)
            if case .bind = adoption { return false }
            return !(final && identity.blocked())
        }
        let intent = FfiIntent(kind: plan.reason == "cap" ? "cap" : "request", id: id, revision: planned.revision,
                               token: planned.token)
        let (latest, epochs) = lookAtRequests()
        let answer = identity.recheck(statuslineNow: identityStatusline(watcher), planned: intent, latestToken: latest,
                                      capActive: pendingCap != nil, switchEpoch: epochs[0], modelEpoch: epochs[1])
        applyIdentity(answer.adoption, identity, &watcher)
        switch answer.verdict {
        // A wait is `blocked`, which `resumeDecision` answers at the first look; at the last one nothing
        // follows it, so a window still in doubt ends the plan here. "Nothing bound yet" is no doubt.
        case .wait: return !(final && identity.blocked())
        case .apply: return true
        case .replan, .cancel: return false
        }
    }

    /// The window is in a conversation nobody has confirmed (`FfiResumeFacts.identityBlocked`).
    var identityBlocked: Bool { launchIdentity?.blocked() ?? false }
}
