//! #34: a Codex that was upgraded under a window reopens that window, through a real relay and the real gate.
//! The fixture (tests/supervisor/codeximagereplaceptychecks.swift, a mode of the Swift test binary) starts a
//! stand-in codex (a copy of that binary) from `<prefix>/bin/codex` and asks the gate three times per step;
//! this driver owns the cask layout under the prefix, swaps the release behind the entry between steps, and
//! holds the answers, written out here and not computed by the code under test:
//!
//!   step 0  nothing changed                         no, no, no
//!   step 1  the old release deleted, entry dangles  no, no, no   (a gone baseline file is no reason to act)
//!   step 2  a new release WITHOUT its helper        no, no, no   (half installed)
//!   step 3  the helper becomes executable           no, YES, no  (two samples agree; then the one attempt is spent)
//!   step 4  a person types, a third release lands   no, no, no   (a complete new package never reopens a window somebody is using)
//!
//! The YES answer must be a reopen of an empty window on the same account: `--new`, the window's options, and
//! `-c check_for_update_on_startup=false` last.
use crate::{drain, Child};
use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::Path;
use std::time::Duration;

const LAST_STEP: usize = 4;
/// Per step, the three answers: whether the gate returned a reopen.
const EXPECTED: [[bool; 3]; LAST_STEP + 1] = [[false; 3], [false; 3], [false; 3], [false, true, false], [false; 3]];

fn touch(path: &Path) {
    fs::write(path, b"").expect("marker file");
}

fn install(root: &Path, exe: &str, version: &str, helper: bool) {
    let bin = root.join("Caskroom/codex").join(version).join("bin");
    fs::create_dir_all(&bin).expect("release folder");
    fs::copy(exe, bin.join("codex")).expect("copy the stand-in codex");
    if helper {
        make_helper(&bin);
    }
}

/// The helper's name is Codex's, written out here (not read from the code under test).
fn make_helper(bin: &Path) {
    let path = bin.join("codex-code-mode-host");
    fs::write(&path, b"helper").expect("helper");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("helper mode");
}

fn point_entry(root: &Path, version: &str) {
    let next = root.join("bin/.next");
    let _ = fs::remove_file(&next);
    symlink(root.join("Caskroom/codex").join(version).join("bin/codex"), &next).expect("symlink");
    fs::rename(&next, root.join("bin/codex")).expect("repoint the entry");
}

/// `ASK <step> <index> yes|no ...` lines, as (step, index, rest).
fn asks(output: &[u8]) -> Vec<(usize, usize, String)> {
    String::from_utf8_lossy(output)
        .lines()
        .filter_map(|line| {
            let rest = line.trim().strip_prefix("ASK ")?;
            let mut words = rest.splitn(3, ' ');
            Some((words.next()?.parse().ok()?, words.next()?.parse().ok()?, words.next()?.to_string()))
        })
        .collect()
}

/// Returns the process exit code: 0 when every step answered as written above.
pub fn run(exe: &str) -> i32 {
    let root = fs::canonicalize(std::env::temp_dir()).expect("temp dir").join(format!("tally-image-replace-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(root.join("bin")).expect("prefix");
    install(&root, exe, "1.0", true);
    point_entry(&root, "1.0");
    let mut children = vec![Child::spawn(&[exe, "--codex-selfupdate-pty-fixture", &format!("image:{}", root.display())])];
    let mut next = 0;
    let mut typed: Option<Duration> = None;
    drain(&mut children, Duration::from_secs(90), |elapsed, all| {
        let text = String::from_utf8_lossy(&all[0].output);
        while next <= LAST_STEP && text.contains(&format!("STEP {next} READY")) {
            if next == 4 {
                // A person types into the window, and the relay is given time to see it before the third release lands.
                let at = *typed.get_or_insert_with(|| {
                    all[0].send(b"a");
                    elapsed
                });
                if elapsed < at + Duration::from_millis(800) {
                    break;
                }
            }
            match next {
                1 => fs::remove_dir_all(root.join("Caskroom/codex/1.0")).expect("delete the old release"),
                2 => {
                    install(&root, exe, "2.0", false);
                    point_entry(&root, "2.0");
                }
                3 => make_helper(&root.join("Caskroom/codex/2.0/bin")),
                4 => {
                    install(&root, exe, "3.0", true);
                    point_entry(&root, "3.0");
                }
                _ => {}
            }
            touch(&root.join(format!("go-{next}")));
            next += 1;
        }
        if next > LAST_STEP && text.contains(&format!("STEP {} READY", LAST_STEP + 1)) {
            touch(&root.join("done"));
        }
    });
    let child = &mut children[0];
    let mut failures: Vec<String> = Vec::new();
    if child.open {
        failures.push("the fixture was still running at the deadline".into());
    } else if child.wait() != 0 {
        failures.push("the fixture exited non-zero".into());
    }
    let answers = asks(&child.output);
    let ended = String::from_utf8_lossy(&child.output).contains("END");
    if !ended {
        failures.push("the fixture never reached its END line".into());
    }
    for (step, expected) in EXPECTED.iter().enumerate() {
        for (index, want) in expected.iter().enumerate() {
            let found: Vec<&String> = answers.iter().filter(|(s, i, _)| *s == step && *i == index).map(|(_, _, rest)| rest).collect();
            let [got] = found.as_slice() else {
                failures.push(format!("step {step} ask {index}: {} answers", found.len()));
                continue;
            };
            if got.starts_with("yes") != *want {
                failures.push(format!("step {step} ask {index}: expected reopen={want}, got {got:?}"));
            } else if *want {
                failures.extend(check_reopen(got));
            }
        }
    }
    drop(children);
    let _ = fs::remove_dir_all(&root);
    if failures.is_empty() {
        println!("PASS: a Codex replaced under a running window reopens it once, only when the new package is complete and two looks agree");
        0
    } else {
        for why in &failures {
            println!("FAIL: image replacement: {why}");
        }
        1
    }
}

/// The reopen's shape: an image replacement aimed at a replaced file, an empty window reopened on its own
/// account with its own options and the update check switched off last.
fn check_reopen(answer: &str) -> Vec<String> {
    let mut failures = Vec::new();
    let field = |name: &str| answer.split(' ').find_map(|w| w.strip_prefix(name)).unwrap_or("");
    if !field("target=").starts_with("codex-image:") {
        failures.push(format!("the target does not name a replaced image: {answer:?}"));
    }
    if field("image=") != "true" {
        failures.push(format!("the reopen is not marked as a Codex upgrade: {answer:?}"));
    }
    let argv: Vec<&str> = field("argv=").split('|').collect();
    let head_ok = argv.len() == 9 && argv[..3] == ["tally", "codex", "--account"] && !argv[3].is_empty();
    if !head_ok || argv[4..] != ["--new", "-m", "x", "-c", "check_for_update_on_startup=false"] {
        failures.push(format!("unexpected vector {argv:?}"));
    }
    failures
}
