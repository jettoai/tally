import Darwin
import Foundation

extension SupervisorSession {
    // Terminate the child and set up the relaunch on `target` - shared by cap-hit handoffs
    // and live UI pin switches. Continues the SAME conversation when one exists; a session
    // with no transcript yet just starts fresh on the target (any --continue/--resume flags
    // are stripped so it can't pull up an unrelated old conversation there).
    // `countingFuse` records against the per-supervisor fuse: true for AUTOMATIC recoveries
    // (cap handoff, degradation rescue), false for deliberate or same-account relaunches (pin
    // switch, follow adoption, fallback profile) - a Settings change must not eat the budget a
    // real cap hit may need minutes later. `reason` is the audit-log tag only.
    func performHandoff(to target: Snapshot.Account, reason: String, countingFuse: Bool = true,
                        fresh: Bool = false) {
        let fromLabel = account.label
        // Read before `account` moves: a same-account relaunch (fallback profile, reload) keeps
        // a `--continue` the watcher cannot yet turn into a session id; a real move drops it.
        let sameAccount = target.id == account.id
        // TERM, two seconds, KILL - the child AND whatever the turn it was inside had started.
        // A bare TERM to `claude` reaches neither a fork-style launcher in front of it nor the
        // builds and dev servers behind it, and both of those go on running on the account this
        // session is leaving (HandoffKill.swift carries the measurement and the shape).
        // THE JOBS THAT TURN DETACHED, only when the account really moves, and the distinction
        // is the point rather than the flag: an attached process is part of the turn being
        // ended, while one the turn detached was detached so that it would outlive the turn. A
        // same-account relaunch leaves no account, so nothing about it asks for those to stop -
        // and it is most of what comes through here (the app's own self-update is 818 of the
        // 1289 handoffs on this machine, with reload, model fallback, safeguard and
        // cap-fallback behind it).
        endChildTree(&child, sweepDetached: !sameAccount)
        clearDriftState(pid: supervisorPID)   // a new child gets a fresh drift monitor

        // Forced, because the id this resumes must be the file the conversation is actually in:
        // a child that moved (a `/clear`, a resume that forked) leaves the pinned file dead, and
        // resuming that one orphans every turn written since (twice in one afternoon,
        // 2026-07-26; the rule lives in TranscriptWatcher.swift).
        watcher.locateFile(forceForkCheck: true)
        let sessionFile = watcher.file
        // A FRESH RELAUNCH CARRIES NOTHING, which is the one thing `tally session clear` needs
        // of this path: the request it answers asked for an empty window, so resuming the
        // conversation on the target would move the context it was told to drop (and copying it
        // there would leave the whole transcript in another account's projects directory for
        // nothing). The id is still LOGGED below - which conversation ended here is what that
        // line is for - and only the resume and the copy are dropped.
        // AND WHETHER THAT FILE IS STILL SOMEBODY ELSE'S, asked here because this is the first
        // point at which the id being resumed is the one the conversation is really in: the
        // locate above has just followed a fork. A conversation another session in this
        // directory is writing is left with the head that has it, and this one starts a fresh
        // window on the target rather than a second writer on it (HandoffResume.swift).
        // This supervisor's own publish is excluded, or it would refuse every resume there is;
        // its own CHILD is not a witness here and does not need to be, the kill above having
        // already taken that process and its tree down.
        let conversation = sessionFile?.deletingPathExtension().lastPathComponent
        let holders = conversationHolders(in: cwd, excluding: supervisorPID)
        secondHead = resumeForksConversation(conversation, liveElsewhere: Set(holders.keys))
        if secondHead, let conversation {
            let holder = holders[conversation]
            noteSecondHead(conversation: conversation, target: target.label,
                           pid: supervisorPID, cwd: cwd, log: handoffLog, holder: holder)
            manualMoves.noteFreshStart(
                secondHeadFreshBadge(conversation: conversation, holder: holder,
                                     target: target.label), at: Date())
        }
        // AND ONLY A BINDING SOMETHING VOUCHED FOR. A file chosen by its mtime is a candidate, not a
        // conversation: carried, it is copied into the target's tree, resumed and pinned, and a
        // sibling's file won that guess more than once (jettoai/tally#30). Without a witness the
        // move is held before the child is touched (c11, `resumeDecision`, StandDown.swift); what reaches
        // here without an id is a bare picker reopened or a same-account flag resume.
        let carrying = fresh || watcher.sessionID(for: "carry") == nil ? nil : sessionFile
        crossAccountMove = (sameAccount ? nil : carrying).map {
            OwnerDialogMove(conversation: $0.deletingPathExtension().lastPathComponent,
                            from: fromLabel, to: target.label, fromHome: account.launchHome,
                            toHome: target.launchHome)
        }
        crossAccountFromID = crossAccountMove == nil ? nil : account.id
        if reason == "switch", !secondHead, let id = carrying?.deletingPathExtension().lastPathComponent {
            warn(switchResumedNotice(conversation: id, target: target.label))
        }
        if let carrying {
            shareTranscript(carrying, toHome: target.launchHome!, slug: slug)
        }

        // A hard cap is allowed past a session pin, and so is a preventive move off an account
        // with nothing left (DroughtWatch.swift): either way the move ends the pin. Said here,
        // after the child is gone, because the terminal is only ours between a tear-down and
        // the next spawn (PendingNotice.swift), and recorded here so a stood-down relaunch
        // never clears a pin it did not act on.
        // The conversation that ended here as far as anything vouched for it: a pin is cleared and
        // the audit line is filed under that id only, never under an mtime guess (`conversation`
        // above stays the id to LOOK at, for the holder checks).
        let ended = watcher.sessionID(for: "pin") == nil ? nil : conversation
        let pinCleared = manualMoves.pinCleared(by: reason)
        if pinCleared {
            warn(sessionPinClearedNotice(reason: reason))
            clearConversationPin(provider: provider.id, cwd: cwd, conversation: ended)
        }
        // `conversation`, which is that same id already derived above: the AUDIT line names
        // what ended here whether or not it was carried, which is what makes it different from
        // the `carrying` the relaunch below resumes.
        logHandoff(sessionID: ended,
                   from: fromLabel, to: target.label,
                   reason: handoffReason(reason, pinCleared: pinCleared),
                   pid: supervisorPID, cwd: cwd)
        pendingRelaunchFacts = RelaunchFacts(
            reason: handoffReason(reason, pinCleared: pinCleared),
            freshReason: relaunchFreshReason(fresh: fresh, secondHead: secondHead, carrying: carrying != nil))
        if countingFuse { fuse.record() }
        account = target
        launchArgs = relaunchArgs(
            launchArgs,
            sessionID: carrying?.deletingPathExtension().lastPathComponent,
            // `!secondHead` beside `!fresh`, and it has to be there: a same-account relaunch
            // re-adds the `--continue` it was launched with, which on the account this session
            // is already on names the very conversation the guard above declined to resume.
            sameAccount: sameAccount && !fresh && !secondHead,
            // A second head gets a fork of the conversation: the history without a second
            // writer on the holder's file (`tally session clear` still gets an empty window).
            fork: secondHead && !fresh,
            // A picker nobody chose from reopens as a picker; only an empty window drops it.
            fresh: fresh)
        handoff = true
    }
}
