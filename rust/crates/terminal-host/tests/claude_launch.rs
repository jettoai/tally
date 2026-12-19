//! `LaunchIdentity` end to end with real processes and real files: a stand-in child (`sh`) that runs the
//! real reporter below it, the real socket, the real kernel checks, and transcripts written to disk.
//! The answers are from the design: a report that comes early waits for the child and the file, a clear
//! masks the old conversation at once, a lost report distrusts it, a plan is asked again before it runs.
#![cfg(target_os = "macos")]

use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use tally_terminal_host::claude_start::binding::{Adoption, Evidence, HoldReason};
use tally_terminal_host::claude_start::current::{read, Projection};
use tally_terminal_host::claude_start::intent::{Intent, Kind, Verdict};
use tally_terminal_host::claude_start::peer::Stamp;
use tally_terminal_host::claude_start::reporter;
use tally_terminal_host::claude_start::{LaunchIdentity, Prepare, Statusline, NONCE_ENV, SOCKET_ENV};
use std::io::Write;

const X: &str = "aaaaaaaa-0000-4000-8000-00000000000a";
const Y: &str = "bbbbbbbb-0000-4000-8000-00000000000b";
const Z: &str = "cccccccc-0000-4000-8000-00000000000c";

fn me() -> Stamp {
    Stamp::of(std::process::id()).unwrap()
}

/// Acts as the hook when this test binary is started for it (the env names the work), otherwise a no-op.
#[test]
fn reporter_helper() {
    if let (Ok(nonce), Ok(socket), Ok(input), Ok(out)) = (std::env::var(NONCE_ENV), std::env::var(SOCKET_ENV), std::env::var("TALLY_TEST_INPUT"), std::env::var("TALLY_TEST_OUT")) {
        let outcome = reporter::run(&std::fs::read(input).unwrap(), &nonce, &socket);
        // whole or absent: the waiting side must never read a file that exists but is still empty
        std::fs::write(format!("{out}.tmp"), format!("{outcome:?}")).unwrap();
        std::fs::rename(format!("{out}.tmp"), out).unwrap();
    }
}

struct Rig {
    dir: PathBuf,
    home: PathBuf,
    cwd: PathBuf,
    id: LaunchIdentity,
    sh: Child,
    n: u32,
}

