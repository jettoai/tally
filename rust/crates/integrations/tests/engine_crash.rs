#![cfg(unix)]
//! A run killed for real. The engine runs in a child (this test binary re-run with
//! `ENGINE_CRASH_CHILD`); at the named checkpoint the child prints a ready line and stops, the
//! parent sees the line and only then sends SIGKILL, checks the child died of that signal, reads
//! the receipt off the disk and resumes in-process. Nothing here returns early to fake a kill.
use serde_json::{json, Value};
use std::cell::RefCell;
use std::collections::HashMap;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;
use tally_integrations::engine::{execute, plan, resume, Checkpoint, Error, Options, Scope};
use tally_integrations::receipt::legacy::import_legacy;
use tally_integrations::receipt::schema::{new_uuid, Edition, Phase, State};
use tally_integrations::receipt::{store, Env};

const DEADLINE: Duration = Duration::from_secs(30);
const COMPLETION: &str = "#compdef tally\n# tally-completion\n";

fn env_for(home: &Path) -> Env {
    Env::new(home.to_path_buf(), "com.jetto.tally", Edition::Free, 1_796_601_600, "9.9.9")
}

fn tally_link(destination: &Path) -> bool {
    destination.to_string_lossy().contains("Tally.app")
}

/// Runs in the child only; a plain run of the suite passes through it.
#[test]
fn crash_child() {
    let Ok(spec) = std::env::var("ENGINE_CRASH_CHILD") else { return };
    let (home, point) = spec.split_once('|').unwrap();
    let (env, seen) = (env_for(Path::new(home)), RefCell::new(HashMap::<&str, u32>::new()));
    let hook = |cp: Checkpoint| {
        let (name, nth) = match cp {
            Checkpoint::Planned => ("planned", None),
            Checkpoint::Closing => ("closing", None),
            Checkpoint::Removing(_) => ("removing", Some(())),
            Checkpoint::Applied(_) => ("applied", Some(())),
            Checkpoint::Settled(_) => ("settled", Some(())),
        };
        let n = *seen.borrow_mut().entry(name).and_modify(|n| *n += 1).or_insert(1);
        let tag = if nth.is_some() { format!("{name}#{n}") } else { name.to_string() };
        if tag == point {
            println!("ENGINE-READY {tag}");
            let _ = std::io::stdout().flush();
            // Wait for the SIGKILL. Not on stdin: an early EOF would let the run go on past the checkpoint.
            loop {
                std::thread::sleep(Duration::from_secs(1));
            }
        }
    };
    let mut opts = Options::new(&tally_link);
    opts.checkpoint = &hook;
    let p = plan(&env, &Scope::default()).unwrap();
    let _ = execute(&env, &p, &opts);
}

struct Tree {
    home: PathBuf,
    env: Env,
    skill: PathBuf,
    c1: PathBuf,
    c2: PathBuf,
    manifest_before: Vec<u8>,
}

/// Three files owned by Tally, named in a real old manifest and imported into the receipt. Run
/// order is the skill, then the two completion files.
fn tree(name: &str) -> Tree {
    let dir = std::env::temp_dir().join(format!("tally-engine-crash-{name}-{}", new_uuid()));
    fs::create_dir_all(dir.join(".tally")).unwrap();
    let home = fs::canonicalize(&dir).unwrap();
    let put = |rel: &str, text: &str| {
        let p = home.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, text).unwrap();
        p
    };
    let skill = put("a/.claude/skills/tally-skill/SKILL.md", "tally-skill v3\n");
    let (c1, c2) = (put("z1/_tally", COMPLETION), put("z2/_tally", COMPLETION));
    let entry = |paths: Vec<&Path>| json!({"paths": paths, "installedAt": "t", "appVersion": "1"});
    let manifest = json!({"claudeSkill": entry(vec![&skill]), "cliCompletion": entry(vec![&c1, &c2])});
    let manifest_before = serde_json::to_vec_pretty(&manifest).unwrap();
    fs::write(home.join(".tally/manifest.json"), &manifest_before).unwrap();
    let env = env_for(&home);
    import_legacy(&env).unwrap();
    Tree { home, env, skill, c1, c2, manifest_before }
}

struct Killed(Child);

impl Drop for Killed {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Starts the engine in a child, waits until it says it is at `point`, then kills it with SIGKILL.
fn kill_at(t: &Tree, point: &str) {
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "crash_child", "--nocapture", "--test-threads=1"])
        .env("ENGINE_CRASH_CHILD", format!("{}|{point}", t.home.display()))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let out = child.stdout.take().unwrap();
    let mut guard = Killed(child);
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(out).lines().map_while(Result::ok) {
            if line.contains("ENGINE-READY ") {
                let _ = tx.send(line);
            }
        }
    });
    let line = rx.recv_timeout(DEADLINE).expect("the child never reached the checkpoint");
    assert!(line.ends_with(point), "{line}");
    guard.0.kill().unwrap();
    let status = guard.0.wait().unwrap();
    assert_eq!(status.signal(), Some(9), "the child must die of SIGKILL, not exit: {status:?}");
}

