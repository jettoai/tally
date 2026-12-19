//! A window in a herdr Core terminal: bound at publish, reconnected by Tally's own viewer.
//!
//! The core is a fixture on a unix socket in a scratch directory. Its replies are the shapes a real
//! hc 0.1.23 core sent (tests/fixtures/herdr-core-0.1.23/, recorded on an isolated core); the
//! fixture records every request, so "never asked" is a fact the tests read, not an assumption.
//! `hc` and `herdr` on PATH are stand-ins that only touch a marker file: nothing here may run them.
#![allow(dead_code)]
mod common;

use common::herdr_core_fake::*;
use common::{child, cooked_pty, drain, pty_pair, termios, wait_for};
use serde_json::json;
use std::io::Write;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tally_terminal_host::attach::{self, Plan};
use tally_terminal_host::host::Native;
use tally_terminal_host::viewer::{self, Io};

// ---- 16..22: the viewer ----

#[test]
fn a_herdr_core_window_comes_back_to_its_own_terminal() {
    let s = setup("a");
    let core = start(&s.socket, fixture());
    store(&s.state, &bound(&s.socket, "C1"));
    assert!(matches!(attach::plan(&s.state, SUP, START, None), Plan::HerdrCore));
    let run = view(&s.state, b"");
    assert_eq!((run.exit_code, run.message.as_str()), (0, ""));
    assert_eq!(run.shown, with_reset(PAINT));
    // One connection: who it is, who it is NOW, then the attach; each asks for the address, not a name.
    assert_eq!(core.methods(), ["hello", "terminal.get", "terminal.attach"]);
    assert_eq!(core.seen.connects.load(Ordering::SeqCst), 1);
    assert_eq!(core.asked(), ["t7"]);
    // `get` carries the address and nothing else, or it would count as the user having seen the terminal.
    assert_eq!(*core.seen.get_params.lock().unwrap(), [json!({"terminal": "t7"})]);
    // Each byte shown is given back as credit, or the core stops sending.
    wait_for("the credit", || core.seen.credits.lock().unwrap().len() == 1);
    assert_eq!(*core.seen.credits.lock().unwrap(), [8]);
    nothing_ran();
    // On a terminal of its own size the core is told that size, once.
    let s = setup("a2");
    let core = start(&s.socket, fixture());
    store(&s.state, &bound(&s.socket, "C1"));
    let (master, slave) = pty_pair();
    let ws = libc::winsize { ws_row: 37, ws_col: 111, ws_xpixel: 0, ws_ypixel: 0 };
    // SAFETY: TIOCSWINSZ reads a valid winsize.
    assert_eq!(unsafe { libc::ioctl(slave, libc::TIOCSWINSZ, &ws) }, 0);
    let ended = viewer::attach(&s.state, SUP, START, None, &Io { input: slave, output: slave, watch_resize: false }, &WORLD);
    assert_eq!(ended.exit_code, 0);
    assert_eq!(drain(master), with_reset(PAINT));
    let sent = core.seen.attach_params.lock().unwrap()[0].clone();
    assert_eq!((sent["cols"].as_u64(), sent["rows"].as_u64()), (Some(111), Some(37)));
    assert_eq!(*core.seen.applied.lock().unwrap(), [(111, 37)]);
}

