//! UniFFI surface for `tally reap` and the git steps `tally worktree remove` shares with it.
use std::panic::{catch_unwind, AssertUnwindSafe};
use tally_core::git::worktree_guard::{activity_of, next_removal_step, removal_processes, Activity, Branch, Proc, Seen, Stage, Step, Target};

#[derive(uniffi::Record)]
pub struct FfiCommandResult {
    pub out: String,
    pub err: String,
    pub code: i32,
}

/// Runs `tally reap` with its arguments (after the word `reap`) and returns its exit code. Prints
/// to this process's stdout and stderr. A panic is exit code 70 instead of a crash in Swift.
#[uniffi::export]
pub fn reap_main(args: Vec<String>) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut out = std::io::stdout().lock();
        let rc = tally_core::reap::main(&args, &mut out);
        let _ = std::io::Write::flush(&mut out);
        rc
    }))
    .unwrap_or(70)
}

/// `git worktree remove [--force] <path>` in `main_repo` (tally_core::git::worktree_remove).
#[uniffi::export]
pub fn git_worktree_remove(main_repo: String, path: String, force: bool) -> FfiCommandResult {
    catch_unwind(AssertUnwindSafe(|| {
        let o = tally_core::git::worktree_remove(std::path::Path::new(&main_repo), &path, force);
        FfiCommandResult { out: o.out, err: o.err, code: o.code }
    }))
    .unwrap_or(FfiCommandResult { out: String::new(), err: "git worktree remove panicked".into(), code: 70 })
}

/// One live process the caller scanned: the name and cwd the selection needs.
#[derive(uniffi::Record)]
pub struct FfiWorktreeProc {
    pub name: String,
    pub cwd: String,
}

fn procs(v: Vec<FfiWorktreeProc>) -> Vec<Proc> {
    v.into_iter().map(|p| Proc { name: p.name, cwd: p.cwd }).collect()
}

/// Indices of the scanned processes `remove` stops and `worktree list` counts (agent binary under
/// the worktree path).
#[uniffi::export]
pub fn git_worktree_processes(procs_scanned: Vec<FfiWorktreeProc>, worktree: String) -> Vec<u32> {
    removal_processes(&procs(procs_scanned), &worktree).into_iter().map(|i| i as u32).collect()
}

/// "busy", "idle" or "unknown" from one word per transcript ("quiet", "busy", "unreadable").
#[uniffi::export]
pub fn git_worktree_activity(transcripts: Vec<String>) -> String {
    match activity_of(&seen(&transcripts)) {
        Activity::Busy => "busy",
        Activity::Idle => "idle",
        Activity::Unknown => "unknown",
    }
    .into()
}

fn seen(words: &[String]) -> Vec<Seen> {
    // Anything but a plain "quiet" or "busy" is as good as unreadable.
    let one = |w: &String| match w.as_str() { "quiet" => Seen::Quiet, "busy" => Seen::Busy, _ => Seen::Unreadable };
    words.iter().map(one).collect()
}

/// Where `tally worktree remove` stands and what facts the next step needs: see `Stage`.
/// `stage` is "gate", "procs", "activity", "stopped" or "removed" (then `remove_code`, `remove_err`
/// and `retried` are git's answer to `worktree remove`).
#[derive(uniffi::Record)]
pub struct FfiRemovalRequest {
    pub remove_code: i32,
    pub remove_err: String,
    pub retried: bool,
    pub main_repo: String,
    pub recorded_path: String,
    pub real_path: String,
    pub branch: String,
    pub force: bool,
    pub stage: String,
    pub caller_cwd: String,
    pub procs: Vec<FfiWorktreeProc>,
    pub transcripts: Vec<String>,
}

