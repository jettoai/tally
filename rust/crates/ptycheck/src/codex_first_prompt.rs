//! #33: the first prompt of a fresh Codex window, through the real supervisor, the real relay and the real CLI.
//!
//! Each window is the real `runCodexSupervised` around a fake Codex (tests/supervisor/windowstatusptyfixture.swift)
//! that draws a fresh composer and appends every byte it is sent to a log; the commands are the built `tally`.
//! Every case runs in its own HOME, CFFIXED_USER_HOME, CODEX_HOME and checkouts, and nothing here types into a
//! window of this machine. The expected answers are written out below, not computed by the code under test.
//! `TALLY_FIRST_PROMPT_BASELINE=1` skips the waits that need the new capability, to read a build without it.

use crate::Child;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const CASES: [&str; 9] = ["positive", "unsupervised", "dialog", "human-input", "ambiguous", "pid-reused", "bound", "late-picker", "late-draft"];
const LIMIT: Duration = Duration::from_secs(40);
const PROMPT: &str = "Hello";
const SENT: &str = "Sent. Waiting for the first turn.";
const NOT_SENT: &str = "Pasted but not sent.";

fn pasted(text: &str) -> Vec<u8> {
    [b"\x1b[200~".as_slice(), text.as_bytes(), b"\x1b[201~", b"\r"].concat()
}

struct Rig {
    root: PathBuf,
    exe: String,
    cli: String,
    baseline: bool,
}

/// One window: a supervisor on its own pty around a fake Codex, and the file that child logs to.
struct Win {
    child: Child,
    log: PathBuf,
}

impl Win {
    fn bytes(&self) -> Vec<u8> {
        std::fs::read(&self.log).unwrap_or_default()
    }
}

impl Drop for Win {
    fn drop(&mut self) {
        let _ = std::fs::write(format!("{}.exit", self.log.display()), "");
    }
}

fn pump(wins: &mut [Win], ms: i32) {
    for w in wins.iter_mut() {
        w.child.pump(ms);
    }
}

fn wait(wins: &mut [Win], mut done: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < LIMIT {
        if done() {
            return true;
        }
        pump(wins, 20);
    }
    false
}

