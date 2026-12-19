//! A herdr Core terminal, one fact at a time: `verify_core`, binding at publish, and direct reads.
//!
//! The core is the fixture in `common::herdr_core_fake` (replies shaped like hc 0.1.23's, in
//! tests/fixtures/herdr-core-0.1.23/); `hc` and `herdr` on PATH are stand-ins that only touch a marker.
#![allow(dead_code)]
mod common;
use common::herdr_core_fake::*;
use serde_json::Value;
use std::path::Path;
use std::time::Duration;
use tally_terminal_host::attach::{self, Plan, Refusal};
use tally_terminal_host::herdr_core::{self, BindFail, Fail, Screen, Terminal, World};
use tally_terminal_host::host::{self, HostEnv, HostKind};
use std::os::unix::net::UnixListener;

// ---- verify_core, one fact at a time ----

fn live_t7() -> Terminal {
    Terminal { address: "t7".into(), pid: Some(PROGRAM), created_ms: CREATED, live: true }
}

#[test]
fn each_fact_of_a_terminal_alone_makes_it_another_one() {
    let n = bound(Path::new("/x"), "C1");
    let ok = |t: &Terminal| herdr_core::verify_core(&n, "C1", t, SUP, &WORLD);
    assert_eq!(ok(&live_t7()), Ok(()));
    assert!(herdr_core::verify_core(&n, "C2", &live_t7(), SUP, &WORLD).is_err(), "core id");
    assert!(ok(&Terminal { address: "t8".into(), ..live_t7() }).is_err(), "address");
    assert!(ok(&Terminal { live: false, ..live_t7() }).is_err(), "finished");
    assert!(ok(&Terminal { pid: None, ..live_t7() }).is_err(), "no program");
    assert!(ok(&Terminal { pid: Some(9002), ..live_t7() }).is_err(), "pid");
    assert!(ok(&Terminal { created_ms: CREATED + 1, ..live_t7() }).is_err(), "created_ms");
    assert!(ok(&Terminal { pid: Some(9100), ..live_t7() }).is_err(), "pid and device both differ");
    let mut other_tty = bound(Path::new("/x"), "C1");
    other_tty.terminal_pid = Some(9100);
    assert_eq!(
        herdr_core::verify_core(&other_tty, "C1", &Terminal { pid: Some(9100), ..live_t7() }, SUP, &WORLD),
        Err("the herdr terminal's device is not the one this window runs on")
    );
    let mut elsewhere = bound(Path::new("/x"), "C1");
    elsewhere.tty = Some("/dev/ttys999".into());
    assert!(herdr_core::verify_core(&elsewhere, "C1", &live_t7(), SUP, &WORLD).is_err(), "published device");
    assert!(herdr_core::verify_core(&n, "C1", &live_t7(), 5555, &WORLD).is_err(), "a supervisor that is not running");
    let outside = World { under: |_, _| false, ..WORLD };
    assert!(herdr_core::verify_core(&n, "C1", &live_t7(), SUP, &outside).is_err(), "supervisor outside the terminal");
    let mut unbound = bound(Path::new("/x"), "C1");
    unbound.core_id = None;
    assert!(herdr_core::verify_core(&unbound, "C1", &live_t7(), SUP, &WORLD).is_err(), "an unbound record");
}

// ---- binding at publish ----

fn env_for(s: &Setup, tty: &str) -> HostEnv {
    HostEnv {
        hc_terminal_id: Some("t7".into()),
        hc_terminal_socket: Some(s.socket.display().to_string()),
        supervisor_tty: Some(tty.into()),
        ..HostEnv::default()
    }
}

#[test]
fn publish_binds_a_core_terminal_that_is_on_the_supervisors_own_device() {
    let s = setup("k");
    let _core = start(&s.socket, fixture());
    let hosts = s.state.join("hosts");
    assert_eq!(host::publish_with(&s.state, &hosts, SUP, START, &env_for(&s, TTY), &WORLD), HostKind::HerdrCore);
    let n = host::native_read(&s.state, SUP, START).unwrap();
    assert_eq!((n.core_id.as_deref(), n.terminal_pid, n.created_ms, n.tty.as_deref()), (Some("C1"), Some(PROGRAM), Some(CREATED), Some(TTY)));
    let d = host::describe(&s.state, SUP, START);
    assert_eq!((d.host, d.attach, d.read_screen), (HostKind::HerdrCore, true, false));
    assert!(matches!(attach::plan(&s.state, SUP, START, None), Plan::HerdrCore));
    nothing_ran();
}

