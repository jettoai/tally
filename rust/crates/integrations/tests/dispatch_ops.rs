#![cfg(unix)]
//! The per-file entry points the engine dispatches to (package 7e): one result per file, only the
//! selected file touched, the old receipts retired last. Every "kept" assertion reads the file back
//! (bytes or parsed content), never only the returned value. The two old locks are taken by a real
//! second process: this test binary re-run with `LOCK_CHILD`, which prints a ready line first.
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;
use tally_integrations::ops::harness_io::{self, IoError};
use tally_integrations::ops::harness_tools::{self, engine::Tools};
use tally_integrations::ops::codex_hooks;
use tally_integrations::ops::owned_files::Outcome;
use tally_integrations::receipt::schema::new_uuid;

const DEADLINE: Duration = Duration::from_secs(20);

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-dispatch-{name}-{}", new_uuid()));
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(&dir).unwrap()
}

fn pretty(v: &Value) -> Vec<u8> {
    let mut out = serde_json::to_vec_pretty(v).unwrap();
    out.push(b'\n');
    out
}

fn parsed(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

// ---- second-process lock holder -------------------------------------------------------------

/// Runs in the child only; a plain run of the suite passes through it.
#[test]
fn lock_holder_child() {
    let Ok(spec) = std::env::var("LOCK_CHILD") else { return };
    let (kind, dir) = spec.split_once(':').unwrap();
    let _held: Box<dyn std::any::Any> = match kind {
        "codex" => Box::new(codex_hooks::lock(Path::new(dir), true).expect("child takes the Codex lock")),
        _ => Box::new(harness_io::lock(dir).expect("child takes the Harness lock")),
    };
    println!("LOCK-READY");
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
}

struct Holder(Child);

impl Drop for Holder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn spawn_holder(kind: &str, dir: &Path) -> Holder {
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "lock_holder_child", "--nocapture", "--test-threads=1"])
        .env("LOCK_CHILD", format!("{kind}:{}", dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let out = child.stdout.take().unwrap();
    let holder = Holder(child);
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(out).lines().map_while(Result::ok) {
            if line.contains("LOCK-READY") {
                let _ = tx.send(());
            }
        }
    });
    rx.recv_timeout(DEADLINE).expect("the child never reported the lock held");
    holder
}

// ---- Codex hooks ----------------------------------------------------------------------------

const CODEX_COMMAND: &str = "/usr/local/bin/tally codex-hook";

fn ours(timeout: i64) -> Value {
    json!({"matcher": "", "hooks": [{"type": "command", "command": CODEX_COMMAND, "timeout": timeout}]})
}

fn users() -> Value {
    json!({"matcher": "x", "hooks": [{"type": "command", "command": "/usr/bin/true"}]})
}

struct CodexTree {
    root: PathBuf,
    a: PathBuf,
    b: PathBuf,
}

/// Two Codex homes whose hooks files the receipt lists; `a` is valid, `b` is damaged.
fn codex_tree(name: &str) -> CodexTree {
    let dir = scratch(name);
    let (root, a, b) = (dir.join("tally"), dir.join("homeA/hooks.json"), dir.join("homeB/hooks.json"));
    fs::create_dir_all(&root).unwrap();
    for f in [&a, &b] {
        fs::create_dir_all(f.parent().unwrap()).unwrap();
    }
    fs::write(&a, pretty(&json!({"hooks": {"SessionStart": [ours(5), users()], "Stop": [users()]}}))).unwrap();
    fs::write(&b, pretty(&json!({"hooks": {"SessionStart": {"matcher": ""}}}))).unwrap();
    let receipt = json!({"command": CODEX_COMMAND, "paths": [a, b]});
    fs::write(root.join("codex-session-hooks.json"), pretty(&receipt)).unwrap();
    CodexTree { root, a, b }
}