impl Rig {
    fn new(exe: &str, cli: &str, tag: &str) -> Rig {
        let root = std::env::temp_dir().join(format!("tally-first-prompt-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let root = {
            std::fs::create_dir_all(root.join("home/ws-accounts/ws-a")).unwrap();
            root.canonicalize().unwrap()
        };
        Rig { root, exe: exe.into(), cli: cli.into(), baseline: std::env::var("TALLY_FIRST_PROMPT_BASELINE").is_ok() }
    }

    fn home(&self) -> PathBuf {
        self.root.join("home")
    }

    fn env(&self, extra: &[(&str, &str)]) -> Vec<(String, String)> {
        let home = self.home().display().to_string();
        let mut env: Vec<(String, String)> = std::env::vars()
            .filter(|(k, _)| !k.starts_with("TALLY_") && !matches!(k.as_str(), "HOME" | "CFFIXED_USER_HOME" | "CODEX_HOME"))
            .collect();
        env.push(("HOME".into(), home.clone()));
        env.push(("CFFIXED_USER_HOME".into(), home));
        env.extend(extra.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        env
    }

    /// A window in the checkout `repo`: supervised, or (`supervised` false) the fake Codex on its own pty with no Tally around it.
    fn window(&self, name: &str, repo: &str, mode: &str, supervised: bool) -> Win {
        let dir = self.root.join(repo);
        std::fs::create_dir_all(&dir).unwrap();
        let log = self.root.join(format!("{name}.bytes"));
        let env = self.env(&[("TALLY_TEST_FP_CHILD", mode), ("TALLY_TEST_FP_LOG", log.to_str().unwrap())]);
        let argv: Vec<&str> = if supervised { vec![&self.exe, "--codex-first-prompt-fixture"] } else { vec![&self.exe] };
        Win { child: Child::spawn_with(&argv, &dir, &env), log }
    }

    /// One `tally` command: its exit code, stdout and stderr. The windows are read from while it runs.
    fn tally(&self, wins: &mut [Win], args: &[&str]) -> (i32, String, String) {
        let mut cmd = Command::new(&self.cli)
            .args(args)
            .env_clear()
            .envs(self.env(&[]))
            .current_dir(&self.root)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the tally binary starts");
        let start = Instant::now();
        loop {
            if cmd.try_wait().unwrap().is_some() {
                break;
            }
            if start.elapsed() > LIMIT {
                let _ = cmd.kill();
                break;
            }
            pump(wins, 20);
        }
        let out = cmd.wait_with_output().unwrap();
        (out.status.code().unwrap_or(-1), String::from_utf8_lossy(&out.stdout).into(), String::from_utf8_lossy(&out.stderr).into())
    }

    fn windows(&self, wins: &mut [Win]) -> Vec<Value> {
        let (rc, out, _) = self.tally(wins, &["session", "list", "--json"]);
        let parsed: Option<Value> = if rc == 0 { serde_json::from_str(&out).ok() } else { None };
        parsed.and_then(|v| v["windows"].as_array().cloned()).unwrap_or_default()
    }

    /// The roster row of window `i` once `ok` holds of it; None at the deadline.
    fn row(&self, wins: &mut [Win], i: usize, ok: impl Fn(&Value) -> bool) -> Option<Value> {
        let (pid, log) = (wins[i].child.pid as u64, wins[i].log.clone());
        let start = Instant::now();
        while start.elapsed() < LIMIT {
            let found = self.windows(wins).into_iter().find(|w| w["supervisorPid"].as_u64() == Some(pid));
            if let Some(row) = found.filter(|r| ok(r) && log.with_extension("bytes.ready").exists()) {
                return Some(row);
            }
            pump(wins, 50);
        }
        None
    }

    /// A supervised window the roster lists with a state, and (unless this build is the baseline) that offers a send.
    fn ready(&self, wins: &mut [Win], i: usize) -> Result<Value, String> {
        let want_reach = !self.baseline;
        self.row(wins, i, |r| r["state"].is_string() && r["address"].is_string() && (!want_reach || r["reach"].is_string()))
            .ok_or_else(|| format!("window {i} never became listed{}", if want_reach { " with a selector" } else { "" }))
    }

    fn listed(&self, wins: &mut [Win], i: usize, state: &str) -> Result<Value, String> {
        self.row(wins, i, |r| r["state"].as_str() == Some(state)).ok_or_else(|| format!("window {i} never read {state}"))
    }

    fn input_dir(&self) -> PathBuf {
        self.home().join(".tally/input")
    }

    fn slots(&self) -> Vec<String> {
        std::fs::read_dir(self.input_dir())
            .map(|d| d.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.contains(".first-v1")).collect())
            .unwrap_or_default()
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn ensure(ok: bool, what: impl FnOnce() -> String) -> Result<(), String> {
    if ok { Ok(()) } else { Err(what()) }
}

/// What the window's log holds once at least `want` bytes are in it (or the deadline), compared exactly.
fn log_is(wins: &mut [Win], i: usize, want: &[u8]) -> Result<(), String> {
    let log = wins[i].log.clone();
    wait(wins, || std::fs::read(&log).map_or(0, |b| b.len()) >= want.len());
    let got = wins[i].bytes();
    ensure(got == want, || format!("window {i} was sent {got:?}, expected {want:?}"))
}

fn untouched(wins: &[Win], which: &[usize]) -> Result<(), String> {
    which.iter().try_for_each(|&i| ensure(wins[i].bytes().is_empty(), || format!("window {i} was sent {:?}", wins[i].bytes())))
}

fn refused(rig: &Rig, wins: &mut [Win], args: &[&str], exit: Option<i32>) -> Result<(String, String), String> {
    let (rc, out, err) = rig.tally(wins, args);
    ensure(rc != 0 && exit.is_none_or(|e| e == rc), || format!("exit {rc} (wanted {exit:?}), stdout {out:?}, stderr {err:?}"))?;
    Ok((out, err))
}

/// The selector the roster hands out for a window, spelled in one of three ways; each runs on its own fresh window.
fn positive(exe: &str, cli: &str, form: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, &format!("positive-{form}"));
    let mut wins = vec![rig.window("a", "tally", "fresh", true), rig.window("b", "other", "fresh", true)];
    let a = rig.ready(&mut wins, 0)?;
    rig.ready(&mut wins, 1)?;
    let label = a["label"].as_str().ok_or("no label")?.to_string();
    let address = a["address"].as_str().ok_or_else(|| format!("no address in {a}"))?.to_string();
    let selector: Vec<String> = match form {
        "label" => a["reach"].as_str().map_or(vec!["--target".into(), label.clone()], |r| r.split_whitespace().map(String::from).collect()),
        "address" => vec!["--target".into(), address.clone()],
        _ => vec!["--target".into(), format!("{label}#{address}")],
    };
    ensure(label == "tally/codex", || format!("the window is named {label:?}"))?;
    let mut args: Vec<&str> = vec!["type", "codex"];
    args.extend(selector.iter().map(String::as_str));
    if form == "address" {
        args.push("--json");
    }
    args.push(PROMPT);
    let (rc, out, err) = rig.tally(&mut wins, &args);
    let a_bytes = wins[0].bytes();
    ensure(rc == 0, || format!("exit {rc}, stdout {out:?}, stderr {err:?}, window A was sent {a_bytes:?}"))?;
    if form == "address" {
        let doc: Value = serde_json::from_str(&out).map_err(|e| format!("not JSON ({e}): {out:?}"))?;
        let (written, receipt, completion) = (&doc["transport"]["written"], &doc["receipt"]["state"], &doc["completion"]["state"]);
        ensure(written == "whole" && receipt == "unconfirmed" && completion == "not_requested", || format!("document {doc}"))?;
    } else {
        ensure(out.contains(SENT), || format!("stdout {out:?}"))?;
    }
    log_is(&mut wins, 0, &pasted(PROMPT))?;
    untouched(&wins, &[1])?;
    println!("PASS: positive ({form}): {} -> one paste and one Return in A, nothing in B", args[2..].join(" "));
    Ok(())
}

fn case_positive(exe: &str, cli: &str) -> Result<(), String> {
    ["label", "address", "suffix"].iter().try_for_each(|form| positive(exe, cli, form))
}

fn case_unsupervised(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "unsupervised");
    let mut wins = vec![rig.window("a", "tally", "fresh", false), rig.window("b", "other", "fresh", false)];
    wait(&mut wins, || wins_ready(&rig));
    refused(&rig, &mut wins, &["type", "codex", "--target", "tally/codex", PROMPT], None)?;
    ensure(rig.slots().is_empty(), || format!("slots {:?}", rig.slots()))?;
    untouched(&wins, &[0, 1])
}

fn wins_ready(rig: &Rig) -> bool {
    ["a", "b"].iter().all(|n| rig.root.join(format!("{n}.bytes.ready")).exists())
}

fn case_dialog(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "dialog");
    let mut wins = vec![rig.window("a", "tally", "dialog", true), rig.window("b", "other", "fresh", true)];
    rig.listed(&mut wins, 0, "blocked")?;
    rig.ready(&mut wins, 1)?;
    refused(&rig, &mut wins, &["type", "codex", "--target", "tally/codex", PROMPT], Some(3))?;
    ensure(rig.slots().is_empty(), || format!("slots {:?}", rig.slots()))?;
    untouched(&wins, &[0, 1])
}

