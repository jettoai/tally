//! `release-snapshot ROOT TAG SOURCE BASE`: the public repo gets one commit per release. Its tree is SOURCE's tree and its
//! only parent is BASE, the commit public main stands on, so a push is a fast-forward and carries none of the private
//! history. The private side keeps the mapping in `refs/tally/source/TAG` (SOURCE); release notes find their base there.
//! Prints the snapshot sha. Exit: 0 made, 1 refused or a tool failed.
//!
//! BASE must be something this source builds on, or the push would overwrite what public main has gained since (a merged
//! external PR): either an ancestor of SOURCE (first snapshot), or the snapshot of an earlier release whose source SOURCE
//! contains. TAG and the source ref must be new: a rerun deletes both first (the release script says how).
use crate::relnotes::{git, SOURCE_REFS};
use std::process::Command;

const ZERO: &str = "0000000000000000000000000000000000000000";

fn is_sha(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn ref_exists(root: &str, name: &str) -> bool {
    git(root, &["rev-parse", "--verify", "--quiet", name]).is_ok()
}

/// rc 0 yes, rc 1 no, anything else (bad object, no git) is an error, never a "no".
fn is_ancestor(root: &str, a: &str, b: &str) -> Result<bool, String> {
    let out = Command::new("git").args(["-C", root, "merge-base", "--is-ancestor", a, b]).output().map_err(|e| format!("cannot run git: {e}"))?;
    match out.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err(format!("git merge-base --is-ancestor {a} {b} failed ({}): {}", out.status, String::from_utf8_lossy(&out.stderr).trim())),
    }
}

/// Does SOURCE build on BASE? (see the module doc)
fn builds_on(root: &str, source: &str, base: &str) -> Result<bool, String> {
    if is_ancestor(root, base, source)? {
        return Ok(true);
    }
    for tag in git(root, &["tag", "--points-at", base, "--list", "v[0-9]*"])?.lines() {
        let src = format!("{SOURCE_REFS}{tag}");
        if ref_exists(root, &src) && is_ancestor(root, &src, source)? {
            return Ok(true);
        }
    }
    Ok(false)
}

pub fn release_snapshot(root: &str, tag: &str, source: &str, base: &str) -> Result<String, String> {
    if !is_sha(source) || !is_sha(base) {
        return Err(format!("SOURCE and BASE must be full 40 hex shas (got '{source}', '{base}')"));
    }
    if !tag.starts_with('v') || tag.len() < 2 || !tag.bytes().all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b)) {
        return Err(format!("TAG must look like v0.85.151 (got '{tag}')"));
    }
    if git(root, &["rev-parse", "HEAD"])?.trim() != source {
        return Err("SOURCE is not the checked-out HEAD".into());
    }
    let src_ref = format!("{SOURCE_REFS}{tag}");
    if ref_exists(root, &format!("refs/tags/{tag}")) || ref_exists(root, &src_ref) {
        return Err(format!("{tag} already exists here (tag or {src_ref}); delete both before a rerun"));
    }
    git(root, &["cat-file", "-e", &format!("{base}^{{commit}}")]).map_err(|e| format!("BASE is not a commit in this repo: {e}"))?;
    if !builds_on(root, source, base)? {
        return Err(format!("public main ({base}) has commits this source does not carry; integrate them first"));
    }
    let snap = git(root, &["-c", "commit.gpgsign=false", "commit-tree", &format!("{source}^{{tree}}"), "-p", base, "-m", &format!("release: {tag}")])?.trim().to_string();
    let tree = |c: &str| git(root, &["rev-parse", &format!("{c}^{{tree}}")]).map(|t| t.trim().to_string());
    if tree(&snap)? != tree(source)? || git(root, &["rev-list", "--parents", "-n", "1", &snap])?.trim() != format!("{snap} {base}") {
        return Err(format!("snapshot {snap} does not have SOURCE's tree and BASE as its only parent"));
    }
    git(root, &["update-ref", &src_ref, source, ZERO])?;
    if let Err(e) = git(root, &["tag", tag, &snap]) {
        let _ = git(root, &["update-ref", "-d", &src_ref, source]);
        return Err(e);
    }
    Ok(snap)
}