#[test]
fn an_inherited_core_environment_for_another_device_is_unknown() {
    let s = setup("l");
    let _core = start(&s.socket, fixture());
    let hosts = s.state.join("hosts");
    // The process runs on /dev/ttys999; terminal t7's program is on /dev/ttys777.
    assert_eq!(host::publish_with(&s.state, &hosts, 9100, START, &env_for(&s, "/dev/ttys888"), &WORLD), HostKind::Unknown);
    assert_eq!(host::publish_with(&s.state, &hosts, SUP, START, &env_for(&s, "/dev/ttys999"), &WORLD), HostKind::Unknown);
    assert!(host::native_read(&s.state, SUP, START).unwrap().core_id.is_none());
}

#[test]
fn a_window_published_before_its_core_answered_is_bound_by_the_next_publish() {
    let s = setup("m");
    let hosts = s.state.join("hosts");
    assert_eq!(host::publish_with(&s.state, &hosts, SUP, START, &env_for(&s, TTY), &WORLD), HostKind::HerdrCore);
    let (kind, why) = match attach::plan(&s.state, SUP, START, None) {
        Plan::Refused(kind, why) => (kind, why),
        other => panic!("{other:?}"),
    };
    assert_eq!(kind, Refusal::UnsupportedHost);
    assert!(why.contains("not verified"), "{why}");
    assert!(!s.socket.exists(), "asking about a missing core made one");
    let _core = start(&s.socket, fixture());
    assert_eq!(host::publish_with(&s.state, &hosts, SUP, START, &env_for(&s, TTY), &WORLD), HostKind::HerdrCore);
    assert!(matches!(attach::plan(&s.state, SUP, START, None), Plan::HerdrCore));
    nothing_ran();
}

#[test]
fn bind_tells_a_core_that_is_not_there_from_a_terminal_that_is_not_ours() {
    let s = setup("n");
    assert!(matches!(herdr_core::bind(&s.socket, "t7", SUP, TTY, &WORLD), Err(BindFail::Unreachable(_))));
    let _core = start(&s.socket, fixture());
    assert!(matches!(herdr_core::bind(&s.socket, "t99", SUP, TTY, &WORLD), Err(BindFail::NotThis(_))));
    assert_eq!(herdr_core::bind(&s.socket, "t7", SUP, TTY, &WORLD).unwrap().core_id, "C1");
}

// ---- direct reads ----

#[test]
fn a_direct_read_gives_the_screen_and_never_starts_a_core() {
    let s = setup("o");
    assert!(matches!(herdr_core::read_screen(&s.socket, "t7", 0, SHORT), Err(Fail::Gone(_))));
    assert!(matches!(herdr_core::terminal_json(&s.socket, "t7", SHORT), Err(Fail::Gone(_))));
    assert!(!s.socket.exists());
    let _core = start(&s.socket, fixture());
    assert_eq!(herdr_core::read_screen(&s.socket, "t7", 0, SHORT).unwrap(), Screen::Whole("screen of t7".into()));
    let record: Value = serde_json::from_str(&herdr_core::terminal_json(&s.socket, "t7", SHORT).unwrap()).unwrap();
    assert_eq!((record["address"].as_str(), record["state"].as_str()), (Some("t7"), Some("live")));
    assert!(matches!(herdr_core::terminal_json(&s.socket, "t99", SHORT), Err(Fail::Refused { .. })));
    nothing_ran();
}

#[test]
fn a_read_the_core_marks_partial_keeps_its_text_as_partial_and_one_unmarked_is_an_error() {
    let s = setup("q");
    let _core = start(&s.socket, fixture());
    let partial = herdr_core::read_screen(&s.socket, "t-partial", 0, SHORT);
    assert!(partial.is_ok(), "{partial:?}");
    assert_eq!(partial.unwrap(), Screen::Partial("screen of t-partial".into()));
    assert!(matches!(herdr_core::read_screen(&s.socket, "t-noflag", 0, SHORT), Err(Fail::Refused { kind, .. }) if kind == "protocol"));
    nothing_ran();
}

#[test]
fn a_core_that_never_answers_is_cut_off_at_the_timeout() {
    let s = setup("p");
    // Accepts and says nothing: the read must end by itself, as a core that is not there.
    let listener = UnixListener::bind(&s.socket).unwrap();
    let held = std::thread::spawn(move || listener.accept().map(|(c, _)| c));
    let started = std::time::Instant::now();
    assert!(matches!(herdr_core::read_screen(&s.socket, "t7", 0, Duration::from_millis(300)), Err(Fail::Gone(_))));
    assert!(started.elapsed() < Duration::from_secs(2), "{:?}", started.elapsed());
    assert!(matches!(herdr_core::bind(&s.socket, "t7", SUP, TTY, &WORLD), Err(BindFail::Unreachable(_))));
    drop(held);
}
