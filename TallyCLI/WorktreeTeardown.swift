import Darwin
import Foundation

// `tally worktree remove [name]` - the teardown counterpart of `tally claude -w`. The main-repo
// session runs it AFTER merging the worktree branch: it kills leftover agent processes rooted in
// the worktree and removes the worktree and its branch. The transcripts it wrote are KEPT unless
// `--purge-transcripts` asks for them to go.
//
// Ordering is the safety design (mirrors docs/specs/current/worktree-teardown.md): merged-check ->
// local-changes check -> busy gate -> kill processes -> local-changes check again -> git cleanup ->
// transcript cleanup. Every step that finds its
// target already gone prints a note and continues, so a rerun is safe. All output goes to stderr
// (via `warn`) or /dev/tty (the menu); stdout carries nothing because this command execs nothing.
//
// Shared helpers come from GitRepoRoot.swift (`runGit`, `realpathString`), Worktree.swift
// (`parseWorktreePorcelain`, `buildMenuRows`, `WorktreeEntry`), WorktreeTree.swift
// (`resolveWorktreeListing`, `linkedWorktrees`, plus the `tally worktree` dispatch that reaches
// this file), WorktreeProcessScan.swift (the libproc walk this file's pure decisions run over) and
// Snapshot.swift (`warn`). The note it leaves for the app is WorktreeOrigins.swift, which both
// targets compile.

// MARK: - Process model

/// One live process seen by libproc, reduced to the fields the kill decision needs.
struct ProcInfo {
    let pid: pid_t
    /// Its parent, when libproc would say. 0 stands for unknown, which is what a hand-built
    /// ProcInfo in a test carries: the kill order then falls back to matching on the name.
    let ppid: pid_t
    let name: String
    let cwd: String
    /// Its controlling terminal (`/dev/ttysNNN`), nil when it has none (a daemon), or when the
    /// process belongs to another user and libproc refuses to say. Carried so teardown can hand
    /// the tab back in a usable state after killing a full-screen TUI that never got to clean up.
    let tty: String?

    init(pid: pid_t, ppid: pid_t = 0, name: String, cwd: String, tty: String? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.name = name
        self.cwd = cwd
        self.tty = tty
    }
}

/// The worktree we resolved to tear down. `recordedPath` is the exact string git stored (fed back
/// to `git worktree remove`); `realPath` is the fully-resolved path used for cwd matching and the
/// transcript slug (both must resolve /tmp -> /private/tmp to line up with what Claude Code wrote).
struct RemovalTarget {
    let mainRepo: String
    let recordedPath: String
    let realPath: String
    let branch: String
}

// MARK: - Pure decisions (unit-tested without root or real processes)

/// The processes a scan hands to the killer, and the same selection the list report counts as live
/// agents (agent binary, cwd in or under the worktree; worktree_guard.rs::removal_processes).
/// Shared by every caller so an injected scan can exercise it: the selection was never the
/// failure, the scan feeding it was (see `defaultListProcesses`).
func worktreeProcessesToKill(_ processes: [ProcInfo], worktreePath: String) -> [ProcInfo] {
    gitWorktreeProcesses(procsScanned: processes.map { FfiWorktreeProc(name: $0.name, cwd: $0.cwd) },
                         worktree: worktreePath).map { processes[Int($0)] }
}

// The busy gate itself is worktree_guard.rs::activity_gate, fed by WorktreeActivity.swift with the
// activity signal it reads: the merged check alone does not protect a running session, because a
// session that stopped at a clean intermediate commit (which the worktree protocol encourages)
// leaves a branch the main repo happily merges. Only --force waives the gate; the transcript flags
// never do, in either direction: they decide what happens to a conversation, not to a process.

/// The transcript-directory slug for a worktree, from the already-resolved path: the same rule as
/// `projectSlug` applied to that realpath, but a pure string op so it works even after the worktree
/// directory has been removed.
func worktreeTranscriptSlug(forResolvedPath path: String) -> String {
    claudeProjectDirName(path)
}

