//! The question asked before anything is stopped or deleted for `tally worktree remove`: is this
//! really a linked work tree of `main_repo`, is it unlocked, and does it hold work that exists
//! nowhere else? Anything that cannot be answered is a refusal.
use super::{run, status, worktree_actions::{self, canon}};
use std::path::Path;
use std::time::Duration;

const T: Duration = Duration::from_secs(60);

#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    /// Nothing to lose (including a registration whose directory is gone or an empty shell).
    Clean,
    /// Changed paths, each already formatted as `XY path`.
    Dirty(Vec<String>),
    /// Not removable at all, even with --force; the text says why.
    Refused(String),
}

pub fn check_removal(main_repo: &Path, path: &str) -> Verdict {
    let entries = match worktree_actions::list(main_repo) {
        Ok(e) => e,
        Err(e) => return Verdict::Refused(e),
    };
    let want = canon(path);
    let Some((i, block)) = entries.iter().enumerate().find(|(_, e)| canon(&e.path) == want) else {
        return Verdict::Refused(format!("{path} is not a registered work tree of this repository"));
    };
    if i == 0 {
        return Verdict::Refused("this is the main checkout, not a linked work tree".into());
    }
    if block.locked {
        return Verdict::Refused("this work tree is locked (git worktree unlock it first)".into());
    }
    let dir = Path::new(path);
    if !dir.exists() || std::fs::read_dir(dir).is_ok_and(|mut d| d.next().is_none()) {
        return Verdict::Clean;
    }
    match status::changes(dir) {
        Err(e) => Verdict::Refused(e),
        Ok(c) if c.is_empty() => Verdict::Clean,
        Ok(c) => Verdict::Dirty(c.iter().map(|x| x.to_string()).collect()),
    }
}

/// One live process seen by the caller, reduced to what the selection needs.
pub struct Proc {
    pub name: String,
    pub cwd: String,
}

/// Indices of the processes to stop: an agent binary (never a shell, whose death would close a
/// tab) working in the worktree or below it. `/` ends the prefix so `/a/bc` is not under `/a/b`.
/// Shared by remove, its rescan and `worktree list`'s live-agent column.
pub fn removal_processes(procs: &[Proc], worktree: &str) -> Vec<usize> {
    let below = format!("{worktree}/");
    let agent = |p: &Proc| ["claude", "tally", "fswatch"].contains(&p.name.as_str());
    let inside = |p: &Proc| p.cwd == worktree || p.cwd.starts_with(&below);
    (0..procs.len()).filter(|&i| agent(&procs[i]) && inside(&procs[i])).collect()
}

/// What the caller read from one transcript of the worktree.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Seen {
    Quiet,
    Busy,
    /// Could not be statted or opened: never counts as quiet.
    Unreadable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Activity {
    Busy,
    Idle,
    /// No transcript, or one that cannot be read: silent and invisible are not the same answer.
    Unknown,
}