/// `kind`: refuse_cwd, refuse_unmerged (`detail` = commits ahead), refuse_dirty (`files`, `stopped`),
/// refuse_unvouched (`detail`, `stopped`), need_procs (`files` = what `--force` discards),
/// need_activity, refuse_busy and refuse_unknown (`count` agents), stop (`doomed` indices into the
/// scan, `idle_note`), remove, retry_after_rmdir, remove_failed (`detail` = git's text) or done
/// (`already_gone`, `dir_kept`, `branch` = deleted, already_gone or kept with `detail` the why).
#[derive(uniffi::Record)]
pub struct FfiRemovalStep {
    pub already_gone: bool,
    pub dir_kept: bool,
    pub branch: String,
    pub kind: String,
    pub detail: String,
    pub files: Vec<String>,
    pub count: u32,
    pub doomed: Vec<u32>,
    pub idle_note: bool,
    pub stopped: bool,
}

/// One step of the safe removal (tally_core::git::worktree_guard::next_removal_step). A panic or an
/// unknown stage is a refusal, never a go-ahead.
#[uniffi::export]
pub fn git_worktree_next_step(r: FfiRemovalRequest) -> FfiRemovalStep {
    let step = |kind: &str| FfiRemovalStep {
        already_gone: false,
        dir_kept: false,
        branch: String::new(),
        kind: kind.into(),
        detail: String::new(),
        files: vec![],
        count: 0,
        doomed: vec![],
        idle_note: false,
        stopped: false,
    };
    let unvouched = |why: &str| FfiRemovalStep { detail: why.into(), ..step("refuse_unvouched") };
    catch_unwind(AssertUnwindSafe(|| {
        let main = std::path::PathBuf::from(&r.main_repo);
        let t = Target { main_repo: &main, recorded: &r.recorded_path, real: &r.real_path, branch: &r.branch, force: r.force };
        let (scanned, files) = (procs(r.procs), seen(&r.transcripts));
        let stage = match r.stage.as_str() {
            "gate" => Stage::Gate { caller_cwd: &r.caller_cwd },
            "procs" => Stage::Procs(&scanned),
            "activity" => Stage::Activity { procs: &scanned, files: &files },
            "stopped" => Stage::Stopped,
            "removed" => Stage::Removed { code: r.remove_code, err: &r.remove_err, retried: r.retried },
            _ => return unvouched("unknown removal stage"),
        };
        match next_removal_step(&t, stage) {
            Step::RefuseCwd => step("refuse_cwd"),
            Step::RefuseUnmerged(n) => FfiRemovalStep { detail: n, ..step("refuse_unmerged") },
            Step::RefuseDirty { files, stopped } => FfiRemovalStep { files, stopped, ..step("refuse_dirty") },
            Step::RefuseUnvouched { why, stopped } => FfiRemovalStep { detail: why, stopped, ..step("refuse_unvouched") },
            Step::NeedProcs { discarding } => FfiRemovalStep { files: discarding, ..step("need_procs") },
            Step::NeedActivity => step("need_activity"),
            Step::RefuseActivity { live, activity } => {
                let kind = if activity == Activity::Busy { "refuse_busy" } else { "refuse_unknown" };
                FfiRemovalStep { count: live as u32, ..step(kind) }
            }
            Step::Stop { doomed, idle_note } => FfiRemovalStep {
                doomed: doomed.into_iter().map(|i| i as u32).collect(),
                idle_note,
                ..step("stop")
            },
            Step::Remove => step("remove"),
            Step::RetryAfterRmdir => step("retry_after_rmdir"),
            Step::RemoveFailed(why) => FfiRemovalStep { detail: why, ..step("remove_failed") },
            Step::Done { already_gone, dir_kept, branch } => {
                let (word, why) = match branch {
                    Branch::Deleted => ("deleted", String::new()),
                    Branch::AlreadyGone => ("already_gone", String::new()),
                    Branch::Kept(why) => ("kept", why),
                };
                FfiRemovalStep { already_gone, dir_kept, branch: word.into(), detail: why, ..step("done") }
            }
        }
    }))
    .unwrap_or_else(|_| unvouched("worktree removal step panicked"))
}