#[test]
fn codex_one_file_fails_and_the_other_is_removed_each_on_its_own() {
    let t = codex_tree("two-homes");
    let (b_before, a_before) = (fs::read(&t.b).unwrap(), parsed(&t.a));
    let lock = codex_hooks::lock(&t.root, false).unwrap();
    let a = codex_hooks::remove_path(&lock, &t.a, CODEX_COMMAND);
    let b = codex_hooks::remove_path(&lock, &t.b, CODEX_COMMAND);
    assert!(matches!(a, Outcome::Removed), "{a:?}");
    assert!(matches!(b, Outcome::Failed(codex_hooks::Error::InvalidEventRemovalPending)), "{b:?}");
    // The file that succeeded lost only our group; the failed one is byte for byte as it was.
    let after = parsed(&t.a);
    assert_eq!(after["hooks"]["SessionStart"], json!([users()]));
    assert_eq!(after["hooks"]["Stop"], a_before["hooks"]["Stop"]);
    assert_eq!(fs::read(&t.b).unwrap(), b_before);
    // One failure keeps the receipt as the retry list.
    let results = [(t.a.to_str().unwrap(), &a), (t.b.to_str().unwrap(), &b)];
    assert!(!codex_hooks::settle(&lock, &t.root, &results).unwrap());
    assert!(t.root.join("codex-session-hooks.json").exists());

    // The retry: b is mended, and only then does the receipt go.
    fs::write(&t.b, pretty(&json!({"hooks": {"SessionStart": [ours(5)]}}))).unwrap();
    let b = codex_hooks::remove_path(&lock, &t.b, CODEX_COMMAND);
    assert!(matches!(b, Outcome::Removed), "{b:?}");
    assert!(parsed(&t.b)["hooks"].as_object().unwrap().is_empty());
    let results = [(t.a.to_str().unwrap(), &a), (t.b.to_str().unwrap(), &b)];
    assert!(codex_hooks::settle(&lock, &t.root, &results).unwrap());
    assert!(!t.root.join("codex-session-hooks.json").exists());
}

#[test]
fn codex_partial_scope_keeps_the_whole_receipt_and_leaves_the_other_file_alone() {
    let t = codex_tree("partial");
    let b_before = fs::read(&t.b).unwrap();
    let lock = codex_hooks::lock(&t.root, false).unwrap();
    let a = codex_hooks::remove_path(&lock, &t.a, CODEX_COMMAND);
    assert!(matches!(a, Outcome::Removed));
    assert!(!codex_hooks::settle(&lock, &t.root, &[(t.a.to_str().unwrap(), &a)]).unwrap());
    assert_eq!(fs::read(&t.b).unwrap(), b_before);
    let (command, paths) = codex_hooks::receipt(&lock, &t.root).unwrap().unwrap();
    assert_eq!((command.as_str(), paths.len()), (CODEX_COMMAND, 2), "the receipt still lists both homes");
}

#[test]
fn codex_a_changed_copy_of_our_group_is_kept_and_an_absent_one_is_not_a_failure() {
    let dir = scratch("copies");
    let root = dir.join("tally");
    let lock = codex_hooks::lock(&root, false).unwrap();
    let write = |name: &str, doc: Value| {
        let p = dir.join(name);
        fs::write(&p, pretty(&doc)).unwrap();
        p
    };
    // Same command, other timeout: somebody's own copy, not ours to take.
    let copy_only = write("copy-only.json", json!({"hooks": {"SessionStart": [ours(9)]}}));
    let before = fs::read(&copy_only).unwrap();
    let o = codex_hooks::remove_path(&lock, &copy_only, CODEX_COMMAND);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read(&copy_only).unwrap(), before);
    // Both in one file: ours goes, the copy stays.
    let both = write("both.json", json!({"hooks": {"SessionStart": [ours(5), ours(9)]}}));
    let o = codex_hooks::remove_path(&lock, &both, CODEX_COMMAND);
    assert!(matches!(o, Outcome::Removed), "{o:?}");
    assert_eq!(parsed(&both)["hooks"]["SessionStart"], json!([ours(9)]));
    // Nothing of ours: not written at all (a rewrite would also add or reorder keys).
    let unrelated = write("unrelated.json", json!({"z": 1, "hooks": {"Stop": [users()]}}));
    let before = fs::read(&unrelated).unwrap();
    let o = codex_hooks::remove_path(&lock, &unrelated, CODEX_COMMAND);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
    assert_eq!(fs::read(&unrelated).unwrap(), before);
    let o = codex_hooks::remove_path(&lock, &dir.join("missing.json"), CODEX_COMMAND);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
    // A file that is there but cannot be read is a failure, not an absence.
    let locked_file = write("locked.json", json!({"hooks": {"SessionStart": [ours(5)]}}));
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&locked_file, fs::Permissions::from_mode(0)).unwrap();
    if fs::read(&locked_file).is_err() {
        let o = codex_hooks::remove_path(&lock, &locked_file, CODEX_COMMAND);
        assert!(matches!(o, Outcome::Failed(_)), "{o:?}");
    }
}