fn case_human_input(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "human-input");
    let mut wins = vec![rig.window("a", "tally", "fresh", true), rig.window("b", "other", "fresh", true)];
    rig.ready(&mut wins, 0)?;
    rig.ready(&mut wins, 1)?;
    // A person types into A's own terminal; the command is run only after A's child has read the key.
    wins[0].child.send(b"x");
    log_is(&mut wins, 0, b"x")?;
    refused(&rig, &mut wins, &["type", "codex", "--target", "tally/codex", PROMPT], Some(3))?;
    log_is(&mut wins, 0, b"x")?;
    untouched(&wins, &[1])
}

fn case_ambiguous(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "ambiguous");
    let mut wins = vec![rig.window("a", "tally", "fresh", true), rig.window("b", "tally", "fresh", true), rig.window("c", "solo", "fresh", true)];
    (0..3).try_for_each(|i| rig.ready(&mut wins, i).map(drop))?;
    let (out, _) = refused(&rig, &mut wins, &["type", "codex", "--target", "tally/codex", "--json", PROMPT], Some(8))?;
    let doc: Value = serde_json::from_str(&out).map_err(|e| format!("not JSON ({e}): {out:?}"))?;
    ensure(doc["error"]["kind"] == "ambiguous_target" && doc["error"]["candidates"].as_array().map(Vec::len) == Some(2), || format!("document {doc}"))?;
    // A directory names no window with the right to a first prompt.
    let solo = rig.root.join("solo");
    refused(&rig, &mut wins, &["type", "codex", "--project", solo.to_str().unwrap(), PROMPT], Some(3))?;
    ensure(rig.slots().is_empty(), || format!("slots {:?}", rig.slots()))?;
    untouched(&wins, &[0, 1, 2])
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64
}

