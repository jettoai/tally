//! Gemini screen state over screens recorded from a real Gemini CLI 0.35.3 in a herdr 0.9.1 pane
//! (tests/fixtures/gemini-0.35.3/: the raw replies of `pane.list`, `pane.process_info` and
//! `pane.read`, user and host names replaced). Every case goes through `census` and `observe`,
//! the same two calls `census_here` makes; only the process table, the clock and herdr are fakes.

use crate::catalog::Provider;
use crate::env::Env;
use crate::gemini_screen::{observe, Herdr, Screens, BUDGET, MAX_WINDOWS};
use crate::proc::{Probe, ProcRow};
use crate::registry::Fs;
use crate::tests::{row, FakeProbe};
use crate::{census, Census, Inputs, Observation};
use serde_json::Value;
use std::cell::{Cell, RefCell};
use std::path::Path;
use std::time::{Duration, Instant};
use tally_terminal_host::herdr_tui::Detection;

macro_rules! rec {
    ($n:literal) => {
        (
            include_str!(concat!("../tests/fixtures/gemini-0.35.3/", $n, ".read_detection.json")),
            include_str!(concat!("../tests/fixtures/gemini-0.35.3/", $n, ".process_info.json")),
            include_str!(concat!("../tests/fixtures/gemini-0.35.3/", $n, ".list.json")),
        )
    };
}

/// What `read_detection` hands back for one recorded state.
pub(crate) fn recorded(name: &str) -> Detection {
    let (read, info, list) = match name {
        "working" => rec!("working"),
        "blocked" => rec!("blocked"),
        "input-empty" => rec!("input-empty"),
        "input-draft" => rec!("input-draft"),
        "quote-history" => rec!("quote-history"),
        "shell-box-quote" => rec!("shell-box-quote"),
        "foreground-other" => rec!("foreground-other"),
        "typed-line" => rec!("typed-line"),
        "wrapped-line" => rec!("wrapped-line"),
        "slash-menu" => rec!("slash-menu"),
        "at-menu" => rec!("at-menu"),
        "at-mid-line-menu" => rec!("at-mid-line-menu"),
        "bang-mode" => rec!("bang-mode"),
        "after-enter-working" => rec!("after-enter-working"),
        "idle-after-cancel" => rec!("idle-after-cancel"),
        other => panic!("no recording named {other}"),
    };
    let (read, info, list): (Value, Value, Value) = (serde_json::from_str(read).unwrap(), serde_json::from_str(info).unwrap(), serde_json::from_str(list).unwrap());
    let foreground: Vec<u32> = info["result"]["process_info"]["foreground_processes"].as_array().unwrap().iter().map(|p| p["pid"].as_u64().unwrap() as u32).collect();
    Detection {
        text: read["result"]["read"]["text"].as_str().unwrap().to_string(),
        truncated: read["result"]["read"]["truncated"].as_bool().unwrap(),
        scrolled_back: list["result"]["panes"][0]["scroll"]["offset_from_bottom"].as_u64().unwrap() != 0,
        foreground_before: foreground.clone(),
        foreground_after: foreground,
    }
}

struct NoFs;
impl Fs for NoFs {
    fn read(&self, _: &Path) -> std::io::Result<Vec<u8>> {
        Err(std::io::ErrorKind::NotFound.into())
    }
}

const NODE: &str = "/opt/homebrew/Cellar/node/25.8.2/bin/node";
const HERDR: &str = "/Applications/Herdr.app/Contents/MacOS/herdr";

/// A herdr with one pane per window; each window is Gemini's launcher (`launcher`) and the copy it
/// started (`copy`), as recorded: `node --no-warnings=DEP0040 /opt/homebrew/bin/gemini` twice.
fn add_window(p: &mut FakeProbe, launcher: u32, copy: u32, host: u32) {
    p.table.push(row(launcher, host, NODE, true));
    p.table.push(row(copy, launcher, NODE, true));
    for pid in [launcher, copy] {
        p.argv1.insert(pid, "/opt/homebrew/bin/gemini".into());
        // Launcher and copy share the terminal, named after the copy.
        p.ttys.insert(pid, format!("/dev/ttys{copy}"));
    }
    p.env.insert((copy, "HERDR_SOCKET_PATH".into()), Env::Value("/tmp/herdr-test.sock".into()));
    p.env.insert((copy, "HERDR_PANE_ID".into()), Env::Value("w1:p1".into()));
}