#[test]
fn codex_lock_a_second_process_holds_is_busy_for_the_engine_and_waited_for_by_remove() {
    let dir = scratch("codex-lock");
    let root = dir.join("tally");
    fs::create_dir_all(&root).unwrap();
    let holder = spawn_holder("codex", &root);
    assert!(matches!(codex_hooks::lock(&root, false), Err(codex_hooks::Error::Busy)));
    // The one-shot form still waits: it must not return while the other process holds the lock.
    let (tx, rx) = mpsc::channel();
    let r = root.clone();
    std::thread::spawn(move || {
        let _ = tx.send(codex_hooks::remove(&r).is_ok());
    });
    assert!(rx.recv_timeout(Duration::from_millis(400)).is_err(), "remove returned while the lock was held");
    drop(holder);
    assert!(rx.recv_timeout(DEADLINE).expect("remove did not finish once the holder was gone"));
    assert!(codex_hooks::lock(&root, false).is_ok(), "free again after the holder is gone");
}

// ---- Harness tools --------------------------------------------------------------------------

const HOOK: &str = "# tally harness inbox hook '/usr/local/bin/tally' 'inbox' 'hook'";
const SKILL: &str = "# tally-harness skill\nfixture text\n";

fn sha(bytes: &[u8]) -> String {
    harness_io::sha256_hex(bytes)
}

fn hook_group() -> Value {
    json!({"matcher": "", "hooks": [{"type": "command", "command": HOOK, "timeout": 15}]})
}

fn definition(event: &str) -> String {
    let handler = hook_group()["hooks"][0].clone();
    sha(json!({"event": event, "matcher": "", "handler": handler}).to_string().as_bytes())
}

struct Harness {
    state: String,
    claude_cfg: String,
    codex_cfg: String,
    skill: String,
    shared: String,
    claude_before: Vec<u8>,
    codex_before: Vec<u8>,
}

/// An installed Harness tools state: two configs with a backup each, one skill of ours and one
/// that a shared installation also owns.
fn harness(name: &str) -> Harness {
    let root = scratch(name);
    let p = |rel: &str| format!("{}/{rel}", root.display());
    let (claude, codex, state) = (p("claude"), p("codex"), p("state"));
    let write = |path: &str, bytes: &[u8]| {
        fs::create_dir_all(Path::new(path).parent().unwrap()).unwrap();
        fs::write(path, bytes).unwrap();
    };
    let user_claude = json!({"model": "opus", "hooks": {"PreToolUse": [users()]}});
    let user_codex = json!({"hooks": {"Stop": [users()]}});
    let installed = |mut doc: Value, event: &str| {
        doc["hooks"].as_object_mut().unwrap().insert(event.into(), json!([hook_group()]));
        pretty(&doc)
    };
    let (claude_before, codex_before) = (pretty(&user_claude), pretty(&user_codex));
    let (claude_after, codex_after) = (installed(user_claude, "SessionStart"), installed(user_codex, "SessionStart"));
    let (claude_cfg, codex_cfg) = (format!("{claude}/settings.json"), format!("{codex}/hooks.json"));
    let (skill, shared) = (format!("{claude}/skills/tally-harness/SKILL.md"), p("agents/skills/tally-harness/SKILL.md"));
    for s in [&skill, &shared] {
        write(s, SKILL.as_bytes());
    }
    let mut files = vec![
        json!({"path": skill, "kind": "tools-skill", "afterHash": sha(SKILL.as_bytes())}),
        json!({"path": shared, "kind": "tools-skill", "afterHash": sha(SKILL.as_bytes())}),
    ];
    for (i, (cfg, before, after)) in [(&claude_cfg, &claude_before, &claude_after), (&codex_cfg, &codex_before, &codex_after)]
        .into_iter()
        .enumerate()
    {
        let backup = format!("{state}/tools/backups/B1/{i}");
        write(cfg, after);
        write(&backup, before);
        files.push(json!({"path": cfg, "kind": "hooks", "beforeHash": sha(before), "afterHash": sha(after), "backup": backup}));
    }
    let registrations: Vec<Value> = [("claude", &claude_cfg), ("codex", &codex_cfg)]
        .iter()
        .map(|(provider, path)| json!({"provider": provider, "path": path, "event": "SessionStart", "command": HOOK,
                                       "definitionHash": definition("SessionStart")}))
        .collect();
    let receipt = json!({"schema": 1, "phase": "installed", "files": files, "registrations": registrations,
        "configuration": {"claudeHomes": [claude], "codexHomes": [codex], "skillsRoot": p("agents/skills"), "stateRoot": state}});
    write(&format!("{state}/tools/manifest.json"), &pretty(&receipt));
    // The other installation that owns the shared skill (a 64-hex identifier, its own manifest).
    let id = "a".repeat(64);
    let other = json!({"schema": 1, "generation": "g", "phase": "installed", "executable": "/x", "hooks": [],
        "registrations": [], "links": [], "observations": {},
        "location": {"scope": "user", "sourceHome": claude, "targetHome": codex, "sharedSkills": p("agents/skills"),
                     "stateRoot": state, "identifier": id},
        "files": [{"path": shared, "kind": "shared-skill", "afterHash": "x"}]});
    write(&format!("{state}/{id}/manifest.json"), &pretty(&other));
    Harness { state, claude_cfg, codex_cfg, skill, shared, claude_before, codex_before }
}