/// A first-prompt request resolved against a window whose supervisor or child pid has since been reused:
/// the pin names the right pids and the wrong kernel start times. The supervisor must answer `stale-target`.
fn case_pid_reused(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "pid-reused");
    let mut wins = vec![rig.window("a", "tally", "fresh", true), rig.window("b", "other", "fresh", true)];
    rig.ready(&mut wins, 0)?;
    rig.ready(&mut wins, 1)?;
    let pid = wins[0].child.pid;
    let sidecar: Value = serde_json::from_slice(&std::fs::read(rig.home().join(format!(".tally/supervisor-state/{pid}.send-address-v1.json"))).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())?;
    for (n, which) in ["childStart", "supervisorStart"].iter().enumerate() {
        let id = format!("00000000-0000-4000-8000-00000000000{n}");
        let mut pin = serde_json::json!({
            "requestId": id, "address": sidecar["address"], "provider": "codex", "supervisorPid": pid,
            "supervisorStart": sidecar["supervisorStart"], "childPid": sidecar["childPid"], "childStart": sidecar["childStart"],
            "conversationId": null, "bindingId": sidecar["bindingId"], "deadlineMs": now_ms() + 60_000,
        });
        pin[*which] = Value::String(format!("{}9", sidecar[*which].as_str().ok_or("sidecar lacks a start")?));
        let request = serde_json::json!({"epoch": now_ms(), "text": PROMPT, "life": 30, "waitSeconds": 30, "pin": pin});
        std::fs::create_dir_all(rig.input_dir()).unwrap();
        std::fs::write(rig.input_dir().join(format!("{pid}.first-v1")), request.to_string()).unwrap();
        let answer = rig.input_dir().join(format!("{id}.exact-result"));
        ensure(wait(&mut wins, || answer.exists()), || format!("no answer for the request with a wrong {which}"))?;
        let said: Value = serde_json::from_slice(&std::fs::read(&answer).unwrap()).map_err(|e| e.to_string())?;
        ensure(said["outcome"] == "stale-target", || format!("a wrong {which} was answered {said}"))?;
        let _ = std::fs::remove_file(&answer);
    }
    untouched(&wins, &[0, 1])
}

/// A window that bound through the real SessionStart hook takes the ordinary exact send, which waits for Codex's own prompt.
fn case_bound(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "bound");
    let mut wins = vec![rig.window("a", "tally", "bound", true), rig.window("b", "other", "fresh", true)];
    rig.row(&mut wins, 0, |r| r["sendVia"].as_array().is_some_and(|v| v.iter().any(|c| c == "type")))
        .ok_or("the bound window never offered an ordinary send")?;
    rig.ready(&mut wins, 1)?;
    let (rc, out, err) = rig.tally(&mut wins, &["type", "codex", "--target", "tally/codex", "--json", PROMPT]);
    ensure(rc == 0, || format!("exit {rc}, stdout {out:?}, stderr {err:?}"))?;
    let doc: Value = serde_json::from_str(&out).map_err(|e| format!("not JSON ({e}): {out:?}"))?;
    ensure(
        doc["transport"]["state"] == "submitted" && doc["receipt"]["state"] == "received" && doc["receipt"]["evidence"] == "codex_native_prompt",
        || format!("document {doc}"),
    )?;
    log_is(&mut wins, 0, &pasted(PROMPT))?;
    ensure(rig.slots().is_empty(), || format!("slots {:?}", rig.slots()))?;
    untouched(&wins, &[1])
}

/// A usage-limit menu is drawn over the composer after the paste, with no state report: the Return must not follow.
fn case_late_picker(exe: &str, cli: &str) -> Result<(), String> {
    let rig = Rig::new(exe, cli, "late-picker");
    let mut wins = vec![rig.window("a", "tally", "late-picker", true), rig.window("b", "other", "fresh", true)];
    rig.ready(&mut wins, 0)?;
    rig.ready(&mut wins, 1)?;
    let (out, err) = refused(&rig, &mut wins, &["type", "codex", "--target", "tally/codex", PROMPT], None)?;
    ensure(out.contains(NOT_SENT) || err.contains(NOT_SENT), || format!("stdout {out:?}, stderr {err:?}"))?;
    let paste = pasted(PROMPT);
    log_is(&mut wins, 0, &paste[..paste.len() - 1])?;
    untouched(&wins, &[1])
}