pub(crate) fn world(copies: &[u32]) -> FakeProbe {
    let mut p = FakeProbe::default();
    p.table.push(row(100, 1, HERDR, false));
    for (i, copy) in copies.iter().enumerate() {
        let shell = 200 + i as u32;
        p.table.push(row(shell, 100, "/bin/zsh", true));
        add_window(&mut p, 300 + i as u32, *copy, shell);
    }
    p
}

pub(crate) fn listed(p: &FakeProbe) -> Census {
    census(p, &NoFs, &Inputs { supervisors: &[], config_homes: &[], home: "/Users/u", uid: 501 })
}

/// (socket, terminal, pane hint, deadline) of each screen read herdr was asked for.
pub(crate) type Asked = (String, String, Option<String>, Instant);

pub(crate) struct Herd {
    pub(crate) reply: Option<Detection>,
    pub(crate) asked: RefCell<Vec<Asked>>,
}

impl Herd {
    pub(crate) fn says(reply: Detection) -> Self {
        Herd { reply: Some(reply), asked: RefCell::default() }
    }
}

impl Screens for Herd {
    fn read(&self, socket: &Path, tty: &str, hint: Option<&str>, deadline: Instant) -> Option<Detection> {
        self.asked.borrow_mut().push((socket.to_string_lossy().into(), tty.into(), hint.map(Into::into), deadline));
        self.reply.clone()
    }
}

/// Ticks of the clock `observe` asks: when it starts, then per window when the read is back and for the verdict.
pub(crate) fn ticks(ms: &'static [u64]) -> (Instant, impl Fn() -> Instant) {
    let (t0, i) = (Instant::now(), Cell::new(0usize));
    (t0, move || {
        let k = i.get();
        i.set(k + 1);
        t0 + Duration::from_millis(ms[k.min(ms.len() - 1)])
    })
}
pub(crate) const PROMPT: &[u64] = &[0, 50, 50];

/// The observation of the one Gemini window (copy pid 4000) whose herdr says `reply`.
pub(crate) fn watch(reply: Detection, ms: &'static [u64]) -> Observation {
    let p = world(&[4000]);
    let mut c = listed(&p);
    assert_eq!(c.agents.len(), 1, "launcher and copy are one window");
    observe(&mut c, &p, &Herd::says(reply), &ticks(ms).1);
    c.agents.remove(0).observation
}

pub(crate) fn on(mut d: Detection, pid: u32) -> Detection {
    d.foreground_before = vec![pid];
    d.foreground_after = vec![pid];
    d
}

#[test]
fn each_recorded_screen_gets_the_state_it_shows() {
    for (name, state, rule) in [
        ("working", "working", Some("esc_cancel_working")),
        ("blocked", "blocked", Some("apply_or_allow_change")),
        ("input-empty", "unknown", None),
        ("input-draft", "unknown", None),
        // A reply that quotes "esc to cancel" and "│ Allow execution" must not make a resting prompt busy.
        ("quote-history", "unknown", None),
        // A finished shell command whose boxed output says "esc to cancel" (recorded on a live window).
        ("shell-box-quote", "unknown", None),
    ] {
        let o = watch(on(recorded(name), 4000), PROMPT);
        assert_eq!((o.state, o.rule_id.as_deref()), (state, rule), "{name}");
        // A screen that matched no rule still says which manifest looked: unknown, but a reading.
        assert_eq!((o.source, o.rule_version.as_deref(), o.stale), ("screen_manifest", Some("2026.06.10.1"), false), "{name}");
        assert_eq!(o.detail_code, rule.is_none().then_some("no_rule_matched"), "{name}");
    }
}

#[test]
fn a_screen_from_a_pane_whose_foreground_is_another_program_is_unknown() {
    // The recorded pane shows Gemini's old screen with rule text on it, and `sleep` in the foreground.
    let d = recorded("foreground-other");
    assert!(d.text.contains("Allow execution") || d.text.contains("esc to cancel"));
    let o = watch(d, PROMPT);
    assert_eq!((o.state, o.source, o.detail_code, o.rule_id), ("unknown", "none", Some("not_foreground"), None));
    // Foreground before the read but gone by the time it is back: also not trusted.
    let mut d = on(recorded("working"), 4000);
    d.foreground_after = vec![9999];
    assert_eq!(watch(d, PROMPT).detail_code, Some("not_foreground"));
}