fn archives(state: &str) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(format!("{state}/tools")).unwrap().flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with("removed-")).collect();
    names.sort();
    names
}

fn manifest(h: &Harness) -> String {
    format!("{}/tools/manifest.json", h.state)
}

#[test]
fn harness_each_file_is_undone_alone_and_the_receipt_is_archived_only_when_all_are_settled() {
    let h = harness("per-file");
    let lock = harness_io::lock(&h.state).unwrap();
    let tools = Tools::open(&lock, &h.state).unwrap().unwrap();
    assert_eq!(tools.paths(), [h.skill.as_str(), h.shared.as_str(), h.claude_cfg.as_str(), h.codex_cfg.as_str()]);
    tools.begin().unwrap();
    assert!(fs::read_to_string(manifest(&h)).unwrap().contains("\"removing\""));

    // Selecting one file touches that file only.
    let claude = tools.remove_path(&h.claude_cfg);
    assert!(matches!(claude, Outcome::Removed), "{claude:?}");
    assert_eq!(fs::read(&h.claude_cfg).unwrap(), h.claude_before, "restored from the backup, byte for byte");
    assert!(Path::new(&h.skill).exists() && Path::new(&h.codex_cfg).exists());
    let skill = tools.remove_path(&h.skill);
    assert!(matches!(skill, Outcome::Removed), "{skill:?}");
    assert!(!Path::new(&h.skill).exists() && !Path::new(&h.skill).parent().unwrap().exists(), "its empty folder goes too");
    // A skill another installation owns is kept.
    let shared = tools.remove_path(&h.shared);
    assert!(matches!(shared, Outcome::KeptForeign), "{shared:?}");
    assert_eq!(fs::read_to_string(&h.shared).unwrap(), SKILL);
    // A path the receipt does not list is refused, and nothing is touched.
    assert!(matches!(tools.remove_path(&h.codex_cfg.replace("hooks.json", "other.json")), Outcome::Failed(_)));

    // A partial scope: no archive, the receipt stays.
    let partial = [(h.claude_cfg.as_str(), &claude), (h.skill.as_str(), &skill), (h.shared.as_str(), &shared)];
    assert!(!tools.finish("BATCH-1", &partial).unwrap());
    assert!(archives(&h.state).is_empty() && Path::new(&manifest(&h)).exists());
    assert!(fs::read(&h.codex_cfg).unwrap() != h.codex_before, "the Codex config is still installed");

    let codex = tools.remove_path(&h.codex_cfg);
    assert!(matches!(codex, Outcome::Removed), "{codex:?}");
    assert_eq!(fs::read(&h.codex_cfg).unwrap(), h.codex_before);
    let all = [(h.claude_cfg.as_str(), &claude), (h.skill.as_str(), &skill), (h.shared.as_str(), &shared), (h.codex_cfg.as_str(), &codex)];
    assert!(tools.finish("BATCH-1", &all).unwrap());
    assert_eq!(archives(&h.state), ["removed-BATCH-1.json"], "named by the batch the caller gave");
    assert!(!Path::new(&manifest(&h)).exists());
}

