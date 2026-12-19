//! The report channel end to end, with real processes: a reporter below a stand-in child below this
//! test (the supervisor), and the ways a report must NOT be taken. Expected answers are written from
//! the design (a report counts only from the process this spawn started; early ones wait; a full
//! queue is counted, not hidden), not computed by the code under test.
#![cfg(target_os = "macos")]

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use tally_terminal_host::claude_start::channel::{Channel, Config, MAX_PENDING};
use tally_terminal_host::claude_start::peer::Stamp;
use tally_terminal_host::claude_start::reporter::{self, Outcome};
use tally_terminal_host::claude_start::{LaunchIdentity, Prepare, NONCE_ENV, SOCKET_ENV};

const ID: &str = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

fn me() -> Stamp {
    Stamp::of(std::process::id()).unwrap()
}

fn scratch(name: &str) -> PathBuf {
    let d = PathBuf::from(format!("/private/tmp/tcs-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn input(session: &str) -> String {
    format!(r#"{{"session_id":"{session}","transcript_path":"/h/projects/p/{session}.jsonl","cwd":"/p","hook_event_name":"SessionStart","source":"startup","prompt":"SYNTHETIC-SECRET"}}"#)
}

/// Acts as the hook when this test binary is started for it (the env names the work), otherwise a no-op.
#[test]
fn reporter_helper() {
    if let (Ok(nonce), Ok(socket), Ok(out)) = (std::env::var(NONCE_ENV), std::env::var(SOCKET_ENV), std::env::var("TALLY_TEST_OUT")) {
        let outcome = reporter::run(input(&std::env::var("TALLY_TEST_ID").unwrap()).as_bytes(), &nonce, &socket);
        std::fs::write(out, format!("{outcome:?}")).unwrap();
    }
}

/// `sh` (the stand-in child) runs the reporter below it, then waits on its stdin until released.
struct Stand {
    sh: Child,
    out: PathBuf,
}

impl Stand {
    fn start(dir: &Path, env: &[(String, String)], id: &str) -> Stand {
        let out = dir.join(format!("outcome-{id}"));
        let exe = std::env::current_exe().unwrap();
        let sh = Command::new("/bin/sh")
            .args(["-c", r#""$0" --exact reporter_helper >/dev/null 2>&1; read x"#])
            .arg(exe)
            .envs(env.iter().cloned())
            .env("TALLY_TEST_OUT", &out)
            .env("TALLY_TEST_ID", id)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        Stand { sh, out }
    }
    fn stamp(&self) -> Stamp {
        Stamp::of(self.sh.id()).unwrap()
    }
    fn outcome(&self) -> String {
        let t = Instant::now();
        while !self.out.exists() && t.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(50));
        }
        std::fs::read_to_string(&self.out).unwrap_or_else(|_| "no outcome".into())
    }
    fn release(mut self) {
        drop(self.sh.stdin.take());
        let _ = self.sh.wait();
    }
}

fn identity(dir: &Path) -> (LaunchIdentity, Vec<(String, String)>) {
    let exe = std::env::current_exe().unwrap();
    let (id, spawn) = LaunchIdentity::prepare(Prepare { exe: exe.to_str().unwrap(), supervisor: me(), base: dir.to_path_buf(), max_between: 0, cwd: "/".into(), config_home: "/".into() }, &[]).unwrap();
    (id, spawn.env)
}

#[test]
fn a_report_from_below_the_child_is_taken_whether_it_comes_before_or_after_the_child_is_known() {
    let dir = scratch("order");
    for early in [true, false] {
        let (id, env) = identity(&dir);
        let stand = Stand::start(&dir, &env, ID);
        if !early {
            id.attach(stand.stamp());
        }
        assert_eq!(stand.outcome(), "Accepted");
        if early {
            // nothing is published and nothing is dropped before the child is known
            assert!(id.reports().is_empty());
            assert!(id.reports().is_empty(), "a second look must not lose it");
            assert_eq!(id.foreign(), 0);
            id.attach(stand.stamp());
        }
        let got = id.reports();
        assert_eq!(got.len(), 1, "early={early}");
        assert_eq!((got[0].packet.session_id.as_str(), got[0].packet.source.as_str(), got[0].packet.cwd.as_str()), (ID, "startup", "/p"));
        assert!(id.reports().is_empty(), "a report is handed out once");
        assert!(!format!("{:?}", got[0]).contains("SYNTHETIC-SECRET"), "only the naming fields travel");
        stand.release();
        id.close();
        let _ = std::fs::remove_file(dir.join(format!("outcome-{ID}")));
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_report_from_another_child_or_a_reused_pid_is_counted_and_never_returned() {
    let dir = scratch("other");
    // a sibling that stands where the child should
    let sibling = Command::new("/bin/sh").args(["-c", "read x"]).stdin(Stdio::piped()).spawn().unwrap();
    let sibling_stamp = Stamp::of(sibling.id()).unwrap();
    let (id, env) = identity(&dir);
    let stand = Stand::start(&dir, &env, ID);
    let real = stand.stamp();
    assert_eq!(stand.outcome(), "Accepted");
    id.attach(sibling_stamp);
    assert!(id.reports().is_empty());
    assert_eq!(id.foreign(), 1);
    // the same pid with another start time is another process
    let (id2, env2) = identity(&dir);
    let stand2 = Stand::start(&dir, &env2, "9f9f9f9f-0000-4000-8000-000000000001");
    assert_eq!(stand2.outcome(), "Accepted");
    id2.attach(Stamp { pid: stand2.stamp().pid, start: "1".into() });
    assert!(id2.reports().is_empty());
    assert_eq!(id2.foreign(), 1);
    let _ = real;
    stand.release();
    stand2.release();
    let mut sibling = sibling;
    drop(sibling.stdin.take());
    let _ = sibling.wait();
    id.close();
    id2.close();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_nested_claude_two_steps_below_the_child_is_not_the_child_unless_the_chain_says_so() {
    let dir = scratch("nested");
    let (id, env) = identity(&dir);
    // sh (child) -> sh (a tool the child ran) -> reporter: one step too many for max_between 0
    let out = dir.join("outcome-nested");
    let exe = std::env::current_exe().unwrap();
    let mut sh = Command::new("/bin/sh")
        .args(["-c", r#"/bin/sh -c '"$0" --exact reporter_helper >/dev/null 2>&1; true' "$0"; read x"#])
        .arg(exe)
        .envs(env.iter().cloned())
        .env("TALLY_TEST_OUT", &out)
        .env("TALLY_TEST_ID", ID)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    let t = Instant::now();
    while !out.exists() && t.elapsed() < Duration::from_secs(20) {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(std::fs::read_to_string(&out).unwrap_or_default(), "Accepted");
    id.attach(Stamp::of(sh.id()).unwrap());
    assert!(id.reports().is_empty());
    assert_eq!(id.foreign(), 1);
    drop(sh.stdin.take());
    let _ = sh.wait();
    id.close();
    let _ = std::fs::remove_dir_all(&dir);
}

fn channel(dir: &Path, supervisor: Stamp, exe: &Path) -> (Channel, String) {
    let ch = Channel::open(Config { nonce: "n0nce".into(), supervisor, reporter_exe: exe.to_path_buf(), base: dir.to_path_buf() }).unwrap();
    let socket = ch.path.display().to_string();
    (ch, socket)
}

fn parent() -> Stamp {
    Stamp::of(unsafe { libc::getppid() } as u32).unwrap()
}

#[test]
fn a_report_is_refused_for_each_thing_that_is_wrong_with_its_sender() {
    let dir = scratch("refuse");
    let me_exe = std::env::current_exe().unwrap();
    let body = input(ID);
    // wrong nonce
    let (ch, sock) = channel(&dir, parent(), &me_exe);
    assert_eq!(reporter::run(body.as_bytes(), "other", &sock), Outcome::Rejected);
    assert_eq!(ch.refusals(), ["wrong_nonce_or_pid"]);
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Accepted);
    assert_eq!(ch.take().len(), 1);
    drop(ch);
    // an executable that is not the one this spawn runs
    let (ch, sock) = channel(&dir, parent(), Path::new("/bin/ls"));
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Rejected);
    assert_eq!(ch.refusals(), ["foreign_executable"]);
    assert!(ch.take().is_empty());
    drop(ch);
    // a supervisor this sender does not run under (a process that is nobody's ancestor of ours)
    let stranger = Command::new("/bin/sh").args(["-c", "read x"]).stdin(Stdio::piped()).spawn().unwrap();
    let (ch, sock) = channel(&dir, Stamp::of(stranger.id()).unwrap(), &me_exe);
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Rejected);
    assert_eq!(ch.refusals(), ["chain_unproven"]);
    // the right pid with the wrong start time of the supervisor
    drop(ch);
    let (ch, sock) = channel(&dir, Stamp { pid: parent().pid, start: "1".into() }, &me_exe);
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Rejected);
    assert_eq!(ch.refusals(), ["chain_unproven"]);
    drop(ch);
    let mut stranger = stranger;
    drop(stranger.stdin.take());
    let _ = stranger.wait();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_full_queue_counts_what_it_dropped() {
    let dir = scratch("full");
    let (ch, sock) = channel(&dir, parent(), &std::env::current_exe().unwrap());
    let body = input(ID);
    for _ in 0..MAX_PENDING {
        assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Accepted);
    }
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Rejected);
    assert_eq!((ch.lost(), ch.take().len()), (1, MAX_PENDING));
    // after the supervisor looked, there is room again
    assert_eq!(reporter::run(body.as_bytes(), "n0nce", &sock), Outcome::Accepted);
    drop(ch);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_short_or_oversized_or_silent_sender_does_not_wedge_the_channel() {
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;
    let dir = scratch("wedge");
    let (ch, sock) = channel(&dir, parent(), &std::env::current_exe().unwrap());
    // half a line and then nothing: refused at the deadline, not waited on forever
    let mut half = UnixStream::connect(&sock).unwrap();
    half.write_all(br#"{"v":1,"nonce":"n0n"#).unwrap();
    let t = Instant::now();
    let mut answer = String::new();
    half.read_to_string(&mut answer).unwrap();
    assert_eq!(answer, "no\n");
    assert!(t.elapsed() < Duration::from_secs(3), "{:?}", t.elapsed());
    // a line past the size limit
    let mut big = UnixStream::connect(&sock).unwrap();
    big.write_all(&vec![b'a'; 20_000]).unwrap();
    let mut answer = String::new();
    big.read_to_string(&mut answer).unwrap();
    assert_eq!(answer, "no\n");
    // a connection that only closes
    drop(UnixStream::connect(&sock).unwrap());
    // and the next honest report still goes through
    assert_eq!(reporter::run(input(ID).as_bytes(), "n0nce", &sock), Outcome::Accepted);
    // the connection that only closed is gone before its sender can be read: either word is a refusal
    let refusals = ch.refusals();
    assert_eq!(refusals[..2], ["unreadable", "unreadable"]);
    assert!(matches!(refusals[2], "unreadable" | "peer_unknown") && refusals.len() == 3, "{refusals:?}");
    drop(ch);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_socket_is_private_and_closing_removes_only_its_own_files() {
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch("close");
    std::fs::write(dir.join("keep.txt"), "mine").unwrap();
    let (mut ch, sock) = channel(&dir, parent(), &std::env::current_exe().unwrap());
    let folder = Path::new(&sock).parent().unwrap().to_path_buf();
    assert_eq!(std::fs::metadata(&folder).unwrap().permissions().mode() & 0o777, 0o700);
    assert_eq!(std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(sock.len() < 104, "a unix socket path must stay short: {sock}");
    ch.close();
    assert!(!Path::new(&sock).exists() && !folder.exists());
    assert_eq!(std::fs::read_to_string(dir.join("keep.txt")).unwrap(), "mine");
    // a report of an older spawn finds nobody
    assert_eq!(reporter::run(input(ID).as_bytes(), "n0nce", &sock), Outcome::Unreachable);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn every_spawn_gets_its_own_nonce_and_socket_and_the_env_holds_no_user_settings() {
    let dir = scratch("fresh");
    let exe = std::env::current_exe().unwrap();
    let theirs = vec!["--settings".to_string(), r#"{"apiKeyHelper":"SYNTHETIC-SECRET"}"#.to_string()];
    let prep = |args: &[String]| LaunchIdentity::prepare(Prepare { exe: exe.to_str().unwrap(), supervisor: me(), base: dir.clone(), max_between: 0, cwd: "/".into(), config_home: "/".into() }, args).unwrap();
    let (a, sa) = prep(&theirs);
    let (b, sb) = prep(&theirs);
    assert_ne!(sa.env, sb.env);
    assert_ne!(a.socket(), b.socket());
    for env in [&sa.env, &sb.env] {
        assert!(env.iter().all(|(_, v)| !v.contains("SYNTHETIC-SECRET")));
        assert_eq!(env.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), [NONCE_ENV, SOCKET_ENV]);
    }
    // the user's settings were an inline JSON, so the group went into it
    assert!(sa.args[1].contains("claude-session-hook") && sa.args[1].contains("SYNTHETIC-SECRET") && sa.skipped.is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_report_that_claims_a_pid_other_than_its_senders_is_refused() {
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;
    let dir = scratch("pid");
    let (ch, sock) = channel(&dir, parent(), &std::env::current_exe().unwrap());
    let mut packet = reporter::packet_from(input(ID).as_bytes(), "n0nce", std::process::id()).unwrap();
    packet.pid += 1;
    let mut s = UnixStream::connect(&sock).unwrap();
    s.write_all(format!("{}\n", serde_json::to_string(&packet).unwrap()).as_bytes()).unwrap();
    let mut answer = String::new();
    s.read_to_string(&mut answer).unwrap();
    assert_eq!((answer.as_str(), ch.refusals()), ("no\n", vec!["wrong_nonce_or_pid"]));
    assert!(ch.take().is_empty());
    drop(ch);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_spawn_whose_socket_folder_cannot_be_made_fails_whole_and_makes_nothing() {
    let missing = Path::new("/private/tmp/tcs-no-such-base").join("deeper");
    let exe = std::env::current_exe().unwrap();
    let got = LaunchIdentity::prepare(Prepare { exe: exe.to_str().unwrap(), supervisor: me(), base: missing.clone(), max_between: 0, cwd: "/".into(), config_home: "/".into() }, &["--model".to_string(), "m".to_string()]);
    // the caller then spawns with its own arguments and has no extra evidence; nothing is left behind
    assert!(got.is_err());
    assert!(!missing.exists() && !missing.parent().unwrap().exists());
}
