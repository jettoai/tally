//! The check `tally worktree remove` runs before it stops anything: dirty, locked, main checkout,
//! unreadable and stale targets, with real git. Paths are escaped for display; expected strings
//! are written out, not derived from the code under test.
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use tally_core::git::worktree_guard::{
    activity_gate, check_removal, next_removal_step, removal_processes, Activity, Branch, Gate, Proc, Seen, Stage, Step, Target, Verdict,
};
use tally_core::git::worktree_remove;

static N: AtomicUsize = AtomicUsize::new(0);

struct Fix {
    dir: PathBuf,
    main: PathBuf,
    wt: PathBuf,
}

impl Drop for Fix {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn git(cwd: &Path, a: &[&str]) {
    let o = Command::new("/usr/bin/git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"])
        .args(a)
        .current_dir(cwd)
        .output()
        .unwrap();
    assert!(o.status.success(), "git {a:?}: {}", String::from_utf8_lossy(&o.stderr));
}

/// A main repo with `tracked.txt` committed and a linked work tree on branch `feat`.
fn fix() -> Fix {
    let dir = PathBuf::from(format!("/private/tmp/tally-wtguard-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
    let (main, wt) = (dir.join("main"), dir.join("wt"));
    std::fs::create_dir_all(&main).unwrap();
    git(&main, &["init", "-q"]);
    std::fs::write(main.join("tracked.txt"), "one\n").unwrap();
    git(&main, &["add", "."]);
    git(&main, &["commit", "-q", "-m", "x"]);
    git(&main, &["worktree", "add", "-q", "-b", "feat", wt.to_str().unwrap()]);
    Fix { dir, main, wt }
}

fn check(f: &Fix) -> Verdict {
    check_removal(&f.main, f.wt.to_str().unwrap())
}

#[test]
fn staged_unstaged_and_deep_untracked_are_all_listed() {
    let f = fix();
    std::fs::write(f.wt.join("staged.txt"), "s").unwrap();
    git(&f.wt, &["add", "staged.txt"]);
    std::fs::write(f.wt.join("tracked.txt"), "two\n").unwrap();
    std::fs::create_dir_all(f.wt.join("a/b/c")).unwrap();
    std::fs::write(f.wt.join("a/b/c/deep.txt"), "d").unwrap();
    let Verdict::Dirty(mut got) = check(&f) else { panic!("not dirty") };
    got.sort();
    assert_eq!(got, [" M tracked.txt", "?? a/b/c/deep.txt", "A  staged.txt"]);
}

#[test]
fn config_hiding_untracked_files_does_not_make_it_clean() {
    let f = fix();
    git(&f.main, &["config", "status.showUntrackedFiles", "no"]);
    std::fs::create_dir_all(f.wt.join("a/b")).unwrap();
    std::fs::write(f.wt.join("a/b/deep.txt"), "d").unwrap();
    assert_eq!(check(&f), Verdict::Dirty(vec!["?? a/b/deep.txt".into()]));
}

#[test]
fn git_remove_itself_keeps_untracked_files_under_that_config() {
    let f = fix();
    git(&f.main, &["config", "status.showUntrackedFiles", "no"]);
    std::fs::write(f.wt.join("note.txt"), "keep me").unwrap();
    let r = worktree_remove(&f.main, f.wt.to_str().unwrap(), false);
    assert_ne!(r.code, 0);
    assert!(f.wt.join("note.txt").exists());
}

#[test]
fn awkward_names_are_escaped_not_printed_raw() {
    let f = fix();
    std::fs::write(f.wt.join("a\nb\tc"), "x").unwrap();
    assert_eq!(check(&f), Verdict::Dirty(vec!["?? a\\nb\\tc".into()]));
}

#[test]
fn clean_tree_is_clean() {
    let f = fix();
    assert_eq!(check(&f), Verdict::Clean);
}

#[test]
fn main_checkout_locked_and_unknown_targets_are_refused() {
    let f = fix();
    assert!(matches!(check_removal(&f.main, f.main.to_str().unwrap()), Verdict::Refused(m) if m.contains("main checkout")));
    assert!(matches!(check_removal(&f.main, "/private/tmp/not-a-worktree-xyz"), Verdict::Refused(_)));
    git(&f.main, &["worktree", "lock", f.wt.to_str().unwrap()]);
    assert!(matches!(check(&f), Verdict::Refused(m) if m.contains("locked")));
}

#[test]
fn a_tree_whose_status_cannot_be_read_is_refused_not_clean() {
    let f = fix();
    std::fs::write(f.wt.join("precious.txt"), "x").unwrap();
    std::fs::remove_file(f.wt.join(".git")).unwrap();
    assert!(matches!(check(&f), Verdict::Refused(_)));
}

#[test]
fn a_vanished_or_empty_checkout_has_nothing_to_lose() {
    let f = fix();
    std::fs::remove_dir_all(&f.wt).unwrap();
    assert_eq!(check(&f), Verdict::Clean);
    std::fs::create_dir(&f.wt).unwrap();
    assert_eq!(check(&f), Verdict::Clean);
}

fn proc(name: &str, cwd: &str) -> Proc {
    Proc { name: name.into(), cwd: cwd.into() }
}

struct Run {
    end: Step,
    /// Processes signalled through the injected stop; no real process is ever signalled.
    stopped: usize,
}

/// The loop `performWorktreeRemove` runs over `next_removal_step`, with `stop` standing in for the
/// signals: each step names the fact it needs next, and Git is asked again after the stop.
fn drive(f: &Fix, force: bool, cwd: &str, procs: &[Proc], seen: &[Seen], mut stop: impl FnMut()) -> Run {
    let wt = f.wt.to_str().unwrap();
    let real = std::fs::canonicalize(wt).unwrap().to_string_lossy().into_owned();
    let t = Target { main_repo: &f.main, recorded: wt, real: &real, branch: "feat", force };
    let (mut step, mut stopped) = (next_removal_step(&t, Stage::Gate { caller_cwd: cwd }), 0);
    loop {
        step = match step {
            Step::NeedProcs { .. } => next_removal_step(&t, Stage::Procs(procs)),
            Step::NeedActivity => next_removal_step(&t, Stage::Activity { procs, files: seen }),
            Step::Stop { doomed, .. } => {
                stopped += doomed.len();
                stop();
                next_removal_step(&t, Stage::Stopped)
            }
            end => return Run { end, stopped },
        };
    }
}

fn agent(f: &Fix) -> Vec<Proc> {
    vec![proc("claude", f.wt.to_str().unwrap())]
}

#[test]
fn anything_git_cannot_vouch_for_is_refused_with_zero_signals() {
    let f = fix();
    let (procs, quiet) = (agent(&f), [Seen::Quiet]);
    let go = |f: &Fix, force| drive(f, force, "/elsewhere", &procs, &quiet, || {});
    std::fs::write(f.wt.join("staged.txt"), "s").unwrap();
    git(&f.wt, &["add", "staged.txt"]);
    std::fs::write(f.wt.join("tracked.txt"), "two\n").unwrap();
    std::fs::write(f.wt.join("new.txt"), "n").unwrap();
    let r = go(&f, false);
    let Step::RefuseDirty { mut files, stopped } = r.end else { panic!("{:?}", r.end) };
    files.sort();
    assert_eq!((files, stopped, r.stopped), (vec![" M tracked.txt".into(), "?? new.txt".into(), "A  staged.txt".into()], false, 0));
    // With --force the same files are listed as discarded and the agents are stopped.
    let r = go(&f, true);
    assert_eq!((r.end, r.stopped), (Step::Remove, 1));
    git(&f.main, &["worktree", "lock", f.wt.to_str().unwrap()]);
    for force in [false, true] {
        let r = go(&f, force);
        assert!(matches!(&r.end, Step::RefuseUnvouched { why, stopped: false } if why.contains("locked")), "{:?}", r.end);
        assert_eq!(r.stopped, 0);
    }
    git(&f.main, &["worktree", "unlock", f.wt.to_str().unwrap()]);
    std::fs::remove_file(f.wt.join(".git")).unwrap();
    let r = go(&f, true);
    assert!(matches!(r.end, Step::RefuseUnvouched { stopped: false, .. }));
    assert_eq!(r.stopped, 0);
}

#[test]
fn unmerged_and_caller_inside_are_refused_before_anything_else() {
    let f = fix();
    let (procs, quiet) = (agent(&f), [Seen::Quiet]);
    let real = std::fs::canonicalize(&f.wt).unwrap().to_string_lossy().into_owned();
    assert_eq!(drive(&f, false, &format!("{real}/sub"), &procs, &quiet, || {}).end, Step::RefuseCwd);
    assert_eq!(drive(&f, false, &real, &procs, &quiet, || {}).end, Step::RefuseCwd);
    assert_eq!(drive(&f, false, &format!("{real}x"), &procs, &quiet, || {}).end, Step::Remove, "a sibling is not inside");
    git(&f.wt, &["commit", "-q", "--allow-empty", "-m", "ahead"]);
    let r = drive(&f, false, "/elsewhere", &procs, &quiet, || {});
    assert_eq!((r.end, r.stopped), (Step::RefuseUnmerged("1".into()), 0));
    assert_eq!(drive(&f, true, "/elsewhere", &procs, &quiet, || {}).end, Step::Remove);
}

#[test]
fn busy_or_unreadable_agents_are_refused_unless_forced_and_zero_agents_pass() {
    let f = fix();
    let procs = agent(&f);
    for (seen, activity) in [(vec![Seen::Busy], Activity::Busy), (vec![], Activity::Unknown), (vec![Seen::Quiet, Seen::Unreadable], Activity::Unknown)] {
        let r = drive(&f, false, "/elsewhere", &procs, &seen, || {});
        assert_eq!((r.end, r.stopped), (Step::RefuseActivity { live: 1, activity }, 0), "{seen:?}");
    }
    let r = drive(&f, true, "/elsewhere", &procs, &[Seen::Busy], || {});
    assert_eq!((r.end, r.stopped), (Step::Remove, 1));
    // A shell in the tree and an agent in a sibling are not ours to stop: nothing to protect.
    let others = [proc("zsh", f.wt.to_str().unwrap()), proc("claude", &format!("{}x", f.wt.display()))];
    let r = drive(&f, false, "/elsewhere", &others, &[Seen::Busy], || {});
    assert_eq!((r.end, r.stopped), (Step::Remove, 0));
}

#[test]
fn idle_agents_are_stopped_and_git_is_asked_again_afterwards() {
    let f = fix();
    let wt = f.wt.clone();
    let t = Target { main_repo: &f.main, recorded: f.wt.to_str().unwrap(), real: f.wt.to_str().unwrap(), branch: "feat", force: false };
    let procs = agent(&f);
    assert!(matches!(next_removal_step(&t, Stage::Activity { procs: &procs, files: &[Seen::Quiet] }),
                     Step::Stop { idle_note: true, .. }));
    // An agent writes one more file while it is being stopped: the second reading refuses, and
    // nothing has been removed (directory, file and branch are all still there).
    let r = drive(&f, false, "/elsewhere", &procs, &[Seen::Quiet], || std::fs::write(wt.join("late.txt"), "l").unwrap());
    assert_eq!(r.end, Step::RefuseDirty { files: vec!["?? late.txt".into()], stopped: true });
    assert_eq!(r.stopped, 1);
    assert!(f.wt.join("late.txt").exists());
    assert!(branch_list(&f.main).contains("feat"));
    // --force already decided to discard, so it does not ask again.
    let r = drive(&f, true, "/elsewhere", &procs, &[Seen::Quiet], || {});
    assert_eq!(r.end, Step::Remove);
}

#[test]
fn only_agents_in_or_under_the_worktree_are_selected() {
    let scan = [
        proc("claude", "/a/b/wt"),
        proc("zsh", "/a/b/wt"),
        proc("fswatch", "/a/b/wt/sub/dir"),
        proc("claude", "/a/b/wtx"),
        proc("tally", "/a/b/wt/"),
        proc("node", "/a/b/wt"),
        proc("claude", "/other"),
    ];
    assert_eq!(removal_processes(&scan, "/a/b/wt"), [0, 2, 4]);
    assert!(removal_processes(&[], "/a/b/wt").is_empty());
}

#[test]
fn the_gate_waives_force_and_no_agents_and_only_idle_passes() {
    use Seen::*;
    assert_eq!(activity_gate(1, &[Busy], false), Gate::Refuse(Activity::Busy));
    assert_eq!(activity_gate(1, &[Quiet, Busy], false), Gate::Refuse(Activity::Busy));
    assert_eq!(activity_gate(1, &[Busy, Unreadable], false), Gate::Refuse(Activity::Unknown));
    assert_eq!(activity_gate(1, &[], false), Gate::Refuse(Activity::Unknown));
    assert_eq!(activity_gate(3, &[Quiet, Quiet], false), Gate::Allow { idle_note: true });
    assert_eq!(activity_gate(2, &[Busy], true), Gate::Allow { idle_note: false });
    assert_eq!(activity_gate(0, &[Busy], false), Gate::Allow { idle_note: false });
}

#[test]
fn what_git_answered_to_the_removal_decides_the_retry_the_exit_and_the_branch() {
    let f = fix();
    let wt = f.wt.to_str().unwrap();
    let t = |force| Target { main_repo: &f.main, recorded: wt, real: wt, branch: "feat", force };
    let removed = |code, err, retried| Stage::Removed { code, err, retried };
    assert_eq!(next_removal_step(&t(false), removed(1, "no", false)), Step::RetryAfterRmdir);
    // Still listed after the retry: stop there with git's own words (or ours when it had none).
    assert_eq!(next_removal_step(&t(false), removed(1, "boom", true)), Step::RemoveFailed("boom".into()));
    assert_eq!(next_removal_step(&t(false), removed(1, "", true)), Step::RemoveFailed("git worktree remove failed".into()));
    // A commit the main line does not have keeps its branch even once the directory is gone.
    git(&f.wt, &["commit", "-q", "--allow-empty", "-m", "ahead"]);
    assert_eq!(worktree_remove(&f.main, wt, false).code, 0);
    let Step::Done { already_gone: false, dir_kept: false, branch: Branch::Kept(why) } = next_removal_step(&t(false), removed(0, "", false)) else {
        panic!("not kept")
    };
    assert!(why.contains("not fully merged"), "{why}");
    assert!(branch_list(&f.main).contains("feat"));
    // --force deletes it; once it is gone a rerun finds nothing to remove and says so.
    assert_eq!(next_removal_step(&t(true), removed(0, "", false)), Step::Done { already_gone: false, dir_kept: false, branch: Branch::Deleted });
    assert_eq!(next_removal_step(&t(true), removed(128, "gone", true)), Step::Done { already_gone: true, dir_kept: false, branch: Branch::AlreadyGone });
}

fn branch_list(main: &Path) -> String {
    let o = Command::new("/usr/bin/git").args(["branch", "--list"]).current_dir(main).output().unwrap();
    String::from_utf8_lossy(&o.stdout).into_owned()
}