/// Guard before deleting a transcript directory: the target must sit strictly under this account
/// home's `<home>/projects/` (where `home` is a config home such as ~/.claude or ~/.claude2) and not
/// be that directory itself. Combined with a non-empty slug (a resolved path with no remaining
/// slashes cannot escape the prefix), this refuses any path outside the transcript tree.
func transcriptGuardPasses(target: String, home: String) -> Bool {
    let prefix = "\(home)/projects/"
    return target.hasPrefix(prefix) && target != prefix
}

// MARK: - Resolve the worktree to remove

/// Resolve `name` to an existing branch-backed worktree, or run the arrow-key menu when bare. Every
/// failure path exits (this is fail-closed: an ambiguous target is worse than none). The interactive
/// menu reuses WorktreeMenu.swift; its trailing "new worktree" line is a no-op here (selecting it
/// cancels with a hint) rather than invasively reshaping the shared renderer.
func resolveWorktreeForRemoval(name providedName: String?) -> RemovalTarget {
    guard let (mainRepo, entries) = resolveWorktreeListing() else {
        warn("not inside a git repository")
        exit(1)
    }
    let name = providedName ?? pickWorktreeToRemove(removableWorktrees(entries))

    // Which worktree that is, and the refusal of the main checkout (by position, not by path), is
    // the Rust core's call (worktree_actions.rs::remove_target).
    let picked = gitWorktreeRemoveTarget(entries: ffiEntries(entries), branch: name)
    switch picked.kind {
    case "":
        return RemovalTarget(mainRepo: mainRepo, recordedPath: picked.path,
                             realPath: realpathString(picked.path), branch: name)
    case "main_checkout":
        warn("branch \(name) is the main checkout, not a worktree")
    default:
        let available = picked.available.joined(separator: ", ")
        warn("no worktree for branch \(name)" + (available.isEmpty ? "" : " - available: \(available)"))
    }
    exit(1)
}

/// Bare `tally worktree remove`: present the same menu as launch, minus the create affordance.
private func pickWorktreeToRemove(_ others: [WorktreeEntry]) -> String {
    if others.isEmpty {
        warn("no worktrees to remove")
        exit(1)
    }
    guard let selection = selectWorktree(rows: buildMenuRows(others)) else {
        warn("pass a name: tally worktree remove <name>")
        exit(1)
    }
    switch selection {
    case .existing(let index): return others[index].branch!
    case .newWorktree:
        warn("nothing to create here; pass a name to tally claude -w")
        exit(1)
    case .cancelled:
        exit(1)
    }
}

// MARK: - Orchestration