#[test]
fn harness_a_failed_file_keeps_the_receipt_and_leaves_an_edited_skill_alone() {
    let h = harness("failed");
    fs::write(&h.skill, format!("{SKILL}my own notes\n")).unwrap();
    let lock = harness_io::lock(&h.state).unwrap();
    let tools = Tools::open(&lock, &h.state).unwrap().unwrap();
    let skill = tools.remove_path(&h.skill);
    assert!(matches!(skill, Outcome::Failed(harness_tools::Error::SkillModified)), "{skill:?}");
    assert_eq!(fs::read_to_string(&h.skill).unwrap(), format!("{SKILL}my own notes\n"));
    let others: Vec<Outcome<harness_tools::Error>> =
        [&h.shared, &h.claude_cfg, &h.codex_cfg].iter().map(|p| tools.remove_path(p)).collect();
    let all = [(h.skill.as_str(), &skill), (h.shared.as_str(), &others[0]), (h.claude_cfg.as_str(), &others[1]), (h.codex_cfg.as_str(), &others[2])];
    assert!(!tools.finish("BATCH-2", &all).unwrap());
    assert!(archives(&h.state).is_empty() && Path::new(&manifest(&h)).exists());
}

#[test]
fn harness_a_resume_does_not_put_a_stale_backup_over_the_users_later_edit() {
    let h = harness("resume");
    // Already restored by an earlier run, then the user changed it again: no hook of ours is left.
    let edited = pretty(&json!({"model": "sonnet", "hooks": {"PreToolUse": [users()]}}));
    fs::write(&h.claude_cfg, &edited).unwrap();
    // The Codex config is exactly the restored before-state.
    fs::write(&h.codex_cfg, &h.codex_before).unwrap();
    let lock = harness_io::lock(&h.state).unwrap();
    let tools = Tools::open(&lock, &h.state).unwrap().unwrap();
    let claude = tools.remove_path(&h.claude_cfg);
    let codex = tools.remove_path(&h.codex_cfg);
    assert!(matches!(claude, Outcome::Absent) && matches!(codex, Outcome::Absent), "{claude:?} {codex:?}");
    assert_eq!(fs::read(&h.claude_cfg).unwrap(), edited, "not overwritten by the old backup, not reformatted");
    assert_eq!(fs::read(&h.codex_cfg).unwrap(), h.codex_before);
}

#[test]
fn harness_archive_is_idempotent_for_the_same_batch_and_refuses_a_different_archive() {
    let h = harness("reentry");
    let settle = |batch: &str| -> Result<bool, harness_tools::Error> {
        let lock = harness_io::lock(&h.state).unwrap();
        let tools = Tools::open(&lock, &h.state)?.unwrap();
        let outcomes: Vec<(String, Outcome<harness_tools::Error>)> =
            tools.paths().iter().map(|p| (p.to_string(), tools.remove_path(p))).collect();
        let results: Vec<(&str, &Outcome<harness_tools::Error>)> = outcomes.iter().map(|(p, o)| (p.as_str(), o)).collect();
        tools.finish(batch, &results)
    };
    assert!(settle("BATCH-3").unwrap());
    let archive = format!("{}/tools/removed-BATCH-3.json", h.state);
    let archived = fs::read(&archive).unwrap();
    // Crash between the archive and the receipt delete: the live receipt is back, files already done.
    fs::write(manifest(&h), &archived).unwrap();
    assert!(settle("BATCH-3").unwrap(), "the same batch finishes from its own archive");
    assert_eq!(fs::read(&archive).unwrap(), archived);
    assert!(!Path::new(&manifest(&h)).exists());
    // The archive of that name holds something else: refuse, keep the receipt.
    fs::write(manifest(&h), &archived).unwrap();
    fs::write(&archive, b"someone else's file").unwrap();
    assert!(matches!(settle("BATCH-3"), Err(harness_tools::Error::Io(IoError::Changed))));
    assert!(Path::new(&manifest(&h)).exists());
    assert_eq!(fs::read(&archive).unwrap(), b"someone else's file");
    // A batch id that is not a plain token never reaches the file system.
    assert!(matches!(settle("../x"), Err(harness_tools::Error::BadBatchId)));
}

#[test]
fn harness_lock_a_second_process_holds_is_busy_for_every_entry_and_nothing_changes() {
    let h = harness("harness-lock");
    let before = fs::read(manifest(&h)).unwrap();
    let holder = spawn_holder("harness", Path::new(&h.state));
    assert!(matches!(harness_io::lock(&h.state), Err(IoError::Busy)));
    assert!(matches!(harness_tools::remove(&h.state), Err(harness_tools::Error::Io(IoError::Busy))));
    assert_eq!(fs::read(manifest(&h)).unwrap(), before);
    assert!(Path::new(&h.skill).exists() && Path::new(&h.claude_cfg).exists());
    drop(holder);
    assert!(harness_io::lock(&h.state).is_ok(), "free again once the holder is gone");
}
