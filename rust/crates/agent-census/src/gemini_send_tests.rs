//! A line typed into an idle Gemini window, over the screens recorded from a real Gemini 0.35.3 in a
//! herdr 0.9.1 pane (tests/fixtures/gemini-0.35.3/). The window is a small simulation: it shows one
//! recorded screen before the line is typed, one after, one after Return, and logs every write that
//! reaches it. `run` is the real code; only the process table, the clock, herdr and the install are fakes.

use crate::gemini_gate_tests::{ver, Ver};
use crate::gemini_screen::compose::{check_line, menu_open, read_back, ReadBack};
use crate::gemini_screen::send::{run, Enter, End, Env, Outcome, Typed, Typing};
use crate::gemini_screen::Screens;
use crate::gemini_tests::{listed, on, recorded, world};
use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::path::Path;
use std::time::{Duration, Instant};
use tally_terminal_host::herdr_tui::Detection;
use tally_terminal_host::herdr_write::WriteError;

const OK: &str = "reply with the single word ok";

#[derive(Default)]
struct Sim {
    stage: Cell<usize>,
    /// What each stage shows, one read at a time; the last one repeats.
    shown: [RefCell<VecDeque<Detection>>; 3],
    log: RefCell<Vec<String>>,
    text_err: RefCell<Option<WriteError>>,
    keys_err: RefCell<Option<WriteError>>,
}

impl Sim {
    fn new(before: Detection, typed: Vec<Detection>, after: Vec<Detection>) -> Self {
        let sim = Sim::default();
        sim.shown[0].borrow_mut().push_back(before);
        sim.shown[1].borrow_mut().extend(typed);
        sim.shown[2].borrow_mut().extend(after);
        sim
    }

    fn writes(&self) -> Vec<String> {
        self.log.borrow().clone()
    }
}

impl Screens for Sim {
    fn read(&self, _: &Path, _: &str, _: Option<&str>, _: Instant) -> Option<Detection> {
        let mut q = self.shown[self.stage.get()].borrow_mut();
        Some(if q.len() > 1 { q.pop_front().unwrap() } else { q.front().cloned().unwrap() })
    }
}

impl Typing for Sim {
    fn text(&self, _: &Path, _: &str, _: Option<&str>, _: u32, text: &str, _: Instant) -> Result<(), WriteError> {
        self.log.borrow_mut().push(format!("text:{text}"));
        self.stage.set(1);
        self.text_err.borrow_mut().take().map_or(Ok(()), Err)
    }

    fn keys(&self, _: &Path, _: &str, _: Option<&str>, _: u32, keys: &[&str], _: Instant) -> Result<(), WriteError> {
        self.log.borrow_mut().push(format!("keys:{}", keys.join("+")));
        self.stage.set(2);
        self.keys_err.borrow_mut().take().map_or(Ok(()), Err)
    }
}

fn screen(name: &str) -> Detection {
    on(recorded(name), 4000)
}

fn with_text(name: &str, from: &str, to: &str) -> Detection {
    let mut d = screen(name);
    assert!(d.text.contains(from), "{from} is not in {name}");
    d.text = d.text.replace(from, to);
    d
}

fn send(sim: &Sim, installed: &Ver, line: &str) -> Outcome {
    let p = world(&[4000]);
    let c = listed(&p);
    let elapsed = Cell::new(Duration::ZERO);
    let t0 = Instant::now();
    let clock = || t0 + elapsed.get();
    let sleep = |d: Duration| elapsed.set(elapsed.get() + d);
    run(&Env { probe: &p, screens: sim, typing: sim, installed, clock: &clock, sleep: &sleep }, &c.agents[0], line)
}

fn happy() -> Sim {
    Sim::new(screen("input-empty"), vec![screen("typed-line")], vec![screen("after-enter-working")])
}

#[test]
fn an_idle_empty_box_takes_the_line_and_return_and_the_screen_shows_it_submitted() {
    let sim = happy();
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!(sim.writes(), [format!("text:{OK}"), "keys:enter".to_string()]);
    assert_eq!((out.typed, out.enter, out.end, out.reason), (Typed::Whole, Enter::Pressed, End::Submitted, ""));
    assert!(out.sentence().contains("submitted"), "{}", out.sentence());
}

#[test]
fn a_window_that_is_not_idle_with_an_empty_box_gets_nothing_typed() {
    for (name, reason) in [
        ("input-draft", "draft"),
        ("working", "working"),
        ("blocked", "blocked"),
        ("bang-mode", "shell_mode"),
        ("shell-box-quote", "shell_mode"),
        ("typed-line", "draft"),
        ("slash-menu", "draft"),
    ] {
        let sim = Sim::new(screen(name), vec![screen("typed-line")], vec![screen("after-enter-working")]);
        let out = send(&sim, &ver(Ok("0.35.3")), OK);
        assert_eq!((out.typed, out.enter, out.reason), (Typed::Nothing, Enter::NotPressed, reason), "{name}");
        assert!(sim.writes().is_empty(), "{name}: {:?}", sim.writes());
    }
}

