//! A kept window's private tmux server dies; `tally attach --recover` opens its conversation again.
//! A real tmux on an isolated socket, a stand-in supervisor (the pane's own process) and a fake
//! provider script. `kill-server` is only ever sent to a socket under the scratch home.
mod common;
use common::*;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tally_terminal_host::proc_tty::start_text;
use tally_terminal_host::recovery::{self, Ctx};
use tally_terminal_host::{launch, tmux};

const CONV: &str = "11111111-2222-3333-4444-555555555555";

struct Kept {
    w: Window,
    rec: PathBuf,
    pid: u32,
}

fn boot() -> String {
    recovery::boot_id().unwrap()
}

/// A window whose supervisor stand-in has published its binding, its `.launch` and its record.
fn kept(tag: &str) -> Kept {
    let w = Window::start(tag, "exec sleep 600");
    let pid = w.child_pid();
    let start = start_text(pid).unwrap();
    assert!(w.publish(&start));
    let launch = format!(r#"{{"cwd":"{}","args":["--model","opus","--resume","old","--settings","{{\"token\":\"SECRET\"}}","--effort","high"]}}"#, w.home.display());
    std::fs::write(w.state_dir.join(format!("{pid}.launch")), launch).unwrap();
    let rec = recovery::dir(&w.home);
    let k = Kept { w, rec, pid };
    assert!(k.record("t7", CONV));
    k
}

impl Kept {
    fn record(&self, address: &str, conversation: &str) -> bool {
        let start = start_text(self.pid).unwrap_or_else(|| "gone".into());
        let w = recovery::Window { address, account: "acct", conversation, supervisor_pid: self.pid, supervisor_start: &start, child_pid: Some(self.pid), child_start: Some(&start) };
        recovery::record(&self.rec, &self.w.state_dir, &w, &boot()).unwrap()
    }

    fn list(&self) -> String {
        recovery::list(&self.rec, &self.w.state_dir, &boot(), &["acct".into()])
    }

    /// The host dies: the server goes, and the pane's process with it.
    fn host_dies(&self) {
        self.w.kill_server();
        wait_for("the supervisor stand-in to end", || !alive(self.pid));
    }

    fn edit(&self, address: &str, f: impl FnOnce(&mut serde_json::Value)) {
        let path = self.rec.join(format!("{address}.json"));
        let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        f(&mut v);
        std::fs::write(path, serde_json::to_vec(&v).unwrap()).unwrap();
    }

}

fn ctx<'a>(k: &'a Kept, hosts: &'a Path, boot: &'a str, exe: &'a str, tmux: &'a Path, accounts: &'a [String]) -> Ctx<'a> {
    Ctx { dir: &k.rec, state_dir: &k.w.state_dir, hosts_dir: hosts, tmux, exe, boot, accounts, wait: Duration::from_secs(15) }
}

/// A provider that notes how it was started, then stays; a thread plays its supervisor by publishing
/// the sidecar a real one would, naming `conversation`.
struct Fake {
    exe: String,
    out: PathBuf,
}

fn fake(home: &Path, state_dir: &Path, conversation: &'static str) -> Fake {
    let out = home.join("fake-out");
    std::fs::create_dir_all(&out).unwrap();
    let exe = home.join("fake-claude.sh");
    // The pid goes last: it is what the stand-in supervisor waits for, so the rest is on disk by then.
    let body = format!("#!/bin/sh\necho \"$@\" > '{o}/args'\necho \"$TALLY_STRICT_RESUME\" > '{o}/strict'\necho \"$TALLY_STRICT_ACCOUNT\" > '{o}/account'\necho x >> '{o}/launches'\necho $$ > '{o}/pid'\nexec sleep 600\n", o = out.display());
    std::fs::write(&exe, body).unwrap();
    std::fs::set_permissions(&exe, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let (pid_file, state) = (out.join("pid"), state_dir.to_path_buf());
    std::thread::spawn(move || {
        for _ in 0..600 {
            if let Some(pid) = std::fs::read_to_string(&pid_file).ok().and_then(|s| s.trim().parse::<u32>().ok()) {
                let start = start_text(pid).unwrap();
                let doc = format!(r#"{{"address":"t9","supervisorPid":{pid},"supervisorStart":"{start}","conversationId":"{conversation}"}}"#);
                std::fs::write(state.join(format!("{pid}.send-address-v1.json")), doc).unwrap();
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    });
    Fake { exe: exe.to_string_lossy().into_owned(), out }
}

fn kill_other_servers(home: &Path) {
    let hosts = launch::hosts_dir(home);
    for e in std::fs::read_dir(&hosts).into_iter().flatten().flatten() {
        if e.path().extension().is_some_and(|x| x == "sock") {
            assert!(e.path().starts_with(home));
            let _ = tmux_cmd(&e.path()).arg("kill-server").output();
        }
    }
}

#[test]
fn a_record_holds_no_secret_is_private_and_an_idle_window_costs_no_write() {
    let k = kept("rec");
    let text = std::fs::read_to_string(k.rec.join("t7.json")).unwrap();
    assert!(!text.contains("SECRET") && !text.contains("--settings") && !text.contains("old"), "{text}");
    assert!(text.contains("--model") && text.contains("opus") && text.contains("--effort"));
    use std::os::unix::fs::MetadataExt;
    assert_eq!(std::fs::metadata(k.rec.join("t7.json")).unwrap().mode() & 0o777, 0o600);
    assert_eq!(std::fs::metadata(&k.rec).unwrap().mode() & 0o777, 0o700);
    let before = std::fs::metadata(k.rec.join("t7.json")).unwrap().modified().unwrap();
    std::thread::sleep(Duration::from_millis(30));
    assert!(!k.record("t7", CONV), "an unchanged window must not be written again");
    assert_eq!(std::fs::metadata(k.rec.join("t7.json")).unwrap().modified().unwrap(), before);
    assert!(k.record("t7", "99999999-2222-3333-4444-555555555555"), "a conversation change is a write");
}

#[test]
fn a_running_host_is_not_dead_however_unreachable_it_looks() {
    let k = kept("alive");
    assert!(k.list().contains("not recoverable: its tmux server"), "{}", k.list());
    let argv = vec![tmux_bin().to_string_lossy().into_owned(), "-S".into(), k.w.socket.to_string_lossy().into_owned(), "attach-session".into(), "-t".into(), k.w.session.clone()];
    let mut client = k.w.attach_client(&argv);
    k.w.detach_all();
    client.wait_exit();
    let moved = k.w.socket.with_extension("moved");
    std::fs::rename(&k.w.socket, &moved).unwrap();
    assert!(k.list().contains("not recoverable: its tmux server"), "a socket moved away is no proof of death: {}", k.list());
    std::fs::rename(&moved, &k.w.socket).unwrap();
}

#[test]
fn a_window_that_ended_on_its_own_is_retired_and_listed_no_more() {
    let k = kept("retire");
    recovery::retire(&k.rec, "t7");
    assert_eq!(k.list(), "no windows to recover\n");
}

#[test]
fn a_missing_folder_lists_nothing_and_says_so() {
    let dir = scratch("empty");
    assert_eq!(recovery::list(&dir.join("recovery"), &dir, &boot(), &[]), "no windows to recover\n");
}

#[test]
fn after_the_host_dies_each_of_the_other_conditions_still_refuses() {
    let k = kept("neg");
    k.host_dies();
    assert!(k.list().contains("\trecoverable\n"), "{}", k.list());
    assert!(recovery::list(&k.rec, &k.w.state_dir, &boot(), &[]).contains("its account acct is not available"));
    k.edit("t7", |v| v["boot"] = "1".into());
    assert!(k.list().contains("the Mac restarted"), "{}", k.list());
    k.edit("t7", |v| v["boot"] = boot().into());
    k.edit("t7", |v| v["cwd"] = "/no/such/folder".into());
    assert!(k.list().contains("is gone"), "{}", k.list());
    k.edit("t7", |v| v["cwd"] = k.w.home.display().to_string().into());
    // The recorded server pid now names a live process with the start time it had: the original is not gone.
    let me = std::process::id();
    k.edit("t7", |v| {
        v["server"]["pid"] = me.into();
        v["server"]["start"] = start_text(me).unwrap().into();
    });
    assert!(k.list().contains(&format!("its tmux server (pid {me}) is still running")), "{}", k.list());
    // A reused pid is told apart by its start time: a different start is a different process.
    k.edit("t7", |v| v["server"]["start"] = "1".into());
    assert!(k.list().contains("\trecoverable\n"), "{}", k.list());
    // Another live window holds the conversation.
    let doc = format!(r#"{{"address":"t3","supervisorPid":{me},"supervisorStart":"{}","conversationId":"{CONV}"}}"#, start_text(me).unwrap());
    std::fs::write(k.w.state_dir.join(format!("{me}.send-address-v1.json")), doc).unwrap();
    assert!(k.list().contains("the conversation is open in window t3"), "{}", k.list());
}

#[test]
fn recover_opens_the_same_conversation_strictly_in_a_new_server_and_marks_the_old_record() {
    let k = kept("happy");
    k.host_dies();
    let f = fake(&k.w.home, &k.w.state_dir, CONV);
    let (tmux, accounts, hosts, b) = (tmux_bin(), vec!["acct".to_string()], k.w.hosts(), boot());
    let got = recovery::recover(&ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts), "t7");
    kill_other_servers(&k.w.home);
    assert_eq!(got, Ok("t9".to_string()));
    let args = std::fs::read_to_string(f.out.join("args")).unwrap();
    assert_eq!(args.trim(), format!("claude --resume {CONV} --model opus --effort high"));
    assert_eq!(std::fs::read_to_string(f.out.join("strict")).unwrap().trim(), "1");
    // The new window is pinned to the account the record names, which `tally claude` then must land on.
    assert_eq!(std::fs::read_to_string(f.out.join("account")).unwrap().trim(), "acct");
    assert!(std::fs::read_to_string(k.rec.join("t7.json")).unwrap().contains(r#""recoveredTo":"t9""#));
    assert!(k.list().contains("it was already reopened as t9"));
}

#[test]
fn two_recovers_at_once_open_exactly_one_window() {
    let k = kept("race");
    k.host_dies();
    let f = fake(&k.w.home, &k.w.state_dir, CONV);
    let (tmux, accounts, hosts, b) = (tmux_bin(), vec!["acct".to_string()], k.w.hosts(), boot());
    let ctx = ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts);
    let (a, b) = std::thread::scope(|s| {
        let a = s.spawn(|| recovery::recover(&ctx, "t7"));
        let b = s.spawn(|| recovery::recover(&ctx, "t7"));
        (a.join().unwrap(), b.join().unwrap())
    });
    kill_other_servers(&k.w.home);
    assert_eq!([&a, &b].iter().filter(|r| r.is_ok()).count(), 1, "{a:?} {b:?}");
    assert_eq!(std::fs::read_to_string(f.out.join("launches")).unwrap().lines().count(), 1);
}

#[test]
fn an_unconfirmed_attempt_is_asked_about_again_and_never_opens_a_second_window() {
    let k = kept("attempt");
    k.host_dies();
    k.edit("t7", |v| v["attemptMs"] = recovery::now_ms().into());
    let f = fake(&k.w.home, &k.w.state_dir, "other-conversation");
    let (tmux, accounts, hosts, b) = (tmux_bin(), vec!["acct".to_string()], k.w.hosts(), boot());
    let err = recovery::recover(&ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts), "t7").unwrap_err();
    assert!(err.contains("has not shown up yet"), "{err}");
    assert!(!f.out.join("launches").exists(), "a second window was opened");
}

#[test]
fn a_refused_recover_opens_nothing_and_does_not_fall_back_to_a_new_conversation() {
    let k = kept("refuse");
    let f = fake(&k.w.home, &k.w.state_dir, CONV);
    let (tmux, accounts, hosts, b) = (tmux_bin(), vec!["acct".to_string()], k.w.hosts(), boot());
    // The host is still up: refused, and no window of any kind is started.
    let err = recovery::recover(&ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts), "t7").unwrap_err();
    assert!(err.contains("still running"), "{err}");
    assert!(recovery::recover(&ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts), "t99").unwrap_err().contains("no recovery record"));
    assert!(!f.out.join("launches").exists());
    let _ = tmux::find();
}

#[test]
fn the_record_count_is_capped_by_dropping_the_oldest_finished_window() {
    let k = kept("cap");
    for i in 0..recovery::MAX_RECORDS + 3 {
        let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(k.rec.join("t7.json")).unwrap()).unwrap();
        v["address"] = format!("old{i}").into();
        v["conversation"] = format!("conv-{i}").into();
        v["updatedMs"] = (1000 + i as u64).into();
        v["supervisor"]["start"] = "1".into();
        std::fs::write(k.rec.join(format!("old{i}.json")), serde_json::to_vec(&v).unwrap()).unwrap();
    }
    assert!(k.record("t7", "99999999-2222-3333-4444-555555555555"));
    let names: Vec<String> = std::fs::read_dir(&k.rec).unwrap().flatten().filter_map(|e| e.file_name().to_str().map(String::from)).filter(|n| n.ends_with(".json")).collect();
    assert!(names.len() <= recovery::MAX_RECORDS, "{}", names.len());
    assert!(names.contains(&"t7.json".to_string()) && !names.contains(&"old0.json".to_string()));
}

// ---- windows with no record: listed with why, read from what the supervisors already publish ----

struct Sleeper(std::process::Child);
impl Drop for Sleeper {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// A live process standing in for a supervisor, with its sidecar (and optionally its host record).
fn other_window(state: &Path, address: &str, provider: &str, native_kind: Option<&str>) -> Sleeper {
    let child = Sleeper(std::process::Command::new("/bin/sleep").arg("60").spawn().unwrap());
    let (pid, start) = (child.0.id(), start_text(child.0.id()).unwrap());
    std::fs::create_dir_all(state).unwrap();
    let doc = format!(r#"{{"address":"{address}","supervisorPid":{pid},"supervisorStart":"{start}","provider":"{provider}","checkout":"/work/x","conversationId":null}}"#);
    std::fs::write(state.join(format!("{pid}.send-address-v1.json")), doc).unwrap();
    if let Some(kind) = native_kind {
        let doc = format!(r#"{{"version":1,"supervisorPid":{pid},"supervisorStart":"{start}","kind":"{kind}","terminal":"t5"}}"#);
        std::fs::write(state.join(format!("{pid}.terminal-host-native-v1.json")), doc).unwrap();
    }
    child
}

fn list_of(state: &Path) -> String {
    recovery::list(&state.join("no-recovery-folder"), state, &boot(), &[])
}

#[test]
fn a_codex_window_is_listed_as_not_recoverable_with_its_reason() {
    let state = scratch("codex");
    let _w = other_window(&state, "t4", "codex", None);
    assert_eq!(list_of(&state), "t4\t-\t/work/x\tnot recoverable: Codex windows are not recorded, so their conversation cannot be reopened here\n");
}

#[test]
fn a_claude_window_in_an_ordinary_terminal_is_listed_as_not_recoverable() {
    let state = scratch("plain");
    let _w = other_window(&state, "t5", "claude", None);
    assert_eq!(list_of(&state), "t5\t-\t/work/x\tnot recoverable: it runs in an ordinary terminal, which keeps nothing to reopen once it closes\n");
}

#[test]
fn a_herdr_window_is_listed_as_not_recoverable_and_what_is_not_identified_is_not_listed() {
    let state = scratch("herdr");
    let _core = other_window(&state, "t6", "claude", Some("herdr_core"));
    let _tui = other_window(&state, "t7", "claude", Some("herdr_tui"));
    let _gemini = other_window(&state, "t8", "gemini", None);
    let text = list_of(&state);
    assert_eq!(text.lines().count(), 2, "{text}");
    assert!(text.contains("t6\t-\t/work/x\tnot recoverable: it runs in herdr, which keeps its own terminals; reopen it there\n"), "{text}");
    assert!(text.contains("t7\t") && !text.contains("t8"), "{text}");
}

#[test]
fn a_live_kept_claude_window_is_not_listed_twice_and_listing_writes_nothing() {
    let k = kept("noise");
    // Both folders a listing reads: what it may not do is write in either.
    let snap = |k: &Kept| {
        let of = |d: &Path| {
            let mut v: Vec<_> = std::fs::read_dir(d).unwrap().flatten().map(|e| (e.file_name(), e.metadata().unwrap().modified().unwrap())).collect();
            v.sort();
            v
        };
        (of(&k.rec), of(&k.w.state_dir))
    };
    let before = snap(&k);
    let text = k.list();
    assert_eq!(text.lines().count(), 1, "{text}");
    assert_eq!(snap(&k), before, "listing changed a file or made one");
}

#[test]
fn a_started_server_whose_supervisor_never_names_the_conversation_is_not_a_reopen() {
    let k = kept("spawned-only");
    k.host_dies();
    let f = fake(&k.w.home, &k.w.state_dir, "some-other-conversation");
    let (tmux, accounts, hosts, b) = (tmux_bin(), vec!["acct".to_string()], k.w.hosts(), boot());
    // Give tmux the same launch budget as the successful case. A timeout before
    // the stand-in publishes anything would not exercise the wrong conversation.
    let got = recovery::recover(&ctx(&k, &hosts, &b, &f.exe, &tmux, &accounts), "t7");
    let wrong_binding = std::fs::read_to_string(f.out.join("pid")).ok()
        .and_then(|pid| std::fs::read_to_string(k.w.state_dir.join(format!("{}.send-address-v1.json", pid.trim()))).ok());
    kill_other_servers(&k.w.home);
    assert!(wrong_binding.is_some_and(|doc| doc.contains("some-other-conversation")), "the stand-in published the other conversation");
    assert!(got.as_ref().is_err_and(|e| e.contains("has not taken the conversation yet")), "{got:?}");
    assert_eq!(std::fs::read_to_string(f.out.join("launches")).unwrap().lines().count(), 1, "tmux did start it");
    assert!(!std::fs::read_to_string(k.rec.join("t7.json")).unwrap().contains("recoveredTo"));
}

#[test]
fn only_a_claude_window_with_an_address_an_account_and_a_conversation_leaves_a_record() {
    let k = kept("eligible");
    let start = start_text(k.pid).unwrap();
    let ask = |provider: &str, address: Option<&str>, account: Option<&str>, conversation: Option<&str>| {
        recovery::record_if_eligible(&k.rec, &k.w.state_dir, provider, address, account, conversation, (k.pid, &start), (Some(k.pid), Some(&start)), &boot()).unwrap()
    };
    let new = "99999999-2222-3333-4444-555555555555";
    assert!(!ask("codex", Some("t7"), Some("acct"), Some(new)), "a Codex window is not recorded");
    assert!(!ask("claude", None, Some("acct"), Some(new)) && !ask("claude", Some("t7"), None, Some(new)) && !ask("claude", Some("t7"), Some("acct"), None));
    assert!(ask("claude", Some("t7"), Some("acct"), Some(new)), "the same call, eligible, writes the changed conversation");
}