/// Run the full teardown for a resolved target. Returns a process exit code (0 success, 1 refusal).
/// Three seams exist for tests only, all defaulting to the production behaviour: `listProcesses` so
/// the git path runs with no real killing, `transcriptHomes` so the transcript sweep can be pointed
/// at a temp tree instead of the account homes (a test must never write into, let alone delete
/// from, the user's real ~/.claude/projects, and a read-only home would fail it anyway), and
/// `originsFile` for the same reason on the other file this writes.
func performWorktreeRemove(name: String?, force: Bool, purgeTranscripts: Bool,
                          transcriptHomes: [String]? = nil,
                          originsFile: URL = WorktreeOrigins.fileURL(),
                          listProcesses: (String) -> [ProcInfo] = defaultListProcesses) -> Int32 {
    let target = resolveWorktreeForRemoval(name: name)
    let slug = worktreeTranscriptSlug(forResolvedPath: target.realPath)

    // Steps 0 to 2b are the Rust core's call (worktree_guard.rs::next_removal_step): caller cwd,
    // merged check, local changes, process selection, busy gate, stop, then Git asked again. Each
    // answer names the next fact it needs; this loop reads that fact, prints, signals, and asks
    // again. Nothing is stopped until Rust says so, and Git is read again after the agents are gone.
    var request = FfiRemovalRequest(
        removeCode: 0, removeErr: "", retried: false,
        mainRepo: target.mainRepo, recordedPath: target.recordedPath, realPath: target.realPath,
        branch: target.branch, force: force, stage: "gate",
        callerCwd: realpathString(FileManager.default.currentDirectoryPath), procs: [], transcripts: [])
    var scanned: [ProcInfo] = []
    var homes: [String] = []
    var killed = 0
    stepping: while true {
        let step = gitWorktreeNextStep(r: request)
        let tail = step.stopped ? "The agents were already stopped; nothing else was removed."
                                : "No agents were stopped."
        switch step.kind {
        case "refuse_cwd":
            warn("refusing: the current directory is inside worktree \(target.branch); "
                + "run this from the main repo")
            return 1
        case "refuse_unmerged":
            let plural = step.detail == "1" ? "" : "s"
            warn("branch \(target.branch) is not merged into HEAD (\(step.detail) commit\(plural) ahead) - "
                + "merge first or pass --force")
            return 1
        case "refuse_dirty":
            warn("Worktree \(target.branch) has local changes. \(tail)\n"
                + step.files.map { "  \($0)" }.joined(separator: "\n") + "\n"
                + "Commit or move these files, or pass --force to discard them.")
            return 1
        case "refuse_unvouched":
            warn("cannot remove worktree \(target.branch): \(step.detail). \(tail)")
            return 1
        case "need_procs":
            if !step.files.isEmpty {
                warn("discarding \(step.files.count) changed file\(step.files.count == 1 ? "" : "s") "
                    + "in worktree \(target.branch):\n" + step.files.map { "  \($0)" }.joined(separator: "\n"))
            }
            homes = transcriptHomes ?? sharedMemoryHomes(loadSnapshot().0)
            scanned = listProcesses(target.realPath)
            request.procs = scanned.map { FfiWorktreeProc(name: $0.name, cwd: $0.cwd) }
            request.stage = "procs"
        case "need_activity":
            request.transcripts = worktreeActivityObservations(slug: slug, homes: homes)
            request.stage = "activity"
        case "refuse_busy", "refuse_unknown":
            warn(worktreeRemovalRefusal(branch: target.branch, liveAgents: Int(step.count),
                                        activity: step.kind == "refuse_busy" ? .busy : .unknown))
            return 1
        case "stop":
            if step.idleNote {
                warn(worktreeIdleNote(branch: target.branch, liveAgents: step.doomed.count,
                                      purgeTranscripts: purgeTranscripts))
            }
            // The rescan is the same selection over a fresh scan: a supervisor that got a relaunch in
            // before it died leaves a process no earlier list can name (see WorktreeKill.swift).
            killed = killWorktreeProcesses(step.doomed.map { scanned[Int($0)] }, mainRepo: target.mainRepo,
                                           rescan: {
                worktreeProcessesToKill(listProcesses(target.realPath), worktreePath: target.realPath)
            })
            request.stage = "stopped"
        case "remove":
            break stepping
        default:   // a step this loop does not know is a refusal, never a go-ahead
            warn("cannot remove worktree \(target.branch): "
                + (step.detail.isEmpty ? "unexpected step \(step.kind)" : step.detail) + ". \(tail)")
            return 1
        }
    }
    // (Where this worktree came from is written down at the END of the teardown, once the directory
    // is actually gone: step 4b. Nothing here depends on the `.git` file still being readable - the
    // paths and the repository were resolved when the target was, before anything was touched.)

    // 3. git cleanup: remove the worktree, then delete its branch. Idempotent: an already-gone
    // target just notes and continues. What Git's answers mean (retry after an empty-directory
    // rmdir, still registered, branch gone or kept) is the Rust core's call.
    var removed = worktreeRemoveGit(mainRepo: target.mainRepo, path: target.recordedPath, force: force)
    request.stage = "removed"
    request.removeCode = removed.code
    request.removeErr = removed.err
    var done = gitWorktreeNextStep(r: request)
    if done.kind == "retry_after_rmdir" {
        if rmdir(target.realPath) == 0 {
            removed = worktreeRemoveGit(mainRepo: target.mainRepo, path: target.recordedPath, force: force)
        }
        request.retried = true
        request.removeCode = removed.code
        request.removeErr = removed.err
        done = gitWorktreeNextStep(r: request)
    }
    guard done.kind == "done" else {   // remove_failed, or any refusal Rust answers instead
        warn(done.detail.isEmpty ? "unexpected step \(done.kind)" : done.detail)
        return 1
    }
    if done.alreadyGone { warn("worktree already removed") }
    if done.dirKept {
        warn("worktree directory kept (git no longer lists it, but it is not empty): \(target.realPath)")
    }
    switch done.branch {
    case "kept": warn(done.detail)
    case "already_gone": warn("branch \(target.branch) already deleted")
    default: break
    }
    let branchDeleted = done.branch != "kept"

    // 4. Transcript cleanup, which happens only when it was asked for. Keeping them is the default
    // because the app credits a worktree's usage to the repository it was cut from (the Tokens page
    // ranks one row per project, not one per parallel line), so those transcripts are part of the
    // main project's own recorded history: deleting them on the way out of a finished worktree
    // silently rewrites the numbers the user reads for the repository. `--purge-transcripts` is the
    // way to say the conversation is not worth keeping.
    var transcriptsRemoved = false
    if purgeTranscripts {
        transcriptsRemoved = removeTranscriptDirs(slug: slug, owner: target.realPath, homes: homes)
    } else {
        warn("transcripts kept")
    }

    // 4b. Write down where this worktree came from, now that it is gone. Keeping the transcripts is
    // only half of keeping the history: the app rebuilds attribution from the filesystem on every
    // full rescan (a cache version bump forces one), and by then this directory is gone, so the
    // sessions that ran here would pool into Other and the repository's own recorded history would
    // shrink anyway - the very thing keeping them was for.
    //
    // `--purge-transcripts` writes the same record with `purged`, a tombstone rather than an
    // attribution: it leaves nothing to credit, and this worktree was very likely written down when
    // it was OPENED (`tally claude -w`, or the app's scan folding it) rather than only here. That
    // earlier note has to stop crediting a path whose transcripts are gone. A record rather than a
    // deletion, because a deletion cannot defend itself against a writer that is still in flight.
    //
    // LAST, not before the removal, and that ordering is the whole of its defence. Records are
    // ordered by when their writer looked, so this one only outranks a live note if the note was
    // written by someone who looked earlier - and a teardown takes seconds (killing agents, waiting
    // for them to go, git). Stamped up front, that whole span is a window in which a scan or a
    // `tally claude -w` can look at a directory that is still on disk, observe it LATER than the
    // stamp, and legitimately overwrite the removal (on a purge: clear the tombstone and bring the
    // dead path back). Stamped here, the window is closed by construction: anyone who could see the
    // directory looked before this instant, and after it there is nothing left to see. An earlier
    // exit (a refused gate, a git removal that failed) writes nothing at all, which is right -
    // the worktree is still there.
    let stamp = WorktreeOrigins.timestamp()
    WorktreeOrigins.record(WorktreeOrigin(
        worktree: target.recordedPath,
        resolved: target.realPath == target.recordedPath ? nil : target.realPath,
        repository: target.mainRepo,
        removedAt: stamp,
        purged: purgeTranscripts ? true : nil,
        observedAt: stamp), in: originsFile)

    warn("worktree \(target.branch) removed (killed \(killed), "
        + "branch \(branchDeleted ? "deleted" : "kept"), "
        + "transcripts \(transcriptsRemoved ? "removed" : "kept"))")
    return 0
}