pub fn activity_of(files: &[Seen]) -> Activity {
    if files.is_empty() || files.contains(&Seen::Unreadable) {
        Activity::Unknown
    } else if files.contains(&Seen::Busy) {
        Activity::Busy
    } else {
        Activity::Idle
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Gate {
    /// `idle_note`: agents are being closed because they went idle, which is said aloud.
    Allow { idle_note: bool },
    Refuse(Activity),
}

/// `--force` always passes; with no agent alive there is nothing to protect; otherwise only idle.
pub fn activity_gate(live: usize, files: &[Seen], force: bool) -> Gate {
    if force || live == 0 {
        return Gate::Allow { idle_note: false };
    }
    match activity_of(files) {
        Activity::Idle => Gate::Allow { idle_note: true },
        a => Gate::Refuse(a),
    }
}

pub struct Target<'a> {
    pub main_repo: &'a Path,
    /// The path git recorded (fed back to git) and its canonical form (cwd and transcript matching).
    pub recorded: &'a str,
    pub real: &'a str,
    pub branch: &'a str,
    pub force: bool,
}

/// The facts the caller has gathered since the last step. Each stage asks for newer ones, so what
/// Git says is read after the agents are gone, not before.
pub enum Stage<'a> {
    Gate { caller_cwd: &'a str },
    Procs(&'a [Proc]),
    Activity { procs: &'a [Proc], files: &'a [Seen] },
    /// The agents were stopped.
    Stopped,
    /// Git's answer to `worktree remove`; `retried` once the empty-directory retry was made.
    Removed { code: i32, err: &'a str, retried: bool },
}

#[derive(Debug, PartialEq, Eq)]
pub enum Branch {
    Deleted,
    AlreadyGone,
    /// Still there; the text is why, as it should be said.
    Kept(String),
}

#[derive(Debug, PartialEq, Eq)]
pub enum Step {
    RefuseCwd,
    /// The commits-ahead count as git printed it.
    RefuseUnmerged(String),
    RefuseDirty { files: Vec<String>, stopped: bool },
    RefuseUnvouched { why: String, stopped: bool },
    /// Say what `--force` discards, then scan processes and send them back as `Stage::Procs`.
    NeedProcs { discarding: Vec<String> },
    /// Read the transcripts of the worktree and send them back as `Stage::Activity`.
    NeedActivity,
    RefuseActivity { live: usize, activity: Activity },
    /// Stop these (indices into the scan), then ask again with `Stage::Stopped`.
    Stop { doomed: Vec<usize>, idle_note: bool },
    /// Run `git worktree remove` and send its answer back as `Stage::Removed`.
    Remove,
    /// Git refused: `rmdir` the (empty) directory, run `git worktree remove` again if that worked,
    /// and send the answer back with `retried`. A registration whose checkout lost its `.git` file
    /// leaves an empty directory git refuses to remove; `rmdir` itself refuses a non-empty one.
    RetryAfterRmdir,
    /// Git still lists the worktree: carry on no further; the text is git's.
    RemoveFailed(String),
    /// The worktree is gone (`already_gone`: git had nothing to remove) and the branch is dealt with.
    Done { already_gone: bool, dir_kept: bool, branch: Branch },
}

pub fn next_removal_step(t: &Target, stage: Stage) -> Step {
    // Ok: carry on (with what `--force` discards). A target that cannot be vouched for (main
    // checkout, locked, unreadable) is refused even with `--force`.
    let local = |force: bool, stopped: bool| match check_removal(t.main_repo, t.recorded) {
        Verdict::Clean => Ok(vec![]),
        Verdict::Dirty(files) if force => Ok(files),
        Verdict::Dirty(files) => Err(Step::RefuseDirty { files, stopped }),
        Verdict::Refused(why) => Err(Step::RefuseUnvouched { why, stopped }),
    };
    match stage {
        Stage::Gate { caller_cwd } => {
            // A caller standing inside the worktree would be left in a deleted directory.
            if caller_cwd == t.real || caller_cwd.starts_with(&format!("{}/", t.real)) {
                return Step::RefuseCwd;
            }
            if !t.force {
                // refs/heads/ spelled out: a tag named like the branch would shadow it in rev-parse.
                let sha = run(t.main_repo, &["rev-parse", &format!("refs/heads/{}", t.branch)], T).out;
                if run(t.main_repo, &["merge-base", "--is-ancestor", &sha, "HEAD"], T).code != 0 {
                    return Step::RefuseUnmerged(run(t.main_repo, &["rev-list", "--count", &format!("HEAD..{sha}")], T).out);
                }
            }
            match local(t.force, false) {
                Ok(discarding) => Step::NeedProcs { discarding },
                Err(refusal) => refusal,
            }
        }
        Stage::Procs(procs) => match removal_processes(procs, t.real) {
            doomed if doomed.is_empty() || t.force => Step::Stop { doomed, idle_note: false },
            _ => Step::NeedActivity,
        },
        Stage::Activity { procs, files } => {
            let doomed = removal_processes(procs, t.real);
            match activity_gate(doomed.len(), files, t.force) {
                Gate::Allow { idle_note } => Step::Stop { doomed, idle_note },
                Gate::Refuse(activity) => Step::RefuseActivity { live: doomed.len(), activity },
            }
        }
        // Something may have been written while the agents were stopping; ask Git again.
        Stage::Stopped if t.force => Step::Remove,
        Stage::Stopped => match local(false, true) {
            Ok(_) => Step::Remove,
            Err(refusal) => refusal,
        },
        Stage::Removed { code, err, retried } => {
            if code != 0 && !retried {
                return Step::RetryAfterRmdir;
            }
            if code != 0 && still_registered(t) {
                return Step::RemoveFailed(if err.is_empty() { "git worktree remove failed".into() } else { err.into() });
            }
            let delete = if t.force { "-D" } else { "-d" };
            let deleted = run(t.main_repo, &["branch", delete, t.branch], T);
            let gone = run(t.main_repo, &["show-ref", "--verify", "--quiet", &format!("refs/heads/{}", t.branch)], T).code != 0;
            let branch = match (gone, deleted.code) {
                (false, _) if deleted.err.is_empty() => Branch::Kept(format!("could not delete branch {}", t.branch)),
                (false, _) => Branch::Kept(deleted.err),
                (true, 0) => Branch::Deleted,
                (true, _) => Branch::AlreadyGone,
            };
            Step::Done { already_gone: code != 0, dir_kept: Path::new(t.real).exists(), branch }
        }
    }
}

fn still_registered(t: &Target) -> bool {
    worktree_actions::list(t.main_repo).is_ok_and(|es| es.iter().any(|e| canon(&e.path) == t.real))
}
