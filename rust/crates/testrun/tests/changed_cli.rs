//! The real binary against a small git fixture: argument errors, the remote-job base requirement,
//! and the one-at-a-time notice for the overlay suites.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn fixture(tag: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("tally-testrun-cli.{}.{tag}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(root.join("tests")).unwrap();
    for (rel, body) in [("overlay/tests/run-timing-tests.sh", "#!/bin/bash\necho timing-stub ran\n# reads Tally/P.swift\n"), ("Tally/P.swift", "p\n")] {
        let p = root.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, body).unwrap();
    }
    fs::set_permissions(root.join("overlay/tests/run-timing-tests.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    for args in [&["init", "-q", "-b", "main"][..], &["add", "-A"], &["commit", "-q", "-m", "base"]] {
        let ok = Command::new("git").arg("-C").arg(&root).args(["-c", "user.name=t", "-c", "user.email=t@t"]).args(args).status().unwrap().success();
        assert!(ok);
    }
    root
}

fn run(root: &Path, args: &[&str], remote_job: bool) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_tally-testrun"));
    c.arg("--root").arg(root).args(args).env_remove("TALLY_TEST_ALL").env_remove("TALLY_TEST_DIRS").env_remove("TALLY_POOL_JOB");
    // Keep the duration history out of the real home.
    c.env("XDG_CACHE_HOME", root.join("cache")).env("TMPDIR", root);
    if remote_job {
        c.env("TALLY_POOL_JOB", "1");
    }
    c.output().unwrap()
}

#[test]
fn two_positional_arguments_are_a_usage_error() {
    let root = fixture("usage");
    let out = run(&root, &["--changed", "a", "b"], false);
    assert_eq!(out.status.code(), Some(2), "{}", String::from_utf8_lossy(&out.stderr));
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn a_remote_job_without_a_base_fails_and_says_how_to_resend() {
    let root = fixture("remote");
    let out = run(&root, &["--changed"], true);
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{err}");
    assert!(err.contains("passed explicitly") && err.contains("--changed <base>"), "{err}");
    // With a base the same remote job proceeds.
    assert_eq!(run(&root, &["--changed", "HEAD", "--list"], true).status.code(), Some(0));
}

#[test]
fn selecting_an_overlay_suite_runs_one_at_a_time() {
    let root = fixture("one");
    fs::write(root.join("Tally/P.swift"), "edited\n").unwrap();
    let out = run(&root, &["--changed", "HEAD"], false);
    let text = String::from_utf8_lossy(&out.stdout);
    assert_eq!(out.status.code(), Some(0), "{text}{}", String::from_utf8_lossy(&out.stderr));
    assert!(text.contains("running one at a time") && text.contains("running 1 suites, 1 at a time"), "{text}");
}

#[test]
fn the_last_line_counts_what_did_not_run_even_when_nothing_ran() {
    let root = fixture("last");
    let out = run(&root, &["--changed", "HEAD"], false); // no change: zero suites, rc 0
    let text = String::from_utf8_lossy(&out.stdout);
    assert_eq!(out.status.code(), Some(0), "{text}");
    assert_eq!(text.lines().last(), Some("1 suites did not run (indirect 0, no link found 1); only the integrator's full run before commit covers them."), "{text}");
    fs::write(root.join("Tally/P.swift"), "edited\n").unwrap();
    let out = run(&root, &["--changed", "HEAD", "--list"], false); // the one suite is selected: nothing left over
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.lines().last().is_some_and(|l| l.starts_with("0 suites did not run (indirect 0, no link found 0)")), "{text}");
    fs::write(root.join("project.yml"), "x\n").unwrap(); // a shared file runs everything: no such line
    let text = String::from_utf8_lossy(&run(&root, &["--changed", "HEAD", "--list"], false).stdout).into_owned();
    assert!(!text.contains("did not run") && text.contains("run 1/1; every suite runs"), "{text}");
}