#[test]
fn a_core_with_another_id_is_stale_and_paints_nothing() {
    let s = setup("b");
    let core = start(&s.socket, Fixture { core_id: "C2", ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(run.message.starts_with("stale_target:"), "{}", run.message);
    assert!(run.shown.is_empty());
    assert_eq!(core.methods(), ["hello"], "an attach was sent to a core that is not the one");
    nothing_ran();
}

/// The viewer asked who the terminal is and, being told it is not the one, did nothing else: no attach
/// (so no resize of the program the core now runs), nothing shown, nothing sent.
fn assert_refused_before_attach(core: &Core, run: &Run, exit_code: i32) {
    assert_eq!(run.exit_code, exit_code, "{}", run.message);
    assert_eq!(core.methods(), ["hello", "terminal.get"]);
    std::thread::sleep(Duration::from_millis(150));
    assert!(core.seen.attach_params.lock().unwrap().is_empty() && core.seen.applied.lock().unwrap().is_empty());
    assert_eq!((core.seen.resizes.load(Ordering::SeqCst), core.seen.closes.load(Ordering::SeqCst)), (0, 0));
    assert!(core.seen.typed.lock().unwrap().is_empty());
    assert!(run.shown.is_empty(), "something reached the screen before the terminal was proven");
    nothing_ran();
}

#[test]
fn a_kept_terminal_recovered_with_a_new_program_is_stale() {
    let s = setup("c");
    // Same core, same address, same created_ms (measured on hc 0.1.23), a new shell: pid 9002.
    let core = start(&s.socket, Fixture { terminals: vec![Term { pid: Some(9002), ..t7() }], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert!(run.message.contains("replaced"), "{}", run.message);
    assert_refused_before_attach(&core, &run, 4);
}

#[test]
fn an_identity_mismatch_never_attaches_or_resizes() {
    for (tag, published) in [
        ("c1", Native { created_ms: Some(CREATED + 1), ..bound(Path::new("/x"), "C1") }),
        ("c2", Native { tty: Some("/dev/ttys999".into()), ..bound(Path::new("/x"), "C1") }),
    ] {
        let s = setup(tag);
        let core = start(&s.socket, fixture());
        store(&s.state, &Native { socket: Some(s.socket.display().to_string()), ..published });
        assert_refused_before_attach(&core, &view(&s.state, b""), 4);
    }
}

#[test]
fn a_malformed_preflight_never_attaches() {
    let s = setup("c3");
    let core = start(&s.socket, Fixture { broken_get: true, ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    assert_refused_before_attach(&core, &view(&s.state, b""), 1);
}

#[test]
fn a_replacement_between_get_and_attach_is_closed_without_paint() {
    let s = setup("c4");
    // `get` still says pid 9001; by the time of the attach the program is 9002.
    let core = start(&s.socket, Fixture { attach_pid: Some(9002), ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(run.message.contains("replaced"), "{}", run.message);
    assert!(run.shown.is_empty(), "stream bytes reached the screen before the terminal was proven");
    assert_eq!(core.methods(), ["hello", "terminal.get", "terminal.attach"]);
    // The core resized once for the attach; the CLOSE lets it settle on whoever is left.
    wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
    assert_eq!((core.seen.applied.lock().unwrap().len(), core.seen.resizes.load(Ordering::SeqCst)), (1, 0));
    assert!(core.seen.typed.lock().unwrap().is_empty());
    nothing_ran();
}

#[test]
fn a_refused_attach_leaves_the_users_terminal_settings_alone() {
    let s = setup("d");
    let _core = start(&s.socket, Fixture { attach_pid: Some(9002), ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let (master, slave) = pty_pair();
    let before = termios(slave);
    let io = Io { input: slave, output: slave, watch_resize: false };
    let ended = viewer::attach(&s.state, SUP, START, None, &io, &WORLD);
    assert_eq!(ended.exit_code, 4);
    assert_eq!(termios(slave), before, "the terminal was switched to raw mode before the terminal was proven");
    assert_eq!(drain(master), b"", "bytes were written to the terminal");
}

#[test]
fn the_terminal_comes_back_as_it_was_after_a_session() {
    let s = setup("e");
    let _core = start(&s.socket, fixture());
    store(&s.state, &bound(&s.socket, "C1"));
    let (master, slave) = pty_pair();
    let before = termios(slave);
    let io = Io { input: slave, output: slave, watch_resize: false };
    let ended = viewer::attach(&s.state, SUP, START, None, &io, &WORLD);
    assert_eq!(ended.exit_code, 0);
    assert_eq!(termios(slave), before);
    assert_eq!(drain(master), with_reset(PAINT));
}

#[test]
fn a_same_named_terminal_is_never_attached_by_name() {
    let s = setup("f");
    let named = |address, live, pid| Term { address, name: Some("claude"), pid, live };
    let core = start(&s.socket, Fixture { terminals: vec![named("t3", false, None), named("t7", true, Some(PROGRAM))], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 0);
    assert_eq!(core.asked(), ["t7"], "the viewer asked for something other than the published address");
    nothing_ran();
}

#[test]
fn a_dead_core_is_stale_and_never_started() {
    let s = setup("g");
    store(&s.state, &bound(&s.socket, "C1"));
    // No socket file at all.
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(run.message.starts_with("stale_target:") && run.message.contains("does not start"), "{}", run.message);
    assert!(run.shown.is_empty());
    assert!(!s.socket.exists(), "something made the socket");
    // A socket file nobody listens on.
    drop(UnixListener::bind(&s.socket).unwrap());
    assert!(s.socket.exists());
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(UnixStream::connect(&s.socket).is_err(), "something listens on the socket now");
    nothing_ran();
}

#[test]
fn a_lost_stream_ends_the_viewer_without_redialing() {
    let s = setup("h");
    let core = start(&s.socket, Fixture { after_attach: vec![Out::Data(PAINT.to_vec()), Out::Hangup], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(run.message.contains("went away"), "{}", run.message);
    assert_eq!(run.shown, with_reset(PAINT), "the terminal was not reset after the core went away");
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(core.seen.connects.load(Ordering::SeqCst), 1, "the viewer dialed again");
    nothing_ran();
}

#[test]
fn a_terminal_ended_by_a_kill_is_not_a_clean_exit() {
    let s = setup("i");
    let _core = start(&s.socket, Fixture { after_attach: vec![Out::Close(CLOSE_KILLED)], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"");
    assert_eq!(run.exit_code, 4);
    assert!(run.message.contains("killed"), "{}", run.message);
}

#[test]
fn ctrl_backslash_detaches_and_leaves_the_program_running() {
    let s = setup("j");
    let core = start(&s.socket, Fixture { after_attach: vec![Out::Data(PAINT.to_vec())], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let run = view(&s.state, b"ab\x1cnever");
    assert_eq!(run.exit_code, 0);
    assert_eq!(run.shown, with_reset(PAINT));
    wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
    assert_eq!(*core.seen.typed.lock().unwrap(), b"ab", "keys typed up to the detach key are sent, none after it");
}

/// A session that stays open until its keys end it: one `Data` paint and nothing else.
fn open_session(tag: &str) -> (Setup, Core) {
    let s = setup(tag);
    let core = start(&s.socket, Fixture { after_attach: vec![Out::Data(PAINT.to_vec())], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    (s, core)
}

#[test]
fn extended_ctrl_backslash_detaches_in_every_encoding() {
    // ghostty answers ctrl+\ like this once a program turned kitty keys on (press, repeat, with lock keys).
    for (i, key) in [&b"\x1b[92;5u"[..], b"\x1b[92;5:1u", b"\x1b[92;69u", b"\x1b[92;133:2u", b"\x1b[27;5;92~"].into_iter().enumerate() {
        let (s, core) = open_session(&format!("enc{i}"));
        let run = view(&s.state, &[&b"ab"[..], key, b"never"].concat());
        let what = String::from_utf8_lossy(key).to_string();
        assert_eq!((run.exit_code, run.message.as_str()), (0, ""), "{what:?}");
        wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
        assert_eq!(*core.seen.typed.lock().unwrap(), b"ab", "{what:?}");
    }
}

#[test]
fn a_split_detach_sequence_is_never_forwarded() {
    let (s, core) = open_session("split");
    let ordinary: Vec<u8> = (0..4090).map(|i| b'a' + (i % 26) as u8).collect();
    let seen = core.seen.clone();
    let before = ordinary.clone();
    // The viewer reads 4096 bytes at most: the first read ends inside the sequence.
    let run = view_driven(&s.state, move |typed| {
        patiently(|| painted(&seen));
        typed.write_all(&[&before[..], b"\x1b[92;", b"5unever"].concat()).unwrap();
    });
    assert_eq!(run.exit_code, 0);
    wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
    assert!(*core.seen.typed.lock().unwrap() == ordinary, "a part of the detach sequence was sent to the program");
}

#[test]
fn other_key_sequences_are_forwarded_unchanged() {
    let (s, core) = open_session("other");
    let keys = b"\x1b[92;5:3u\x1b[92;7u\x1b[93;5u\x1b[92u\\\x1b".to_vec();
    let (seen, expected) = (core.seen.clone(), keys.clone());
    let early = Arc::new(AtomicBool::new(false)); // true: everything arrived and nothing had detached
    let early_in = early.clone();
    let run = view_driven(&s.state, move |typed| {
        patiently(|| painted(&seen));
        typed.write_all(&keys).unwrap();
        // Release, other modifiers, other keys, a plain backslash and a lone Esc (after its 50 ms) all pass.
        patiently(|| *seen.typed.lock().unwrap() == expected);
        let all_there = *seen.typed.lock().unwrap() == expected;
        early_in.store(all_there && seen.closes.load(Ordering::SeqCst) == 0, Ordering::SeqCst);
        typed.write_all(b"\x1c").unwrap();
    });
    assert!(early.load(Ordering::SeqCst), "the keys did not all arrive while the viewer was still attached");
    assert_eq!(run.exit_code, 0);
    wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
    assert_eq!(*core.seen.typed.lock().unwrap(), b"\x1b[92;5:3u\x1b[92;7u\x1b[93;5u\x1b[92u\\\x1b");
}

#[test]
fn detach_resets_remote_modes_before_restoring_termios() {
    // A first paint that turns on bracketed paste, the alternate screen, mouse, and kitty and xterm key modes.
    const FIRST: &[u8] = b"\x1b[?2004h\x1b[?1049h\x1b[?1000h\x1b[>5u\x1b[>4;2mPAINT";
    let s = setup("reset");
    let core = start(&s.socket, Fixture { after_attach: vec![Out::Data(FIRST.to_vec())], ..fixture() });
    store(&s.state, &bound(&s.socket, "C1"));
    let (master, slave) = cooked_pty();
    let before = termios(slave);
    let seen = core.seen.clone();
    let typist = std::thread::spawn(move || {
        patiently(|| painted(&seen));
        // SAFETY: a valid descriptor and one byte.
        unsafe { libc::write(master, b"\x1c".as_ptr().cast(), 1) };
    });
    let ended = viewer::attach(&s.state, SUP, START, None, &Io { input: slave, output: slave, watch_resize: false }, &WORLD);
    typist.join().unwrap();
    assert_eq!(ended.exit_code, 0);
    // The final "\r\n" is exact only if the reset was written while the terminal was still raw.
    assert_eq!(drain(master), with_reset(FIRST));
    assert_eq!(termios(slave), before);
}

#[test]
fn a_viewer_panic_resets_the_terminal_before_restoring_termios() {
    let (master, slave) = cooked_pty();
    let before = termios(slave);
    let io = Io { input: slave, output: slave, watch_resize: false };
    let unwound = std::panic::catch_unwind(|| viewer::holding(&io, || panic!("the viewer broke")));
    assert!(unwound.is_err());
    assert_eq!(drain(master), EXPECTED_RESET);
    assert_eq!(termios(slave), before);
}

// ---- children: this test binary run again as one named case, for what a process must show ----

/// What the child viewer case reports: the end, the previous SIGTERM action, its own pty.
#[derive(Debug)]
struct Child {
    exit: i32,
    action_restored: bool,
    old_action_runs: bool,
    termios_same: bool,
    shown: Vec<u8>,
}

/// Waits for the child to end (it is killed after 10 s) and reads what it wrote.
fn finish(mut kid: std::process::Child, result: &Path) -> Child {
    let started = std::time::Instant::now();
    loop {
        if let Some(status) = kid.try_wait().unwrap() {
            assert!(status.success(), "the child case failed: {status:?}");
            break;
        }
        if started.elapsed() > Duration::from_secs(10) {
            let _ = kid.kill();
            let _ = kid.wait();
            panic!("the viewer did not end");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let text = std::fs::read_to_string(result).unwrap();
    let field = |k: &str| text.lines().find_map(|l| l.strip_prefix(&format!("{k}="))).unwrap_or("").to_string();
    Child {
        exit: field("exit").parse().unwrap(),
        action_restored: field("restored") == "true",
        old_action_runs: field("old_runs") == "true",
        termios_same: field("termios_same") == "true",
        shown: std::fs::read(result.with_extension("shown")).unwrap(),
    }
}

static OLD_RUNS: AtomicBool = AtomicBool::new(false);
extern "C" fn old_sigterm(_: libc::c_int) {
    OLD_RUNS.store(true, Ordering::SeqCst);
}

/// The child half: a viewer on its own pty after a distinctive SIGTERM action is in place.
/// spec = `state|result|caller` (caller may be empty).
#[test]
fn viewer_child_case() {
    let Ok(spec) = std::env::var("HERDR_CHILD") else { return };
    let [state, result, caller] = spec.split('|').collect::<Vec<_>>()[..] else { panic!("{spec}") };
    // SAFETY: plain-data structs; the handler only stores into an atomic.
    let mut old: libc::sigaction = unsafe { std::mem::zeroed() };
    old.sa_sigaction = old_sigterm as extern "C" fn(libc::c_int) as libc::sighandler_t;
    old.sa_flags = libc::SA_RESTART;
    unsafe {
        libc::sigemptyset(&mut old.sa_mask);
        libc::sigaddset(&mut old.sa_mask, libc::SIGUSR1);
        libc::sigaction(libc::SIGTERM, &old, std::ptr::null_mut());
    }
    let (master, slave) = cooked_pty();
    let before = termios(slave);
    let io = Io { input: slave, output: slave, watch_resize: false };
    let ended = viewer::attach(Path::new(state), SUP, START, (!caller.is_empty()).then_some(caller), &io, &WORLD);
    let shown = drain(master);
    // SAFETY: as above; `now` is filled in by sigaction.
    let mut now: libc::sigaction = unsafe { std::mem::zeroed() };
    unsafe { libc::sigaction(libc::SIGTERM, std::ptr::null(), &mut now) };
    let restored = now.sa_sigaction == old.sa_sigaction
        && unsafe { libc::sigismember(&now.sa_mask, libc::SIGUSR1) } == 1
        && now.sa_flags & libc::SA_RESTART != 0;
    unsafe { libc::raise(libc::SIGTERM) };
    let report = format!(
        "exit={}\nrestored={restored}\nold_runs={}\ntermios_same={}\n",
        ended.exit_code,
        OLD_RUNS.load(Ordering::SeqCst),
        termios(slave) == before
    );
    std::fs::write(result, report).unwrap();
    std::fs::write(Path::new(result).with_extension("shown"), shown).unwrap();
    // Not back into the harness: nothing may be printed after the viewer's own output.
    unsafe { libc::_exit(0) };
}

#[test]
fn sigterm_resets_the_terminal_and_restores_the_previous_action() {
    let (s, core) = open_session("term");
    let result = s.state.join("report");
    let kid = child("viewer_child_case", format!("{}|{}|", s.state.display(), result.display()), &[]);
    wait_for("the first paint", || painted(&core.seen));
    // SAFETY: signals the child this test started.
    assert_eq!(unsafe { libc::kill(kid.id() as i32, libc::SIGTERM) }, 0);
    let c = finish(kid, &result);
    assert_eq!(c.exit, 143);
    assert!(c.action_restored, "the previous SIGTERM action did not come back");
    assert!(c.old_action_runs, "the previous SIGTERM handler is not the one that runs now");
    assert!(c.termios_same);
    assert_eq!(c.shown, with_reset(PAINT));
    wait_for("the close", || core.seen.closes.load(Ordering::SeqCst) == 1);
    assert!(core.seen.typed.lock().unwrap().is_empty());
}

/// The viewer of `spec` caller, with `HC_TERMINAL_SOCKET` as `env`, against a core that closes after its paint.
fn child_viewer(tag: &str, caller: &str, env: impl Fn(&Setup) -> Option<String>) -> (Core, Child) {
    let s = setup(tag);
    let core = start(&s.socket, fixture());
    store(&s.state, &bound(&s.socket, "C1"));
    let result = s.state.join("report");
    let kid = child("viewer_child_case", format!("{}|{}|{caller}", s.state.display(), result.display()), &[("HC_TERMINAL_SOCKET", env(&s))]);
    let c = finish(kid, &result);
    (core, c)
}

#[test]
fn a_self_attach_sends_caller_and_is_refused() {
    // This window's own core is the one at the target's socket: no env, the same path, an alias of it.
    for (tag, env) in [
        ("self1", (|_: &Setup| None) as fn(&Setup) -> Option<String>),
        ("self2", |s| Some(s.socket.display().to_string())),
        ("self3", |s| {
            let alias = s.socket.with_file_name("alias.sock");
            std::os::unix::fs::symlink(&s.socket, &alias).unwrap();
            Some(alias.display().to_string())
        }),
    ] {
        let (core, c) = child_viewer(tag, "t7", env);
        assert_eq!(c.exit, 1, "{tag}: {c:?}");
        assert_eq!(core.seen.attach_params.lock().unwrap()[0]["caller"], "t7", "{tag}: the caller was not sent");
        assert_eq!(*core.seen.get_params.lock().unwrap(), [json!({"terminal": "t7"})], "{tag}");
        assert!(core.seen.applied.lock().unwrap().is_empty(), "{tag}: the core resized for a refused attach");
        assert!(c.shown.is_empty() && c.termios_same, "{tag}: {c:?}");
    }
}

#[test]
fn a_caller_from_another_core_is_omitted() {
    let other = |s: &Setup| {
        let path = s.socket.with_file_name("other.sock");
        let listener = UnixListener::bind(&path).unwrap();
        std::mem::forget(listener); // the socket file stays for the child to look at
        Some(path.display().to_string())
    };
    let (core, c) = child_viewer("other1", "t7", other);
    assert_eq!(c.exit, 0, "{c:?}");
    let sent = core.seen.attach_params.lock().unwrap()[0].clone();
    assert!(sent.get("caller").is_none(), "a caller of another core was sent: {sent}");
    // A caller on this same core is still passed on.
    let (core, c) = child_viewer("other2", "t3", |_| None);
    assert_eq!(c.exit, 0, "{c:?}");
    assert_eq!(core.seen.attach_params.lock().unwrap()[0]["caller"], "t3");
}

#[test]
fn herdr_core_sources_never_spawn() {
    for (name, source) in [
        ("herdr_core.rs", include_str!("../src/herdr_core.rs")),
        ("viewer.rs", include_str!("../src/viewer.rs")),
        ("frame.rs", include_str!("../src/frame.rs")),
        ("proc_tty.rs", include_str!("../src/proc_tty.rs")),
        ("host.rs", include_str!("../src/host.rs")),
        ("attach.rs", include_str!("../src/attach.rs")),
    ] {
        for needle in ["Command::new", "process::Command", "std::process"] {
            assert!(!source.contains(needle), "{name} contains {needle}");
        }
    }
}
