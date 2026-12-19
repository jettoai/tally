//! `tally worktree create|open` and `tally claude -w`: reading git's worktree registry and making a
//! new linked worktree. One parser and one lookup for every caller (launch, open, list, tree,
//! remove, the menus), so there is no second reading of `git worktree list` anywhere.
use super::{run, run_raw};
use std::path::Path;
use std::time::Duration;

const T: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub path: String,
    /// Short name of `refs/heads/<name>`; None when detached, bare or on any other ref.
    pub branch: Option<String>,
    pub locked: bool,
}

/// Parse `git worktree list --porcelain -z`: fields end in NUL and a record ends in an empty
/// field, so a path holding a newline stays one path.
pub fn parse_z(out: &[u8]) -> Vec<Entry> {
    let mut entries: Vec<Entry> = Vec::new();
    for field in out.split(|b| *b == 0) {
        let f = String::from_utf8_lossy(field);
        if let Some(p) = f.strip_prefix("worktree ") {
            entries.push(Entry { path: p.to_string(), branch: None, locked: false });
        } else if let Some(last) = entries.last_mut() {
            if let Some(r) = f.strip_prefix("branch refs/heads/") {
                last.branch = Some(r.to_string());
            } else if f == "locked" || f.starts_with("locked ") {
                last.locked = true;
            }
        }
    }
    entries
}

/// Every registered worktree, the main checkout first. Err when git failed or was cut short.
pub fn list(main_repo: &Path) -> Result<Vec<Entry>, String> {
    let r = run_raw(main_repo, &["worktree", "list", "--porcelain", "-z"], T);
    if r.code != 0 || !r.read_ok {
        return Err(format!("git worktree list failed: {}", r.err.trim()));
    }
    Ok(parse_z(&r.out))
}

#[derive(Debug, PartialEq, Eq)]
pub enum Found {
    Missing,
    Main,
    Linked(String),
}

/// The exact branch `refs/heads/<branch>`, never a short-name guess. The first entry is the main
/// checkout, told by position: git may report it as the git dir, which no path compare matches.
pub fn find(entries: &[Entry], branch: &str) -> Found {
    match entries.iter().position(|e| e.branch.as_deref() == Some(branch)) {
        None => Found::Missing,
        Some(0) => Found::Main,
        Some(i) => Found::Linked(entries[i].path.clone()),
    }
}

/// `<parent>/<repo>-<branch>`; only "/" in the branch becomes "-" (the branch keeps its name).
pub fn landing_path(main_repo: &str, branch: &str) -> String {
    let p = Path::new(main_repo);
    let parent = p.parent().map(|x| x.to_string_lossy().into_owned()).unwrap_or_default();
    let repo = p.file_name().map(|x| x.to_string_lossy().into_owned()).unwrap_or_default();
    format!("{parent}/{repo}-{}", branch.replace('/', "-"))
}

#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    InvalidName(String),
    /// The branch already has a worktree at this path.
    Registered(String),
    MainCheckout,
    /// The landing path is some other branch's registered worktree.
    PathTaken(String, Option<String>),
    /// The landing path exists and is not a registered worktree.
    PathExists(String),
    NotFound,
    /// Registered, but its directory is gone.
    DirMissing(String),
    /// Still registered, but no longer at the path `open` resolved (see `revalidate_open`).
    Moved,
    Git(String),
}

/// `open`'s question: a registered linked worktree of exactly this branch whose directory exists.
pub fn open_target(main_repo: &Path, branch: &str) -> Result<String, Refusal> {
    match find(&list(main_repo).map_err(Refusal::Git)?, branch) {
        Found::Missing => Err(Refusal::NotFound),
        Found::Main => Err(Refusal::MainCheckout),
        Found::Linked(p) if !Path::new(&p).is_dir() => Err(Refusal::DirMissing(p)),
        Found::Linked(p) => Ok(p),
    }
}