/// Delete `<home>/projects/<slug>` in each account home. The launch side (`ensureSharedMemory`)
/// seeds this dir in every home `sharedMemoryHomes` returns (default ~/.claude plus each account's
/// launch home), so teardown must sweep the same set or leave orphan dirs and dangling memory
/// symlinks behind in secondary homes. Homes that resolve to one physical projects tree (e.g.
/// ~/.claude2/projects symlinked to ~/.claude/projects) are acted on once; a home whose dir is
/// already gone (removed via a shared tree, or never created) prints a note and continues. Each
/// removal is guarded so nothing outside that home's transcript tree is ever touched, and the memory
/// symlink inside the dir is never followed (removeItem unlinks the link, leaving the project's
/// memory intact). Claude Code's folder name is lossy, so only a folder that is wholly `owner`'s (the
/// worktree's resolved path) goes (`transcriptFolderIsPurgeable`); any other is kept whole.
/// Returns whether at least one directory was removed.
func removeTranscriptDirs(slug: String, owner: String, homes: [String]) -> Bool {
    guard !slug.isEmpty else {
        warn("transcripts kept (empty slug)")
        return false
    }
    var removedAny = false
    var seenTrees = Set<String>()
    for home in homes {
        guard seenTrees.insert(realpathString("\(home)/projects")).inserted else { continue }
        let target = "\(home)/projects/\(slug)"
        guard transcriptGuardPasses(target: target, home: home) else {
            warn("transcripts kept (path guard): \(target)")
            continue
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue else {
            warn("transcripts already gone: \(target)")
            continue
        }
        guard transcriptFolderIsPurgeable(target, owner: owner) else {
            warn("transcripts kept (another directory's, a memory folder, or unreadable): \(target)")
            continue
        }
        do {
            try FileManager.default.removeItem(atPath: target)
            warn("transcripts removed: \(target)")
            removedAny = true
        } catch {
            warn("could not remove transcripts (\(target)): \(error.localizedDescription)")
        }
    }
    return removedAny
}

/// Whether all of `target` may go with `owner`: every transcript at any depth was written there or
/// under it, no real `memory` folder holds anything (whose it is cannot be told), and every folder
/// could be listed. A link is not read: the walk does not follow it, and the removal only unlinks it.
private func transcriptFolderIsPurgeable(_ target: String, owner: String) -> Bool {
    var unlisted = false
    guard let walk = FileManager.default.enumerator(
        at: URL(fileURLWithPath: target), includingPropertiesForKeys: [.isSymbolicLinkKey],
        errorHandler: { _, _ in unlisted = true; return false }) else { return false }
    for case let url as URL in walk {
        // Anything listed under `memory` means it is real and not empty.
        if walk.level == 2, url.deletingLastPathComponent().lastPathComponent == "memory" {
            return false
        }
        // `continue`, never `skipDescendants()`: asked of a link, it skips the NEXT folder instead.
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            continue
        }
        if url.lastPathComponent.hasSuffix(".jsonl"),
           !transcriptIsDeletable(url, owner: owner, includingNested: true) { return false }
    }
    return !unlisted
}