fn state(t: &Tree, file: &Path) -> (State, u32) {
    let r = store::load(&t.env.tally_dir, 0).unwrap();
    let item = r.items.iter().find(|i| Path::new(&i.target) == file).expect("item in receipt");
    (item.state, item.attempts)
}

fn phase(t: &Tree) -> Phase {
    store::load(&t.env.tally_dir, 0).unwrap().journal.unwrap().phase
}

fn resumed(t: &Tree) -> tally_integrations::engine::Report {
    resume(&t.env, &Options::new(&tally_link)).unwrap()
}

#[test]
fn killed_with_the_batch_written_nothing_was_touched_and_resume_runs_all_of_it() {
    let t = tree("planned");
    kill_at(&t, "planned");
    assert_eq!(phase(&t), Phase::Planned);
    for f in [&t.skill, &t.c1, &t.c2] {
        assert!(f.exists());
        assert_eq!(state(&t, f), (State::Installed, 0));
    }
    let report = resumed(&t);
    assert!(report.items.len() == 3 && report.items.iter().all(|(_, s)| *s == State::Removed), "{report:?}");
    for f in [&t.skill, &t.c1, &t.c2] {
        assert!(!f.exists());
        assert_eq!(state(&t, f), (State::Removed, 1));
    }
    assert_eq!(phase(&t), Phase::Done);
}

#[test]
fn killed_after_the_first_item_resume_continues_with_the_second_and_never_replays_the_first() {
    let t = tree("settled");
    kill_at(&t, "settled#1");
    assert_eq!(state(&t, &t.skill), (State::Removed, 1));
    assert_eq!((state(&t, &t.c1), state(&t, &t.c2)), ((State::Installed, 0), (State::Installed, 0)));
    assert!(t.c1.exists() && t.c2.exists());
    assert_eq!(phase(&t), Phase::Executing);
    // A new batch cannot start over an open one.
    let p = plan(&t.env, &Scope::default()).unwrap();
    assert!(matches!(execute(&t.env, &p, &Options::new(&tally_link)), Err(Error::BatchInFlight)));
    let report = resumed(&t);
    assert!(report.complete, "{report:?}");
    // The settled item was not run again: still `removed`, still one attempt (a replay would say
    // `absent` and count two).
    assert_eq!(state(&t, &t.skill), (State::Removed, 1));
    assert_eq!((state(&t, &t.c1), state(&t, &t.c2)), ((State::Removed, 1), (State::Removed, 1)));
    assert_eq!(phase(&t), Phase::Done);
}

#[test]
fn killed_after_the_file_changed_but_before_the_result_was_written_the_item_is_repeated_and_reads_absent() {
    let t = tree("applied");
    kill_at(&t, "applied#2");
    assert!(!t.c1.exists(), "the operation had run");
    assert_eq!(state(&t, &t.c1), (State::Removing, 1), "the receipt says it was in the middle of it");
    assert_eq!(state(&t, &t.skill), (State::Removed, 1));
    assert_eq!(state(&t, &t.c2), (State::Installed, 0));
    resumed(&t);
    assert_eq!(state(&t, &t.c1), (State::Absent, 2), "repeated, found the work done");
    assert_eq!(state(&t, &t.c2), (State::Removed, 1));
    assert_eq!(state(&t, &t.skill), (State::Removed, 1));
}

#[test]
fn killed_with_removing_written_but_the_operation_not_run_the_file_is_still_there_and_goes_on_resume() {
    let t = tree("removing");
    kill_at(&t, "removing#1");
    assert!(t.skill.exists(), "the operation had not run");
    assert_eq!(state(&t, &t.skill), (State::Removing, 1), "`removing` and the attempt were on disk before the work");
    resumed(&t);
    assert!(!t.skill.exists());
    assert_eq!(state(&t, &t.skill), (State::Removed, 2));
}

#[test]
fn killed_with_every_item_settled_but_the_manifest_not_projected_resume_projects_without_replaying() {
    let t = tree("closing");
    kill_at(&t, "closing");
    for f in [&t.skill, &t.c1, &t.c2] {
        assert_eq!(state(&t, f), (State::Removed, 1));
    }
    assert_eq!(fs::read(t.home.join(".tally/manifest.json")).unwrap(), t.manifest_before, "not projected yet");
    assert_eq!(phase(&t), Phase::Executing);
    resumed(&t);
    for f in [&t.skill, &t.c1, &t.c2] {
        assert_eq!(state(&t, f), (State::Removed, 1), "nothing was run again");
    }
    assert_eq!(phase(&t), Phase::Done);
    // The projection writes through Foundation's ordering, which only macOS has.
    if cfg!(target_os = "macos") {
        let after: Value = serde_json::from_slice(&fs::read(t.home.join(".tally/manifest.json")).unwrap()).unwrap();
        assert_eq!(after, json!({}), "every path left the old manifest");
    }
}
