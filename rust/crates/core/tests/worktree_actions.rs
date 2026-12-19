//! `tally worktree create|open` and the registry reading behind `-w`, with real git. Expected
//! values are written out (paths, refusal kinds), not derived from the code under test.
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use tally_core::git::worktree_actions::{
    create, find, landing_path, list, open_or_create, open_or_create_with, open_target, parse_z, remove_target, removable_entries,
    revalidate_open, Found, Opened, Refusal, TargetRefusal,
};

static N: AtomicUsize = AtomicUsize::new(0);

struct Fix {
    dir: PathBuf,
    main: PathBuf,
}
impl Drop for Fix {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn git(cwd: &Path, a: &[&str]) -> String {
    let o = Command::new("/usr/bin/git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .args(["-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"])
        .args(a)
        .current_dir(cwd)
        .output()
        .unwrap();
    assert!(o.status.success(), "git {a:?}: {}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8_lossy(&o.stdout).into_owned()
}

/// A repo named `name` (which may hold a space or non-ASCII) with one commit.
fn fix_named(name: &str) -> Fix {
    let dir = PathBuf::from(format!("/private/tmp/tally-wtact-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
    let main = dir.join(name);
    std::fs::create_dir_all(&main).unwrap();
    git(&main, &["init", "-q"]);
    git(&main, &["commit", "-q", "--allow-empty", "-m", "x"]);
    Fix { dir, main }
}
fn fix() -> Fix {
    fix_named("repo")
}
fn worktree_rows(f: &Fix) -> usize {
    git(&f.main, &["worktree", "list", "--porcelain"]).lines().filter(|l| l.starts_with("worktree ")).count()
}
fn real(p: &Path) -> String {
    std::fs::canonicalize(p).unwrap().to_string_lossy().into_owned()
}
fn sibling(f: &Fix, suffix: &str) -> PathBuf {
    let m = PathBuf::from(real(&f.main));
    PathBuf::from(format!("{}-{suffix}", m.display()))
}

#[test]
fn create_makes_the_sibling_worktree_on_a_new_branch() {
    let f = fix();
    let (path, _) = create(&f.main, "feat/x").unwrap();
    assert_eq!(path, format!("{}-feat-x", real(&f.main)));
    assert_eq!(git(&sibling(&f, "feat-x"), &["branch", "--show-current"]).trim(), "feat/x");
    assert_eq!(worktree_rows(&f), 2);
}

#[test]
fn a_tag_of_the_same_name_is_not_a_branch() {
    let f = fix();
    git(&f.main, &["tag", "t1"]);
    create(&f.main, "t1").unwrap();
    assert_eq!(git(&sibling(&f, "t1"), &["branch", "--show-current"]).trim(), "t1");
}

#[test]
fn an_existing_branch_is_checked_out_not_recreated() {
    let f = fix();
    git(&f.main, &["branch", "old"]);
    let before = git(&f.main, &["rev-parse", "old"]);
    create(&f.main, "old").unwrap();
    assert_eq!(git(&f.main, &["rev-parse", "old"]), before);
    assert_eq!(git(&sibling(&f, "old"), &["branch", "--show-current"]).trim(), "old");
}

#[test]
fn a_space_and_unicode_in_the_repo_path_survive() {
    let f = fix_named("my repo é");
    let (path, _) = create(&f.main, "feat").unwrap();
    assert_eq!(path, format!("{}-feat", real(&f.main)));
    assert!(path.contains("my repo é-feat"));
    assert_eq!(find(&list(&f.main).unwrap(), "feat"), Found::Linked(path));
}

#[test]
fn a_path_with_a_newline_is_one_path() {
    let f = fix();
    let odd = f.dir.join("odd\nname");
    git(&f.main, &["worktree", "add", "-q", "-b", "nl", odd.to_str().unwrap()]);
    let entries = list(&f.main).unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[1].path, real(&odd));
    assert_eq!(find(&entries, "nl"), Found::Linked(real(&odd)));
    assert_eq!(open_target(&f.main, "nl"), Ok(real(&odd)));
}

#[test]
fn parse_z_reads_nul_records_and_locked_and_detached() {
    let raw = b"worktree /a\0HEAD 1\0branch refs/heads/main\0\0worktree /b\0HEAD 2\0detached\0locked why\0\0worktree /c\0HEAD 3\0branch refs/tags/odd\0\0";
    let e = parse_z(raw);
    assert_eq!(e.len(), 3);
    assert_eq!((e[0].branch.as_deref(), e[0].locked), (Some("main"), false));
    assert_eq!((e[1].branch.clone(), e[1].locked), (None, true));
    assert_eq!(e[2].branch, None);
}

#[test]
fn find_matches_the_whole_branch_name_and_the_main_by_position() {
    let f = fix();
    create(&f.main, "feat/x").unwrap();
    let entries = list(&f.main).unwrap();
    assert_eq!(find(&entries, "x"), Found::Missing);
    assert_eq!(find(&entries, "feat"), Found::Missing);
    assert!(matches!(find(&entries, "feat/x"), Found::Linked(_)));
    assert_eq!(find(&entries, "main"), Found::Main);
}

#[test]
fn a_detached_worktree_is_found_by_no_branch() {
    let f = fix();
    git(&f.main, &["worktree", "add", "-q", "--detach", sibling(&f, "d").to_str().unwrap()]);
    let entries = list(&f.main).unwrap();
    assert_eq!(entries[1].branch, None);
    assert_eq!(find(&entries, "d"), Found::Missing);
}

#[test]
fn create_refuses_a_branch_that_already_has_a_worktree_and_changes_nothing() {
    let f = fix();
    let (path, _) = create(&f.main, "feat").unwrap();
    assert_eq!(create(&f.main, "feat"), Err(Refusal::Registered(path)));
    assert_eq!(worktree_rows(&f), 2);
}

#[test]
fn create_refuses_the_main_checkout_branch() {
    let f = fix();
    assert_eq!(create(&f.main, "main"), Err(Refusal::MainCheckout));
    assert_eq!(worktree_rows(&f), 1);
}

#[test]
fn an_unregistered_directory_in_the_way_is_left_alone() {
    let f = fix();
    let spot = sibling(&f, "feat");
    std::fs::create_dir_all(&spot).unwrap();
    std::fs::write(spot.join("keep.txt"), "k").unwrap();
    assert_eq!(create(&f.main, "feat"), Err(Refusal::PathExists(spot.to_string_lossy().into_owned())));
    assert!(spot.join("keep.txt").exists());
    assert_eq!(worktree_rows(&f), 1);
    assert!(git(&f.main, &["branch", "--list", "feat"]).is_empty());
}

#[test]
fn a_dangling_symlink_in_the_way_is_an_existing_path() {
    let f = fix();
    let spot = sibling(&f, "feat");
    std::os::unix::fs::symlink("/nonexistent/tally", &spot).unwrap();
    assert!(matches!(create(&f.main, "feat"), Err(Refusal::PathExists(_))));
    assert_eq!(worktree_rows(&f), 1);
}

#[test]
fn feat_slash_x_and_feat_dash_x_do_not_overwrite_each_other() {
    let f = fix();
    let (first, _) = create(&f.main, "feat/x").unwrap();
    let r = create(&f.main, "feat-x");
    assert_eq!(r, Err(Refusal::PathTaken(landing_path(&real(&f.main), "feat-x"), Some("feat/x".into()))));
    assert_eq!(worktree_rows(&f), 2);
    assert!(git(&f.main, &["branch", "--list", "feat-x"]).is_empty());
    assert_eq!(find(&list(&f.main).unwrap(), "feat/x"), Found::Linked(first));
}

#[test]
fn names_git_would_not_take_are_refused_before_anything_runs() {
    let f = fix();
    for bad in ["-x", "--detach", "a..b", "@{-1}", "", "sp ace", "x.lock", "a~b"] {
        assert!(matches!(create(&f.main, bad), Err(Refusal::InvalidName(_))), "{bad:?}");
    }
    assert_eq!(worktree_rows(&f), 1);
    assert_eq!(git(&f.main, &["branch", "--list"]).lines().count(), 1);
}

#[test]
fn open_target_needs_a_registered_branch_and_its_directory() {
    let f = fix();
    assert_eq!(open_target(&f.main, "nope"), Err(Refusal::NotFound));
    assert_eq!(open_target(&f.main, "main"), Err(Refusal::MainCheckout));
    let (path, _) = create(&f.main, "feat").unwrap();
    std::fs::write(Path::new(&path).join("untracked.txt"), "u").unwrap();
    assert_eq!(open_target(&f.main, "feat"), Ok(path.clone()));
    std::fs::rename(&path, format!("{path}-moved")).unwrap();
    assert_eq!(open_target(&f.main, "feat"), Err(Refusal::DirMissing(path)));
    assert_eq!(worktree_rows(&f), 2);
}

#[test]
fn a_submodule_gets_its_worktree_next_to_the_submodule() {
    let f = fix();
    let sup = f.dir.join("super");
    std::fs::create_dir_all(&sup).unwrap();
    git(&sup, &["init", "-q"]);
    git(&sup, &["submodule", "add", "-q", f.main.to_str().unwrap(), "sub"]);
    let sub = sup.join("sub");
    let (path, _) = create(&sub, "feat").unwrap();
    assert_eq!(path, format!("{}-feat", real(&sub)));
    let entries = list(&sub).unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(find(&entries, "feat"), Found::Linked(path.clone()));
    assert_eq!(open_target(&sub, "feat"), Ok(path));
}

#[test]
fn open_or_create_reuses_makes_and_never_makes_for_open() {
    let f = fix();
    let landing = format!("{}-feat", real(&f.main));
    // `open` of a branch with no worktree creates nothing.
    assert_eq!(open_or_create(&f.main, "feat", true), Err(Refusal::NotFound));
    assert_eq!(worktree_rows(&f), 1);
    assert_eq!(open_or_create(&f.main, "feat", false), Ok(Opened { path: landing.clone(), created: true }));
    assert_eq!(open_or_create(&f.main, "feat", false), Ok(Opened { path: landing.clone(), created: false }));
    assert_eq!(open_or_create(&f.main, "feat", true), Ok(Opened { path: landing, created: false }));
    assert_eq!(open_or_create(&f.main, "main", false), Err(Refusal::MainCheckout));
    assert_eq!(worktree_rows(&f), 2);
}

#[test]
fn open_or_create_missing_directory_and_detached_and_lost_race() {
    let f = fix();
    let (path, _) = create(&f.main, "feat").unwrap();
    std::fs::rename(&path, format!("{path}-moved")).unwrap();
    assert_eq!(open_or_create(&f.main, "feat", true), Err(Refusal::DirMissing(path.clone())));
    assert_eq!(open_or_create(&f.main, "feat", false), Ok(Opened { path, created: false }));
    // A detached worktree sitting on the landing path is not a branch's: nothing is overwritten.
    let spot = sibling(&f, "d");
    git(&f.main, &["worktree", "add", "-q", "--detach", spot.to_str().unwrap()]);
    assert_eq!(open_or_create(&f.main, "d", false), Err(Refusal::PathTaken(spot.to_string_lossy().into_owned(), None)));
    // Someone else made it between the lookup and the create: theirs is reused, not made again.
    let lost = open_or_create_with(&f.main, "late", false, || Err(Refusal::Registered("/x/late".into())));
    assert_eq!(lost, Ok(Opened { path: "/x/late".into(), created: false }));
}

#[test]
fn revalidate_open_keeps_only_the_same_path_and_creates_nothing() {
    let f = fix();
    let (path, _) = create(&f.main, "feat").unwrap();
    assert_eq!(revalidate_open(&f.main, "feat", &path), Ok(()));
    let moved = format!("{path}-m");
    git(&f.main, &["worktree", "move", &path, &moved]);
    assert_eq!(revalidate_open(&f.main, "feat", &path), Err(Refusal::Moved));
    std::fs::remove_dir_all(&moved).unwrap();
    assert_eq!(revalidate_open(&f.main, "feat", &path), Err(Refusal::DirMissing(moved.clone())));
    git(&f.main, &["worktree", "prune"]);
    assert_eq!(revalidate_open(&f.main, "feat", &path), Err(Refusal::NotFound));
    assert_eq!(worktree_rows(&f), 1);
}

#[test]
fn remove_target_and_candidates_skip_the_main_checkout_and_detached() {
    let f = fix();
    create(&f.main, "feat").unwrap();
    git(&f.main, &["worktree", "add", "-q", "--detach", sibling(&f, "d").to_str().unwrap()]);
    let entries = list(&f.main).unwrap();
    let names: Vec<_> = removable_entries(&entries).into_iter().filter_map(|e| e.branch).collect();
    assert_eq!(names, ["feat"]);
    assert_eq!(remove_target(&entries, "main"), Err(TargetRefusal::MainCheckout));
    assert_eq!(remove_target(&entries, "nope"), Err(TargetRefusal::NoWorktree { available: vec!["feat".into()] }));
    assert_eq!(remove_target(&entries, "feat").unwrap().path, format!("{}-feat", real(&f.main)));
}
