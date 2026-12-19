//! UniFFI surface of tally_core::git::worktree_actions: the one reading of git's worktree registry
//! and the one way to make a worktree, for `tally worktree create|open` and `tally claude -w`.
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use tally_core::git::worktree_actions as wa;

#[derive(uniffi::Record)]
pub struct FfiWorktreeEntry {
    pub path: String,
    pub branch: Option<String>,
}

/// `kind` is "" on success, else the refusal: invalid_name, registered, main_checkout, path_taken,
/// path_exists, not_found, dir_missing, moved or git. `path` is the worktree (success, registered,
/// dir_missing) or the landing path in the way; `detail` is git's output on success, else the why.
#[derive(uniffi::Record)]
pub struct FfiWorktreeAction {
    pub kind: String,
    pub path: String,
    pub detail: String,
    /// Set by `git_worktree_open_or_create` when this call made the worktree.
    pub created: bool,
}

/// `kind` is "" (`path` is the worktree), "main_checkout" or "no_worktree" (`available` lists the
/// branches that could have been meant).
#[derive(uniffi::Record)]
pub struct FfiRemoveTarget {
    pub kind: String,
    pub path: String,
    pub available: Vec<String>,
}

fn entries(v: Vec<wa::Entry>) -> Vec<FfiWorktreeEntry> {
    v.into_iter().map(|e| FfiWorktreeEntry { path: e.path, branch: e.branch }).collect()
}

fn action(r: Result<(String, String), wa::Refusal>) -> FfiWorktreeAction {
    let mk = |k: &str, path: String, detail: String| FfiWorktreeAction { kind: k.into(), path, detail, created: false };
    match r {
        Ok((p, d)) => mk("", p, d),
        Err(wa::Refusal::InvalidName(d)) => mk("invalid_name", String::new(), d),
        Err(wa::Refusal::Registered(p)) => mk("registered", p, String::new()),
        Err(wa::Refusal::MainCheckout) => mk("main_checkout", String::new(), String::new()),
        Err(wa::Refusal::PathTaken(p, b)) => mk("path_taken", p, b.unwrap_or_default()),
        Err(wa::Refusal::PathExists(p)) => mk("path_exists", p, String::new()),
        Err(wa::Refusal::NotFound) => mk("not_found", String::new(), String::new()),
        Err(wa::Refusal::DirMissing(p)) => mk("dir_missing", p, String::new()),
        Err(wa::Refusal::Moved) => mk("moved", String::new(), String::new()),
        Err(wa::Refusal::Git(d)) => mk("git", String::new(), d),
    }
}

fn panicked() -> FfiWorktreeAction {
    FfiWorktreeAction { kind: "git".into(), path: String::new(), detail: "worktree action panicked".into(), created: false }
}

fn to_entries(v: Vec<FfiWorktreeEntry>) -> Vec<wa::Entry> {
    v.into_iter().map(|e| wa::Entry { path: e.path, branch: e.branch, locked: false }).collect()
}

/// Every registered worktree, main checkout first; nil when git could not say.
#[uniffi::export]
pub fn git_worktree_entries(main_repo: String) -> Option<Vec<FfiWorktreeEntry>> {
    catch_unwind(AssertUnwindSafe(|| wa::list(Path::new(&main_repo)).ok().map(entries))).unwrap_or(None)
}

/// The parser alone, for tests that hand it `git worktree list --porcelain -z` bytes.
#[uniffi::export]
pub fn git_worktree_parse_z(out: Vec<u8>) -> Vec<FfiWorktreeEntry> {
    entries(wa::parse_z(&out))
}

#[uniffi::export]
pub fn git_worktree_landing_path(main_repo: String, branch: String) -> String {
    wa::landing_path(&main_repo, &branch)
}

/// `tally worktree open`'s lookup: a registered linked worktree of exactly this branch.
#[uniffi::export]
pub fn git_worktree_open_target(main_repo: String, branch: String) -> FfiWorktreeAction {
    catch_unwind(AssertUnwindSafe(|| {
        action(wa::open_target(Path::new(&main_repo), &branch).map(|p| (p, String::new())))
    }))
    .unwrap_or_else(|_| panicked())
}

/// Make the worktree for `branch` at `<repo>-<branch>`; every refusal comes before `git worktree add`.
#[uniffi::export]
pub fn git_worktree_create(main_repo: String, branch: String) -> FfiWorktreeAction {
    catch_unwind(AssertUnwindSafe(|| action(wa::create(Path::new(&main_repo), &branch)))).unwrap_or_else(|_| panicked())
}

/// `tally claude -w` and `tally worktree open` (`open_only`): the worktree of `branch` and whether
/// this call made it (`created`); `open_only` never creates.
#[uniffi::export]
pub fn git_worktree_open_or_create(main_repo: String, branch: String, open_only: bool) -> FfiWorktreeAction {
    catch_unwind(AssertUnwindSafe(|| match wa::open_or_create(Path::new(&main_repo), &branch, open_only) {
        Ok(o) => FfiWorktreeAction { kind: String::new(), path: o.path, detail: String::new(), created: o.created },
        Err(e) => action(Err(e)),
    }))
    .unwrap_or_else(|_| panicked())
}

/// After the setup hook: `kind` is "" while `expected` (canonical) is still where the branch is
/// registered and its directory exists, else "moved" or the refusal.
#[uniffi::export]
pub fn git_worktree_revalidate_open(main_repo: String, branch: String, expected: String) -> FfiWorktreeAction {
    catch_unwind(AssertUnwindSafe(|| {
        action(wa::revalidate_open(Path::new(&main_repo), &branch, &expected).map(|()| (String::new(), String::new())))
    }))
    .unwrap_or_else(|_| panicked())
}

/// The linked worktrees on a branch: what the `remove` menu, `open` menu and `list` offer.
#[uniffi::export]
pub fn git_worktree_removable(entries: Vec<FfiWorktreeEntry>) -> Vec<FfiWorktreeEntry> {
    self::entries(wa::removable_entries(&to_entries(entries)))
}

/// The worktree `remove <branch>` means, never the main checkout (entry 0).
#[uniffi::export]
pub fn git_worktree_remove_target(entries: Vec<FfiWorktreeEntry>, branch: String) -> FfiRemoveTarget {
    let mk = |kind: &str, path: String, available: Vec<String>| FfiRemoveTarget { kind: kind.into(), path, available };
    match wa::remove_target(&to_entries(entries), &branch) {
        Ok(e) => mk("", e.path, vec![]),
        Err(wa::TargetRefusal::MainCheckout) => mk("main_checkout", String::new(), vec![]),
        Err(wa::TargetRefusal::NoWorktree { available }) => mk("no_worktree", String::new(), available),
    }
}