#[test]
fn a_screen_that_cannot_be_trusted_gets_nothing_typed() {
    let mut cut = screen("input-empty");
    cut.truncated = true;
    let mut scrolled = screen("input-empty");
    scrolled.scrolled_back = true;
    let mut gone = screen("input-empty");
    gone.foreground_after = vec![9999];
    let mut no_box = screen("input-empty");
    no_box.text = no_box.text.replace(['▀', '▄'], "-");
    for (name, d, reason) in [("truncated", cut, "screen_not_trusted"), ("scrolled back", scrolled, "screen_not_trusted"), ("another foreground", gone, "not_foreground"), ("no box", no_box, "no_composer")] {
        let sim = Sim::new(d, vec![screen("typed-line")], vec![screen("after-enter-working")]);
        let out = send(&sim, &ver(Ok("0.35.3")), OK);
        assert_eq!((out.typed, out.reason), (Typed::Nothing, reason), "{name}");
        assert!(sim.writes().is_empty(), "{name}");
    }
}

#[test]
fn a_version_without_a_recording_and_a_line_gemini_would_misread_get_nothing_typed() {
    let sim = happy();
    assert_eq!(send(&sim, &ver(Ok("0.73.0")), OK).reason, "version_unsupported");
    assert_eq!(send(&sim, &ver(Err("version_unknown")), OK).reason, "version_unknown");
    // A leading `!` is shell mode: the line would run as a command.
    assert_eq!(send(&sim, &ver(Ok("0.35.3")), "!rm -rf build").reason, "bang_prefix");
    for (line, reason) in [("", "empty"), ("two\nlines", "control_character"), (" lead", "odd_spacing"), ("a  b", "odd_spacing")] {
        assert_eq!(send(&sim, &ver(Ok("0.35.3")), line).reason, reason, "{line:?}");
    }
    assert_eq!(send(&sim, &ver(Ok("0.35.3")), &"é".repeat(101)).reason, "too_long", "202 bytes, 101 characters");
    assert!(sim.writes().is_empty());
}

#[test]
fn a_box_that_shows_only_half_the_line_is_reported_as_partial_and_return_is_not_pressed() {
    // The recorded typed-line screen, cut after "reply with the s" (16 bytes).
    let half = with_text("typed-line", OK, "reply with the s");
    let sim = Sim::new(screen("input-empty"), vec![half], vec![screen("after-enter-working")]);
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!(sim.writes(), [format!("text:{OK}")], "no Return");
    assert_eq!((out.typed, out.enter, out.end, out.reason), (Typed::Partial(16), Enter::NotPressed, End::NotSubmitted, "partial_text"));
    assert!(out.sentence().contains("first 16 bytes"), "{}", out.sentence());
}

#[test]
fn a_menu_a_changed_state_or_a_changed_box_before_return_stops_before_return() {
    // `/` opens the command menu: Return would pick from it.
    let sim = Sim::new(screen("input-empty"), vec![screen("slash-menu")], vec![screen("after-enter-working")]);
    let out = send(&sim, &ver(Ok("0.35.3")), "/");
    assert_eq!((sim.writes().len(), out.typed, out.reason), (1, Typed::Whole, "menu_open"));
    let sim = Sim::new(screen("input-empty"), vec![screen("at-menu")], vec![screen("after-enter-working")]);
    assert_eq!(send(&sim, &ver(Ok("0.35.3")), "@").reason, "menu_open");
    // Whole at the first read, then somebody else wrote into the box before the last look.
    let sim = Sim::new(screen("input-empty"), vec![screen("typed-line"), with_text("typed-line", OK, "reply with the single word ok and more")], vec![screen("after-enter-working")]);
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((sim.writes().len(), out.reason), (1, "changed_before_return"), "{out:?}");
    // Whole, then Gemini asks for permission.
    let sim = Sim::new(screen("input-empty"), vec![screen("typed-line"), screen("blocked")], vec![screen("after-enter-working")]);
    let reason = send(&sim, &ver(Ok("0.35.3")), OK).reason;
    assert_eq!((sim.writes().len(), reason), (1, "state_changed"));
    // Whole, then the window changes hands.
    let mut moved = screen("typed-line");
    moved.foreground_after = vec![9999];
    let sim = Sim::new(screen("input-empty"), vec![screen("typed-line"), moved], vec![screen("after-enter-working")]);
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((sim.writes().len(), out.typed, out.reason), (1, Typed::Whole, "cannot_recheck"));
}

