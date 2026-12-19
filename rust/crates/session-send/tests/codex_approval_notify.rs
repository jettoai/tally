//! The sampled Codex 0.177.3 approval sequence, end to end: bytes into the judge, the spool events the
//! supervisor would write for them (the same `wait_event` calls), then the notifier at hold 30 000 ms.
//! The spool lines are printed; `--nocapture` shows them.

mod common;

use claude_state::codex::{ChildStamp, Window};
use std::io::Write;
use std::path::Path;
use tally_session_send::notify::{Action, Notifier};
use tally_session_send::wait_event::{approval_steps, reconcile, Held};

const KEY: &str = "codex:4242:1";
const NONCE: &str = "launch-1";
const T0_MS: i64 = 1_797_069_170_000;
const HOLD: i64 = 30_000;
const SAMPLED: [&str; 6] = [
    "\x1b]7501;state=idle:app=codex\x1b\\",
    "\x1b]7501;state=working:app=codex\x1b\\",
    "\x1b]7501;state=blocked:app=codex:kind=permission\x1b\\",
    "\x1b]7501;state=working:app=codex\x1b\\",
    "\x1b]7501;state=idle:app=codex\x1b\\",
    "\x1b]7501;state=clear\x1b\\",
];

fn iso(ms: i64) -> String {
    let (s, f) = ((ms - T0_MS) / 1000 + 9 * 3600 + 52 * 60 + 50, (ms - T0_MS) % 1000);
    format!("2026-12-12T{:02}:{:02}:{:02}.{f:03}Z", s / 3600, s / 60 % 60, s % 60)
}

/// What the tracker does for one dialog edge, as spool lines.
struct Replay {
    window: Window,
    open: Option<tally_session_send::wait_event::Request>,
}

impl Replay {
    fn read(&mut self, bytes: &str, now: i64, spool: &Path) {
        self.window.feed_output_at(&ChildStamp { pid: 7, start: None }, bytes.as_bytes(), now);
        let edges = self.window.take_approvals().edges;
        for (current, _since_ms) in approval_steps(KEY, NONCE, self.open.as_ref().map(|r| r.id.as_str()), &edges) {
            let held = |r: &tally_session_send::wait_event::Request| Held {
                id: r.id.clone(), kind: r.kind.into(), confidence: r.confidence.into(), tool: r.tool.clone(), summary: r.summary.clone(),
            };
            let previous = self.open.take();
            for step in reconcile(previous.as_ref().map(held).as_ref(), current.as_ref().map(held).as_ref(), Some("unknown")) {
                let r = if step.current { current.as_ref() } else { previous.as_ref() }.unwrap();
                let line = format!(
                    r#"{{"v":1,"provider":"codex","kind":"{}","at":"{}","session":{{"key":"{KEY}","project":"tally","directory":"/work/tally","childPid":7}},"request":{{"id":"{}","kind":"{}","confidence":"{}","since":"{}"}}}}"#,
                    step.kind, iso(now), r.id, r.kind, r.confidence, r.clock
                );
                println!("{line}");
                let mut f = std::fs::OpenOptions::new().create(true).append(true).open(spool).unwrap();
                writeln!(f, "{line}").unwrap();
            }
            self.open = current;
        }
    }
}

fn replay(tag: &str) -> (Replay, std::path::PathBuf, Notifier) {
    let spool = common::scratch(tag).join("spool.jsonl");
    std::fs::write(&spool, "").unwrap();
    (Replay { window: Window::new(0.0), open: None }, spool, Notifier::new(T0_MS))
}

fn posts(a: &[Action]) -> usize {
    a.iter().filter(|x| matches!(x, Action::Post { .. })).count()
}

#[test]
fn a_dialog_that_stands_thirty_seconds_posts_once_and_is_withdrawn_when_codex_moves_on() {
    let (mut r, spool, mut n) = replay("standing");
    n.poll(&spool, T0_MS, HOLD).unwrap();
    r.read(&format!("{}{}", SAMPLED[0], SAMPLED[1]), T0_MS + 1_000, &spool);
    r.read(SAMPLED[2], T0_MS + 5_000, &spool);
    assert_eq!(posts(&n.poll(&spool, T0_MS + 5_000 + 29_999, HOLD).unwrap()), 0, "29 999 ms");
    let at_hold = n.poll(&spool, T0_MS + 5_000 + 30_000, HOLD).unwrap();
    assert_eq!(posts(&at_hold), 1, "30 000 ms: {at_hold:?}");
    assert_eq!(posts(&n.poll(&spool, T0_MS + 5_000 + 31_000, HOLD).unwrap()), 0, "not again");
    r.read(SAMPLED[3], T0_MS + 50_000, &spool);
    let id = match &at_hold[0] {
        Action::Post { id, child_pid, .. } => {
            assert_eq!(*child_pid, Some(7));
            id.clone()
        }
        other => panic!("{other:?}"),
    };
    assert_eq!(n.poll(&spool, T0_MS + 51_000, HOLD).unwrap(), vec![Action::Withdraw { id }]);
}

#[test]
fn the_whole_sampled_sequence_in_one_read_never_posts() {
    let (mut r, spool, mut n) = replay("oneread");
    n.poll(&spool, T0_MS, HOLD).unwrap();
    r.read(&SAMPLED.concat(), T0_MS + 5_000, &spool);
    assert_eq!(n.poll(&spool, T0_MS + 120_000, HOLD).unwrap(), vec![]);
}

#[test]
fn a_second_dialog_in_the_same_millisecond_is_its_own_notification() {
    let (mut r, spool, mut n) = replay("two");
    n.poll(&spool, T0_MS, HOLD).unwrap();
    r.read(&format!("{}{}{}", SAMPLED[2], SAMPLED[3], SAMPLED[2]), T0_MS + 5_000, &spool);
    let a = n.poll(&spool, T0_MS + 40_000, HOLD).unwrap();
    assert_eq!(posts(&a), 1, "the first closed at once, the second stands: {a:?}");
}