#[test]
fn a_pane_that_changed_hands_during_the_read_is_unknown() {
    struct Shifting<'a> {
        inner: &'a FakeProbe,
        starts: Cell<u32>,
        ttys: Cell<u32>,
        shift_start: bool,
    }
    impl Probe for Shifting<'_> {
        fn processes(&self) -> Vec<ProcRow> {
            self.inner.processes()
        }
        fn process(&self, pid: u32) -> Option<ProcRow> {
            self.starts.set(self.starts.get() + 1);
            let mut r = self.inner.process(pid)?;
            // The second look (after the read) finds a process that started later: a reused pid.
            if self.shift_start && self.starts.get() >= 2 {
                r.start_us += 1;
            }
            Some(r)
        }
        fn argv1_matches(&self, pid: u32, t: &dyn Fn(&str) -> bool) -> bool {
            self.inner.argv1_matches(pid, t)
        }
        fn exec_head(&self, pid: u32) -> Option<(String, String)> {
            self.inner.exec_head(pid)
        }
        fn env_value(&self, pid: u32, key: &str) -> Env {
            self.inner.env_value(pid, key)
        }
        fn cwd(&self, pid: u32) -> Option<String> {
            self.inner.cwd(pid)
        }
        fn tty_path(&self, pid: u32) -> Option<String> {
            self.ttys.set(self.ttys.get() + 1);
            // The second look finds the process on another terminal.
            Some(format!("/dev/ttys{}", if !self.shift_start && self.ttys.get() >= 2 { pid + 1 } else { pid }))
        }
    }
    let p = world(&[4000]);
    for shift_start in [true, false] {
        let mut c = listed(&p);
        let shifting = Shifting { inner: &p, starts: Cell::new(0), ttys: Cell::new(0), shift_start };
        observe(&mut c, &shifting, &Herd::says(on(recorded("working"), 4000)), &ticks(PROMPT).1);
        let o = &c.agents[0].observation;
        assert_eq!((o.state, o.detail_code), ("unknown", Some("terminal_changed")), "shift_start={shift_start}");
    }
}

#[test]
fn a_cut_scrolled_back_or_oversized_screen_is_unknown() {
    let mut cut = on(recorded("working"), 4000);
    cut.truncated = true;
    let mut scrolled = on(recorded("working"), 4000);
    scrolled.scrolled_back = true;
    let mut big = on(recorded("working"), 4000);
    big.text.push_str(&"x\n".repeat(200));
    let mut wide = on(recorded("working"), 4000);
    wide.text = format!("{}\n", "x".repeat(64 * 1024));
    for (name, d) in [("truncated", cut), ("scrolled back", scrolled), ("over 200 lines", big), ("over 64 KiB", wide)] {
        let o = watch(d, PROMPT);
        assert_eq!((o.state, o.source, o.detail_code), ("unknown", "none", Some("screen_not_trusted")), "{name}");
    }
}

#[test]
fn a_reading_older_than_six_seconds_or_past_the_second_is_unknown() {
    // Back at +100 ms, judged at +6.2 s: older than 6 s.
    let o = watch(on(recorded("working"), 4000), &[0, 100, 6200]);
    assert_eq!((o.state, o.rule_id, o.detail_code), ("unknown", None, Some("stale")));
    // Judged at +5.9 s it is still fresh.
    assert_eq!(watch(on(recorded("working"), 4000), &[0, 100, 5900]).state, "working");
    // The read came back at the one-second limit.
    let o = watch(on(recorded("working"), 4000), &[0, 1000, 1000]);
    assert_eq!((o.state, o.detail_code), ("unknown", Some("deadline")));
}

#[test]
fn no_answer_from_herdr_is_unknown_and_the_real_client_fails_closed() {
    let p = world(&[4000]);
    let mut c = listed(&p);
    let herd = Herd { reply: None, asked: RefCell::default() };
    observe(&mut c, &p, &herd, &ticks(PROMPT).1);
    assert_eq!((c.agents[0].observation.state, c.agents[0].observation.detail_code), ("unknown", Some("no_screen")));
    // herdr was asked about this agent's own terminal, socket and pane, once.
    assert_eq!(*herd.asked.borrow().iter().map(|(s, t, h, _)| (s.as_str(), t.as_str(), h.as_deref())).collect::<Vec<_>>(), [("/tmp/herdr-test.sock", "/dev/ttys4000", Some("w1:p1"))]);
    // The real client: no socket, and a file that is not a socket, are both no screen.
    let later = Instant::now() + Duration::from_secs(1);
    assert!(Herdr.read(Path::new("/nonexistent/herdr.sock"), "/dev/ttys001", None, later).is_none());
    assert!(Herdr.read(Path::new("/etc/hosts"), "/dev/ttys001", None, later).is_none());
}