/// Make the worktree for `branch` (new branch, or the existing one) and return its real path plus
/// git's own output. Every refusal happens before `git worktree add` runs; nothing is overwritten.
pub fn create(main_repo: &Path, branch: &str) -> Result<(String, String), Refusal> {
    // check-ref-format --branch also expands `@{-1}`; a name it rewrites is not the name given.
    let ok = run(main_repo, &["check-ref-format", "--branch", branch], T);
    if branch.is_empty() || branch.starts_with('-') || ok.code != 0 || ok.out != branch {
        let why = if ok.err.is_empty() { format!("'{branch}' is not a valid branch name") } else { ok.err };
        return Err(Refusal::InvalidName(why));
    }
    let entries = list(main_repo).map_err(Refusal::Git)?;
    match find(&entries, branch) {
        Found::Linked(p) => return Err(Refusal::Registered(p)),
        Found::Main => return Err(Refusal::MainCheckout),
        Found::Missing => {}
    }
    let path = landing_path(&main_repo.to_string_lossy(), branch);
    // lstat: a dangling symlink there is as much in the way as a directory.
    if std::fs::symlink_metadata(&path).is_ok() {
        let holder = std::fs::canonicalize(&path)
            .ok()
            .and_then(|real| entries.iter().find(|e| std::fs::canonicalize(&e.path).ok().as_ref() == Some(&real)));
        return Err(match holder {
            Some(e) => Refusal::PathTaken(path, e.branch.clone()),
            None => Refusal::PathExists(path),
        });
    }
    let have = run(main_repo, &["show-ref", "--verify", "--quiet", &format!("refs/heads/{branch}")], T).code == 0;
    let add: Vec<&str> =
        if have { vec!["worktree", "add", &path, branch] } else { vec!["worktree", "add", &path, "-b", branch] };
    let r = run(main_repo, &add, T);
    if r.code != 0 {
        return Err(Refusal::Git(if r.err.is_empty() { "git worktree add failed".into() } else { r.err }));
    }
    Ok((canon(&path),format!("{}\n{}", r.out, r.err).trim().to_string()))
}

/// Resolves `/tmp` against `/private/tmp`; a path that no longer exists compares as written.
pub fn canon(p: &str) -> String {
    std::fs::canonicalize(p).map(|c| c.to_string_lossy().into_owned()).unwrap_or_else(|_| p.to_string())
}

#[derive(Debug, PartialEq, Eq)]
pub struct Opened {
    /// Canonical path of the worktree.
    pub path: String,
    /// Whether this call made it.
    pub created: bool,
}

/// `tally claude -w` (and `open` when `open_only`): reuse the branch's worktree, else make one.
/// `open_only` never creates, and refuses a registered worktree whose directory is gone, which `-w`
/// has always let the chdir report. A create that lost the race to another creator reuses theirs.
pub fn open_or_create(main_repo: &Path, branch: &str, open_only: bool) -> Result<Opened, Refusal> {
    open_or_create_with(main_repo, branch, open_only, || create(main_repo, branch))
}

/// `open_or_create` with the creation injected, so a creator that won the race can be simulated.
pub fn open_or_create_with(
    main_repo: &Path,
    branch: &str,
    open_only: bool,
    make: impl FnOnce() -> Result<(String, String), Refusal>,
) -> Result<Opened, Refusal> {
    let reuse = |path: String| Ok(Opened { path: canon(&path), created: false });
    match open_target(main_repo, branch) {
        Ok(path) => return reuse(path),
        Err(Refusal::DirMissing(path)) if !open_only => return reuse(path),
        Err(Refusal::NotFound) if !open_only => {}
        Err(e) => return Err(e),
    }
    match make() {
        Ok((path, _)) => Ok(Opened { path: canon(&path), created: true }),
        Err(Refusal::Registered(path)) => reuse(path),
        Err(e) => Err(e),
    }
}

/// Asked after the setup hook ran user code: `open` enters only what is still registered at the
/// same path (`expected`, canonical) with its directory in place; never creates anything instead.
pub fn revalidate_open(main_repo: &Path, branch: &str, expected: &str) -> Result<(), Refusal> {
    let now = open_target(main_repo, branch)?;
    if canon(&now) == expected { Ok(()) } else { Err(Refusal::Moved) }
}

/// What `tally worktree remove` may pick from: linked worktrees (the main checkout is told by
/// position, entry 0) that sit on a branch.
pub fn removable_entries(entries: &[Entry]) -> Vec<Entry> {
    entries.iter().skip(1).filter(|e| e.branch.is_some()).cloned().collect()
}

#[derive(Debug, PartialEq, Eq)]
pub enum TargetRefusal {
    /// No entry is on this branch; `available` names the removable ones.
    NoWorktree { available: Vec<String> },
    MainCheckout,
}

/// The worktree `tally worktree remove <branch>` means: exactly that branch, never the main checkout.
pub fn remove_target(entries: &[Entry], branch: &str) -> Result<Entry, TargetRefusal> {
    match entries.iter().position(|e| e.branch.as_deref() == Some(branch)) {
        None => Err(TargetRefusal::NoWorktree {
            available: removable_entries(entries).into_iter().filter_map(|e| e.branch).collect(),
        }),
        Some(0) => Err(TargetRefusal::MainCheckout),
        Some(i) => Ok(entries[i].clone()),
    }
}