/// The draft replaces the placeholder after the paste: the Return follows, also for one long enough to wrap. A first prompt that starts with a
/// list number is refused at intake, before anything is queued or typed, and the same window still takes the next line.
fn case_late_draft(exe: &str, cli: &str) -> Result<(), String> {
    // The last one is wider than any terminal row (80 wide characters), so the screen wraps it and the first row holds only its front.
    let long = "請把這個專案裡所有的測試檔案整理一遍然後告訴我哪些已經過時需刪除".repeat(2);
    for (n, prompt) in [PROMPT, long.as_str()].iter().enumerate() {
        let rig = Rig::new(exe, cli, &format!("late-draft-{n}"));
        let mut wins = vec![rig.window("a", "tally", "late-draft", true), rig.window("b", "other", "fresh", true)];
        rig.ready(&mut wins, 0)?;
        rig.ready(&mut wins, 1)?;
        let (rc, out, err) = rig.tally(&mut wins, &["type", "codex", "--target", "tally/codex", prompt]);
        ensure(rc == 0 && out.contains(SENT), || format!("{prompt:?}: exit {rc}, stdout {out:?}, stderr {err:?}"))?;
        log_is(&mut wins, 0, &pasted(prompt))?;
        untouched(&wins, &[1])?;
    }
    let rig = Rig::new(exe, cli, "late-draft-numbered");
    let mut wins = vec![rig.window("a", "tally", "late-draft", true), rig.window("b", "other", "fresh", true)];
    rig.ready(&mut wins, 0)?;
    rig.ready(&mut wins, 1)?;
    for numbered in ["1. fix the tests", "１. 修正測試", "1. Document the Update available message"] {
        for json in [false, true] {
            let mut args = vec!["type", "codex", "--target", "tally/codex"];
            if json {
                args.push("--json");
            }
            args.push(numbered);
            let (out, err) = refused(&rig, &mut wins, &args, Some(3))?;
            ensure(format!("{out}{err}").contains("list number"), || format!("{numbered:?}: stdout {out:?}, stderr {err:?}"))?;
            ensure(rig.slots().is_empty(), || format!("{numbered:?} left slots {:?}", rig.slots()))?;
        }
    }
    untouched(&wins, &[0, 1])?;
    let (rc, out, err) = rig.tally(&mut wins, &["type", "codex", "--target", "tally/codex", PROMPT]);
    ensure(rc == 0 && out.contains(SENT), || format!("after the refusals: exit {rc}, stdout {out:?}, stderr {err:?}"))?;
    log_is(&mut wins, 0, &pasted(PROMPT))?;
    untouched(&wins, &[1])
}

/// Returns the process exit code: 0 only when at least one case ran and every one passed.
pub fn run(exe: &str, cli: &str, which: &str) -> i32 {
    let cases: Vec<&str> = if which == "all" { CASES.to_vec() } else { CASES.iter().copied().filter(|c| *c == which).collect() };
    if cases.is_empty() || !Path::new(exe).is_absolute() || !Path::new(cli).is_absolute() {
        eprintln!("usage: tally-ptycheck codex-first-prompt <absolute test executable> <absolute tally CLI> [all|{}]", CASES.join("|"));
        return 2;
    }
    let mut failed = 0;
    for case in &cases {
        let result = match *case {
            "positive" => case_positive(exe, cli),
            "unsupervised" => case_unsupervised(exe, cli),
            "dialog" => case_dialog(exe, cli),
            "human-input" => case_human_input(exe, cli),
            "ambiguous" => case_ambiguous(exe, cli),
            "pid-reused" => case_pid_reused(exe, cli),
            "late-picker" => case_late_picker(exe, cli),
            "late-draft" => case_late_draft(exe, cli),
            _ => case_bound(exe, cli),
        };
        match result {
            Ok(()) => println!("PASS: {case}"),
            Err(why) => {
                failed += 1;
                println!("FAIL: {case}: {why}");
            }
        }
    }
    println!("codex-first-prompt: {} case(s) run, {failed} failed", cases.len());
    i32::from(failed != 0)
}