#[test]
fn at_most_four_windows_are_read_within_one_shared_second_and_only_herdr_ones() {
    // A Gemini in a user's tmux and one with no terminal come first in the table: if they were read
    // they would use up the four.
    let mut p = FakeProbe::default();
    p.table.push(row(110, 1, "/opt/homebrew/bin/tmux", false));
    add_window(&mut p, 310, 4007, 110);
    // A Gemini in tmux has no herdr environment; it still must not use up one of the four.
    p.env.retain(|(pid, _), _| *pid != 4007);
    p.table.push(row(4008, 1, NODE, false));
    p.argv1.insert(4008, "/opt/homebrew/bin/gemini".into());
    let herdr = world(&[4001, 4002, 4003, 4004, 4005, 4006]);
    p.table.extend(herdr.table);
    p.argv1.extend(herdr.argv1);
    p.env.extend(herdr.env);
    p.ttys.extend(herdr.ttys);
    let mut c = listed(&p);
    assert_eq!(c.agents.iter().filter(|a| a.provider == Provider::Gemini).count(), 8);
    let herd = Herd::says(on(recorded("working"), 0));
    // The clock moves between windows: a deadline per window would differ.
    let (t0, clock) = ticks(&[0, 5, 5, 10, 10, 15, 15, 20, 20]);
    observe(&mut c, &p, &herd, &clock);
    let asked = herd.asked.borrow();
    assert_eq!(asked.len(), MAX_WINDOWS);
    assert!(asked.iter().all(|a| a.0 == "/tmp/herdr-test.sock" && a.3 == t0 + BUDGET), "one shared deadline, herdr windows only");
    // Whatever was not read keeps the census's own answer.
    let unread = c.agents.iter().filter(|a| a.observation.detail_code == Some("no_source")).count();
    assert_eq!(unread, 4);
}

#[test]
fn a_census_without_a_gemini_asks_herdr_nothing() {
    let mut p = FakeProbe::default();
    p.table.push(row(100, 1, HERDR, false));
    p.table.push(row(7, 100, "/opt/homebrew/bin/codex", true));
    let mut c = listed(&p);
    let herd = Herd::says(on(recorded("working"), 0));
    observe(&mut c, &p, &herd, &ticks(PROMPT).1);
    assert_eq!(c.agents.len(), 1);
    assert!(herd.asked.borrow().is_empty());
}

fn gemini_pids(c: &Census) -> Vec<u32> {
    let mut pids: Vec<u32> = c.agents.iter().filter(|a| a.provider == Provider::Gemini).map(|a| a.pid).collect();
    pids.sort_unstable();
    pids
}

#[test]
fn only_a_launcher_whose_copy_is_its_child_on_the_same_terminal_is_dropped() {
    // The recorded shape: `node --no-warnings gemini` under `node --no-warnings gemini`, one terminal.
    assert_eq!(gemini_pids(&listed(&world(&[4000]))), [4000]);
}

#[test]
fn a_gemini_run_by_a_gemini_through_a_shell_is_a_second_window_and_the_outer_one_stays() {
    let mut p = world(&[4000]);
    // The outer copy (4000) runs a shell tool; the shell runs `gemini -p ...` (launcher 501, copy 4001)
    // on a terminal of its own.
    p.table.push(row(500, 4000, "/bin/zsh", true));
    add_window(&mut p, 501, 4001, 500);
    assert_eq!(gemini_pids(&listed(&p)), [4000, 4001]);
}

#[test]
fn a_gemini_spawned_straight_from_a_gemini_on_no_or_another_terminal_keeps_both() {
    // Inner one has no terminal at all (a pty-less child): not the launcher shape.
    let mut p = world(&[4000]);
    p.table.push(row(4002, 4000, NODE, false));
    p.argv1.insert(4002, "/opt/homebrew/bin/gemini".into());
    assert_eq!(gemini_pids(&listed(&p)), [4000, 4002]);
    // Inner one on its own terminal (a node-pty): also another window.
    let mut p = world(&[4000]);
    p.table.push(row(4002, 4000, NODE, true));
    p.argv1.insert(4002, "/opt/homebrew/bin/gemini".into());
    assert_eq!(gemini_pids(&listed(&p)), [4000, 4002]);
    // Two processes that both have no terminal are not "the same terminal".
    let mut p = FakeProbe::default();
    p.table.push(row(600, 1, NODE, false));
    p.table.push(row(601, 600, NODE, false));
    for pid in [600, 601] {
        p.argv1.insert(pid, "/opt/homebrew/bin/gemini".into());
    }
    assert_eq!(gemini_pids(&listed(&p)), [600, 601]);
}