impl Rig {
    fn new(name: &str) -> Rig {
        let dir = PathBuf::from(format!("/private/tmp/tcl-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (home, cwd) = (dir.join("home"), dir.join("work"));
        std::fs::create_dir_all(home.join("projects/-work")).unwrap();
        std::fs::create_dir_all(&cwd).unwrap();
        let exe = std::env::current_exe().unwrap();
        let (id, spawn) = LaunchIdentity::prepare(Prepare { exe: exe.to_str().unwrap(), supervisor: me(), base: dir.clone(), max_between: 0, cwd: cwd.clone(), config_home: home.clone() }, &[]).unwrap();
        // the stand-in child reports once per line it is handed (the line names the input file)
        let sh = Command::new("/bin/sh")
            .args(["-c", r#"while read f; do TALLY_TEST_INPUT="$f" TALLY_TEST_OUT="$f.out" "$0" --exact reporter_helper >/dev/null 2>&1; done"#])
            .arg(exe)
            .envs(spawn.env.iter().cloned())
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        Rig { dir, home, cwd, id, sh, n: 0 }
    }
    fn path(&self, id: &str) -> String {
        format!("{}/projects/-work/{id}.jsonl", self.home.display())
    }
    fn write(&self, id: &str) {
        std::fs::write(self.path(id), format!("{{\"type\":\"user\",\"sessionId\":\"{id}\"}}\n")).unwrap();
    }
    /// The child reports one SessionStart and the report has been answered.
    fn say(&mut self, source: &str, id: &str) {
        self.n += 1;
        let input = self.dir.join(format!("in{}", self.n));
        let body = format!(r#"{{"session_id":"{id}","transcript_path":"{}","cwd":"{}","hook_event_name":"SessionStart","source":"{source}"}}"#, self.path(id), self.cwd.display());
        std::fs::write(&input, body).unwrap();
        writeln!(self.sh.stdin.as_mut().unwrap(), "{}", input.display()).unwrap();
        let out = PathBuf::from(format!("{}.out", input.display()));
        let t = Instant::now();
        while !out.exists() && t.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(std::fs::read_to_string(&out).unwrap_or_default(), "Accepted", "{source} {id}");
    }
    fn attach(&self) {
        self.id.attach(Stamp::of(self.sh.id()).unwrap());
    }
    fn poll(&self) -> Adoption {
        self.id.poll(None)
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        drop(self.sh.stdin.take());
        let _ = self.sh.wait();
        self.id.close();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn bind(id: &str, path: &str, revision: u64) -> Adoption {
    Adoption::Bind { id: id.into(), path: path.into(), evidence: Evidence::SessionStart, revision }
}

#[test]
fn an_early_report_waits_for_the_child_and_then_for_the_file_and_then_binds_once() {
    let mut r = Rig::new("early");
    r.say("startup", X);
    // the child is not known yet: nothing is judged and nothing is dropped
    assert_eq!(r.poll(), Adoption::NoChange);
    assert_eq!(r.poll(), Adoption::NoChange);
    assert_eq!(r.id.foreign(), 0);
    r.attach();
    assert_eq!(r.poll(), Adoption::Hold { reason: HoldReason::Transition, revision: 1 });
    assert!(r.id.blocked());
    // a half-written file is still a wait
    std::fs::write(r.path(X), "{\"sessionId\":\"aaa").unwrap();
    assert_eq!(r.poll(), Adoption::Hold { reason: HoldReason::Transition, revision: 1 });
    r.write(X);
    let path = r.path(X);
    assert_eq!(r.poll(), bind(X, &path, 2));
    assert!(!r.id.blocked());
    assert_eq!(r.poll(), Adoption::NoChange);
    // the same event reported again moves nothing
    r.say("startup", X);
    assert_eq!(r.poll(), Adoption::NoChange);
    assert_eq!(r.id.revision(), 2);
    // the verified answer is published and read back through the real file, and closing takes it away
    let published = r.dir.join("pub");
    std::fs::create_dir_all(&published).unwrap();
    r.id.publish(&published).unwrap();
    let sup = me();
    assert!(matches!(read(&published, &sup), Projection::Verified { ref id, revision: 2, .. } if id == X));
    r.id.close();
    assert_eq!(read(&published, &sup), Projection::Absent);
    assert!(!r.id.socket().exists());
}

#[test]
fn consecutive_clears_through_the_real_channel_never_adopt_the_one_in_between() {
    let mut r = Rig::new("clears");
    r.attach();
    r.write(X);
    r.say("startup", X);
    let px = r.path(X);
    assert_eq!(r.poll(), bind(X, &px, 1));
    r.say("clear", Y);
    assert_eq!(r.poll(), Adoption::Hold { reason: HoldReason::Transition, revision: 2 });
    let published = r.dir.join("pub");
    std::fs::create_dir_all(&published).unwrap();
    r.id.publish(&published).unwrap();
    assert_eq!(read(&published, &me()), Projection::Held { revision: 2 }, "a held window does not publish the old answer");
    r.say("clear", Z);
    r.write(Y); // Y's file arrives late
    assert_eq!(r.poll(), Adoption::Hold { reason: HoldReason::Transition, revision: 2 });
    r.write(Z);
    let pz = r.path(Z);
    assert_eq!(r.poll(), bind(Z, &pz, 3));
}

#[test]
fn a_bound_file_swapped_without_any_report_is_caught_when_the_plan_is_checked_again() {
    let mut r = Rig::new("swap");
    r.attach();
    r.write(X);
    r.say("startup", X);
    r.poll();
    let asked = Intent { kind: Kind::Request, id: X.into(), revision: r.id.revision(), token: 5 };
    assert_eq!(r.id.recheck(None, &asked, 5, true, [None, None]).verdict, Verdict::Apply);
    // a new file of the same name takes its place
    std::fs::rename(r.path(X), r.dir.join("old")).unwrap();
    r.write(X);
    let got = r.id.recheck(None, &asked, 5, true, [None, None]);
    assert_eq!(got.verdict, Verdict::Wait);
    assert_eq!(got.adoption, Adoption::Hold { reason: HoldReason::Replaced, revision: 2 });
    // a clear into Y that is verified cancels the request made for X
    r.say("clear", Y);
    r.write(Y);
    let got = r.id.recheck(None, &asked, 5, true, [None, None]);
    assert_eq!(got.verdict, Verdict::Cancel("conversation_changed"));
}

// Which request a change of conversation voids, through the real channel (C1 of the switch-account closing review):
// the one that was judged, never one written since.

#[test]
fn a_request_written_after_the_one_judged_and_before_the_clear_is_taken_in_is_not_voided() {
    for slot in ["switch", "model"] {
        let mut r = Rig::new(&format!("replaced-{slot}"));
        r.attach();
        r.write(X);
        r.say("startup", X);
        r.poll();
        let on_file = |e: u64| if slot == "switch" { [Some(e), None] } else { [None, Some(e)] };
        let named = |v: tally_terminal_host::claude_start::intent::Voided| if slot == "switch" { v.switch } else { v.model };
        r.id.note_request(on_file(100)[0], on_file(100)[1]);
        // the window is cleared into Y; a request (101) replaced the one judged (100) before this look
        r.say("clear", Y);
        r.write(Y);
        let asked = Intent { kind: Kind::Request, id: X.into(), revision: 1, token: 1 };
        let got = r.id.recheck(None, &asked, 2, false, on_file(101));
        assert_eq!(got.verdict, Verdict::Cancel("superseded"), "{slot}");
        assert_eq!(named(r.id.take_voided()), Some(100), "{slot}: the void names the request that was judged");
        // 101 was looked at once the report was in: it is about Y, so it stays in Y and goes when the window leaves Y
        r.say("clear", Z);
        r.write(Z);
        assert!(matches!(r.poll(), Adoption::Bind { .. }));
        assert_eq!(named(r.id.take_voided()), Some(101), "{slot}: asked in Y, void in Z");
    }
}

#[test]
fn leaving_for_an_empty_window_voids_a_request_asked_while_the_window_was_in_doubt() {
    let mut r = Rig::new("leave-held");
    r.attach();
    r.write(X);
    r.say("startup", X);
    r.poll();
    // a clear whose file is not there yet: the window is in doubt, and the request shows up in it
    r.say("clear", Y);
    assert_eq!(r.poll(), Adoption::Hold { reason: HoldReason::Transition, revision: 2 });
    r.id.note_request(Some(100), Some(200));
    assert!(r.id.blocked());
    let v = r.id.leave_conversation();
    assert_eq!((v.switch, v.model), (Some(100), Some(200)));
}

#[test]
fn the_status_line_is_the_other_witness_and_the_two_cannot_both_win() {
    let mut r = Rig::new("both");
    r.attach();
    r.write(X);
    r.write(Y);
    let sl = |id: &str, r: &Rig| Statusline { id: id.into(), path: r.path(id) };
    // the status line alone binds with its own word
    assert_eq!(r.id.poll(Some(&sl(X, &r))), Adoption::Bind { id: X.into(), path: r.path(X), evidence: Evidence::Statusline, revision: 1 });
    // SessionStart then names Y while the sidecar still says X: the old sidecar is not a witness against it
    r.say("clear", Y);
    assert_eq!(r.id.poll(Some(&sl(X, &r))), bind(Y, &r.path(Y), 2));
    // a status line that names something else than a fresh SessionStart holds
    r.say("compact", Y);
    assert_eq!(r.id.poll(Some(&sl(X, &r))), Adoption::NoChange);
    r.write(Z);
    assert_eq!(r.id.poll(Some(&sl(Z, &r))), Adoption::Hold { reason: HoldReason::Conflict, revision: 3 });
    // a status line path outside the account's projects names nothing
    let alien = Statusline { id: Z.into(), path: format!("/elsewhere/projects/-work/{Z}.jsonl") };
    assert_eq!(r.id.poll(Some(&alien)), Adoption::Hold { reason: HoldReason::Conflict, revision: 3 }, "no new claim, the hold stands");
}

#[test]
fn a_full_queue_distrusts_the_old_binding() {
    let dir = PathBuf::from(format!("/private/tmp/tcl-full-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let exe = std::env::current_exe().unwrap();
    let parent = Stamp::of(unsafe { libc::getppid() } as u32).unwrap();
    let (id, spawn) = LaunchIdentity::prepare(Prepare { exe: exe.to_str().unwrap(), supervisor: parent, base: dir.clone(), max_between: 0, cwd: dir.clone(), config_home: dir.clone() }, &[]).unwrap();
    let nonce = spawn.env[0].1.clone();
    let socket = spawn.env[1].1.clone();
    let body = format!(r#"{{"session_id":"{X}","transcript_path":"/x","cwd":"/x","hook_event_name":"SessionStart","source":"startup"}}"#);
    id.attach(me());
    assert_eq!(id.poll(None), Adoption::NoChange);
    for _ in 0..17 {
        let _ = reporter::run(body.as_bytes(), &nonce, &socket);
    }
    assert_eq!(id.poll(None), Adoption::Hold { reason: HoldReason::Lost, revision: 1 });
    assert!(id.blocked() && id.lost() == 1);
    // counted once: the same loss does not hold again
    assert_eq!(id.poll(None), Adoption::Hold { reason: HoldReason::Lost, revision: 1 });
    id.close();
    let _ = std::fs::remove_dir_all(&dir);
}