#[test]
fn a_return_that_does_nothing_is_reported_and_never_pressed_again() {
    let sim = Sim::new(screen("input-empty"), vec![screen("typed-line")], vec![screen("typed-line")]);
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!(sim.writes().iter().filter(|w| w.starts_with("keys:")).count(), 1);
    assert_eq!((out.typed, out.enter, out.end, out.reason), (Typed::Whole, Enter::Pressed, End::NotSubmitted, "return_had_no_effect"));
}

#[test]
fn an_answer_that_never_came_is_unknown_and_still_pressed_at_most_once() {
    // The text request got no answer, the box shows the whole line: carry on.
    let sim = happy();
    *sim.text_err.borrow_mut() = Some(WriteError::Unknown("no answer".into()));
    assert_eq!(send(&sim, &ver(Ok("0.35.3")), OK).end, End::Submitted);
    // The text request got no answer and nothing is in the box.
    let sim = Sim::new(screen("input-empty"), vec![screen("input-empty")], vec![screen("input-empty")]);
    *sim.text_err.borrow_mut() = Some(WriteError::Unknown("no answer".into()));
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((out.typed, out.enter, sim.writes().len()), (Typed::Nothing, Enter::NotPressed, 1));
    // Return got no answer and the box emptied: submitted, with Return's own state said.
    let sim = happy();
    *sim.keys_err.borrow_mut() = Some(WriteError::Unknown("no answer".into()));
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((out.enter, out.end), (Enter::Unknown, End::Submitted));
    // Return got no answer and the line is still there: it may have gone, so it is not "no".
    let sim = Sim::new(screen("input-empty"), vec![screen("typed-line")], vec![screen("typed-line")]);
    *sim.keys_err.borrow_mut() = Some(WriteError::Unknown("no answer".into()));
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((out.enter, out.end, out.reason), (Enter::Unknown, End::Unconfirmed, "return_unknown"));
    // Herdr said no to the text, or to Return.
    let sim = happy();
    *sim.text_err.borrow_mut() = Some(WriteError::NotSent("no".into()));
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((out.typed, out.reason, sim.writes().len()), (Typed::Nothing, "write_refused", 1));
    let sim = happy();
    *sim.keys_err.borrow_mut() = Some(WriteError::NotSent("no".into()));
    let out = send(&sim, &ver(Ok("0.35.3")), OK);
    assert_eq!((out.typed, out.enter, out.reason), (Typed::Whole, Enter::NotPressed, "enter_refused"));
}

#[test]
fn the_box_is_compared_with_the_line_as_it_wraps_and_as_each_menu_shows() {
    let long = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu alpha bravo charlie delta echo foxtrot";
    let wrapped = recorded("wrapped-line").text;
    assert_eq!(read_back(&wrapped, long), ReadBack::Whole);
    // One word short, one word long, and a different word: never a whole.
    assert_eq!(read_back(&wrapped, &format!("{long} golf")), ReadBack::Prefix(long.len()));
    assert_eq!(read_back(&wrapped, &long.replace("foxtrot", "foxtrots")), ReadBack::Other);
    assert_eq!(read_back(&recorded("typed-line").text, OK), ReadBack::Whole);
    assert_eq!(read_back(&recorded("typed-line").text, "reply with the single word ok please"), ReadBack::Prefix(OK.len()));
    assert_eq!(read_back(&recorded("typed-line").text, "something else"), ReadBack::Other);
    assert_eq!(read_back(&recorded("input-empty").text, OK), ReadBack::Empty);
    assert_eq!(read_back(&recorded("after-enter-working").text, OK), ReadBack::Empty);
    assert_eq!(read_back(&recorded("bang-mode").text, "x"), ReadBack::Unreadable);
    assert_eq!(read_back(&recorded("blocked").text, "x"), ReadBack::Unreadable);
    // Menus: the three recorded ones are open, every other recorded screen has none.
    for (name, open) in [("slash-menu", true), ("at-menu", true), ("at-mid-line-menu", true), ("typed-line", false), ("wrapped-line", false), ("input-empty", false), ("after-enter-working", false), ("bang-mode", false)] {
        assert_eq!(menu_open(&recorded(name).text), open, "{name}");
    }
    assert_eq!(read_back(&recorded("slash-menu").text, "/"), ReadBack::Whole);
    assert_eq!(read_back(&recorded("at-mid-line-menu").text, "run @alp"), ReadBack::Whole);
    assert_eq!(check_line(OK), Ok(()));
    assert_eq!(check_line(&"x".repeat(200)), Ok(()));
    assert_eq!(check_line(&"x".repeat(201)), Err("too_long"));
}