// MARK: - Remove flags

/// The `remove` flags as typed, or nil when they do not make sense (warned about here, since only
/// this function knows which word was the problem). Split from the run so the flag vocabulary can
/// be asserted without a repository to tear down.
func parseWorktreeRemoveFlags(_ args: [String])
    -> (name: String?, force: Bool, purgeTranscripts: Bool)? {
    var force = false
    var purgeTranscripts = false
    var keepTranscripts = false
    var name: String?
    for arg in args {
        switch arg {
        case "--force":
            force = true
        case "--purge-transcripts":
            purgeTranscripts = true
        case "--keep-transcripts":
            // What this flag asks for is now what happens anyway. Accepted rather than rejected so
            // a script, a habit, or a note written down when deletion was the default keeps
            // working, and answered so nobody keeps typing it for a guarantee it no longer buys.
            keepTranscripts = true
            warn("transcripts are kept by default now")
        default:
            if arg.hasPrefix("-") {
                warn("unknown flag \(arg)")
                return nil
            }
            if name == nil {
                name = arg
            } else {
                warn("unexpected argument \(arg)")
                return nil
            }
        }
    }
    // Asking for both is refused rather than resolved: the two flags name opposite fates for the
    // same conversation, and either way of picking a winner is wrong for somebody. Last-wins would
    // let an old script that still carries --keep-transcripts (written when it was the only way to
    // save a conversation, and meaning it) end up deleting one, which is not undoable. Doing
    // nothing and saying so costs one rerun.
    if keepTranscripts, purgeTranscripts {
        warn("--keep-transcripts and --purge-transcripts ask for opposite things - "
            + "pass one of them (transcripts are kept by default)")
        return nil
    }
    return (name, force, purgeTranscripts)
}

/// Parse `remove` flags and run the teardown. Returns the process exit code. Called by the
/// `tally worktree` dispatch, which lives with the read-only commands in WorktreeTree.swift.
func runWorktreeRemove(args: [String]) -> Int32 {
    guard let flags = parseWorktreeRemoveFlags(args) else { return 2 }
    return performWorktreeRemove(name: flags.name, force: flags.force,
                                 purgeTranscripts: flags.purgeTranscripts)
}
