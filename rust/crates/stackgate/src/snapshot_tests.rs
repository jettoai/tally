//! Tests of release-snapshot on real temporary git repos. Expected shas and trees are read back from git itself
//! (rev-parse, rev-list), never taken from the function's own return value.
use crate::snapshot::release_snapshot;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn g(root: &str, args: &[&str]) -> String {
    let out = Command::new("git").args(["-C", root]).args(args).output().unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn repo(name: &str) -> String {
    let d: PathBuf = std::env::temp_dir().join(format!("snapshot-test-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    let root = d.to_str().unwrap().to_string();
    g(&root, &["init", "-q", "-b", "main"]);
    for (k, v) in [("user.email", "t@example.com"), ("user.name", "t"), ("commit.gpgsign", "false")] {
        g(&root, &["config", k, v]);
    }
    root
}

fn commit(root: &str, file: &str, body: &str) -> String {
    fs::write(PathBuf::from(root).join(file), body).unwrap();
    g(root, &["add", "-A"]);
    g(root, &["commit", "-q", "-m", file]);
    g(root, &["rev-parse", "HEAD"])
}

fn missing(root: &str, name: &str) -> bool {
    !Command::new("git").args(["-C", root, "rev-parse", "--verify", "--quiet", name]).status().unwrap().success()
}

#[test]
fn a_snapshot_has_the_source_tree_and_only_the_base_as_parent_and_later_ones_chain() {
    let root = repo("ok");
    let base = commit(&root, "a.txt", "a");
    commit(&root, "b.txt", "b");
    let source = commit(&root, "c.txt", "c");
    let snap = release_snapshot(&root, "v0.0.2", &source, &base).unwrap();
    assert_eq!(g(&root, &["rev-parse", &format!("{snap}^{{tree}}")]), g(&root, &["rev-parse", "HEAD^{tree}"]));
    assert_eq!(g(&root, &["rev-list", "--parents", "-n", "1", &snap]), format!("{snap} {base}"));
    assert_eq!(g(&root, &["rev-list", "--count", &format!("{base}..{snap}")]), "1");
    assert_eq!(g(&root, &["rev-parse", "refs/tally/source/v0.0.2"]), source);
    assert_eq!(g(&root, &["rev-parse", "refs/tags/v0.0.2"]), snap);
    assert_eq!(g(&root, &["cat-file", "-t", "refs/tags/v0.0.2"]), "commit", "the tag is lightweight");
    assert_eq!(g(&root, &["rev-parse", "HEAD"]), source, "the working branch does not move");
    assert_eq!(g(&root, &["tag", "--merged", "HEAD"]), "", "the public tag is not in the private history");
    // the next release builds on the snapshot public main now stands on: its source carries the earlier source
    let next = commit(&root, "d.txt", "d");
    let snap2 = release_snapshot(&root, "v0.0.3", &next, &snap).unwrap();
    assert_eq!(g(&root, &["rev-list", "--parents", "-n", "1", &snap2]), format!("{snap2} {snap}"));
}

#[test]
fn a_base_the_source_does_not_build_on_is_refused_and_nothing_is_created() {
    let root = repo("base");
    let a = commit(&root, "a.txt", "a");
    let source = commit(&root, "b.txt", "b");
    // an external PR merged on the public side: a commit this history never had
    g(&root, &["checkout", "-q", "-b", "ext", &a]);
    let ext = commit(&root, "ext.txt", "ext");
    g(&root, &["checkout", "-q", "main"]);
    let e = release_snapshot(&root, "v0.0.2", &source, &ext).unwrap_err();
    assert!(e.contains("has commits this source does not carry"), "{e}");
    assert!(missing(&root, "refs/tags/v0.0.2") && missing(&root, "refs/tally/source/v0.0.2"));
    // a snapshot of another line: v0.0.2's source is on main, but this source forked before it
    let snap = release_snapshot(&root, "v0.0.2", &source, &a).unwrap();
    g(&root, &["checkout", "-q", "-b", "other", &a]);
    let other = commit(&root, "other.txt", "o");
    let e = release_snapshot(&root, "v0.0.3", &other, &snap).unwrap_err();
    assert!(e.contains("has commits this source does not carry"), "{e}");
    assert!(missing(&root, "refs/tags/v0.0.3") && missing(&root, "refs/tally/source/v0.0.3"));
    // a base that is not a commit of this repo at all
    let e = release_snapshot(&root, "v0.0.3", &other, &"1".repeat(40)).unwrap_err();
    assert!(e.contains("not a commit"), "{e}");
}

#[test]
fn an_existing_tag_or_source_ref_a_wrong_source_or_a_short_sha_is_refused() {
    let root = repo("exists");
    let base = commit(&root, "a.txt", "a");
    let source = commit(&root, "b.txt", "b");
    g(&root, &["tag", "v0.0.2", &base]);
    assert!(release_snapshot(&root, "v0.0.2", &source, &base).unwrap_err().contains("delete both before a rerun"));
    g(&root, &["tag", "-d", "v0.0.2"]);
    g(&root, &["update-ref", "refs/tally/source/v0.0.2", &base]);
    // refused up front (git's own "reference already exists" from update-ref would also say "already exists")
    let e = release_snapshot(&root, "v0.0.2", &source, &base).unwrap_err();
    assert!(e.contains("delete both before a rerun"), "{e}");
    assert_eq!(g(&root, &["rev-parse", "refs/tally/source/v0.0.2"]), base, "the existing ref is left alone");
    assert!(missing(&root, "refs/tags/v0.0.2"));
    assert!(release_snapshot(&root, "v0.0.3", &base, &base).unwrap_err().contains("not the checked-out HEAD"));
    assert!(release_snapshot(&root, "v0.0.3", &source[..39], &base).unwrap_err().contains("40 hex"));
    assert!(release_snapshot(&root, "main", &source, &base).unwrap_err().contains("TAG must look like"));
    assert!(missing(&root, "refs/tags/v0.0.3") && missing(&root, "refs/tally/source/v0.0.3"));
}
