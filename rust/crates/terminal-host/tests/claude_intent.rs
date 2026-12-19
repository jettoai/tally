//! Whether a plan made earlier may still be done once the identity is looked at again. The window is a
//! real `Binding` driven by reports; the answers are written from the design (a request planned for X
//! never applies to Y, a cap that lifted is cancelled, a doubt waits and keeps everything).

use tally_terminal_host::claude_start::binding::{Binding, Claim, Report, Source};
use tally_terminal_host::claude_start::intent::{judge, Intent, Kind, Verdict, World};
use tally_terminal_host::claude_start::transcript::FileState;

const X: &str = "aaaaaaaa-0000-4000-8000-00000000000a";
const Y: &str = "bbbbbbbb-0000-4000-8000-00000000000b";

/// A window whose conversations all have readable files.
struct Win {
    b: Binding,
    seq: u64,
}

impl Win {
    fn new() -> Win {
        Win { b: Binding::new(), seq: 0 }
    }
    fn say(&mut self, source: &str, id: &str, ready: bool) {
        self.seq += 1;
        let file = if ready { FileState::Readable { dev: 1, ino: id.as_bytes()[0] as u64 } } else { FileState::Pending };
        self.b.start(Report { seq: self.seq, source: Source::parse(source), claim: Claim::new(id, &format!("/h/{id}.jsonl"), &file), valid: true });
        self.b.settle();
    }
    fn judge(&self, i: &Intent, latest_token: u64, cap_active: bool) -> Verdict {
        judge(i, &World { bound: self.b.bound().map(|x| x.id.as_str()), blocked: self.b.blocked(), revision: self.b.revision(), latest_token, cap_active })
    }
}

fn plan(w: &Win, kind: Kind, id: &str, token: u64) -> Intent {
    Intent { kind, id: id.into(), revision: w.b.revision(), token }
}

#[test]
fn a_plan_for_the_conversation_the_window_is_still_in_may_be_done() {
    let mut w = Win::new();
    w.say("startup", X, true);
    for kind in [Kind::Request, Kind::Cap] {
        assert_eq!(w.judge(&plan(&w, kind, X, 7), 7, true), Verdict::Apply, "{kind:?}");
    }
}

#[test]
fn a_request_for_x_is_never_applied_to_y_after_a_clear() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let asked = plan(&w, Kind::Request, X, 7);
    // clear into Y, whose file is not verified yet: wait, keep the request
    w.say("clear", Y, false);
    assert_eq!(w.judge(&asked, 7, true), Verdict::Wait);
    // Y verified: the request was for X and is not carried over
    w.say("clear", Y, true);
    assert_eq!(w.judge(&asked, 7, true), Verdict::Cancel("conversation_changed"));
    // a fresh request planned for Y at the new revision is fine
    assert_eq!(w.judge(&plan(&w, Kind::Request, Y, 8), 8, true), Verdict::Apply);
}

#[test]
fn a_plan_older_than_the_identity_is_planned_again_not_reused() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let asked = plan(&w, Kind::Request, X, 7);
    // the window left X and came back to it (a resume by name): the same conversation, a new revision
    w.say("resume", Y, true);
    w.say("resume", X, true);
    assert_eq!(w.judge(&asked, 7, true), Verdict::Replan);
}

#[test]
fn a_superseded_or_cancelled_request_never_runs_even_when_everything_else_agrees() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let old = plan(&w, Kind::Request, X, 7);
    assert_eq!(w.judge(&old, 8, true), Verdict::Cancel("superseded"));
    // and in doubt it is still cancelled, not parked for later
    w.say("clear", Y, false);
    assert_eq!(w.judge(&old, 8, true), Verdict::Cancel("superseded"));
}

#[test]
fn a_cap_whose_wall_lifted_while_waiting_is_cancelled_in_doubt_or_not() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let cap = plan(&w, Kind::Cap, X, 7);
    assert_eq!(w.judge(&cap, 7, false), Verdict::Cancel("cap_recovered"));
    w.say("clear", Y, false);
    assert_eq!(w.judge(&cap, 7, true), Verdict::Wait, "a wall still up waits for the identity and keeps the cap");
    assert_eq!(w.judge(&cap, 7, false), Verdict::Cancel("cap_recovered"), "a wall that lifted while in doubt must not run later");
    // the lifted wall does not cancel a request
    assert_eq!(w.judge(&plan(&w, Kind::Request, X, 7), 7, false), Verdict::Wait);
}

#[test]
fn nothing_confirmed_yet_waits() {
    let w = Win::new();
    let asked = Intent { kind: Kind::Request, id: X.into(), revision: 0, token: 1 };
    assert_eq!(w.judge(&asked, 1, true), Verdict::Wait);
}

// What a request was asked about (plan 6.1): the conversation the window was in when it showed up.

use tally_terminal_host::claude_start::intent::{Asked, Voided};

fn in_window(w: &Win) -> Option<&str> {
    w.b.bound().map(|b| b.id.as_str())
}

/// The epochs of the requests on file with `epoch` in one slot (0 switch, 1 model).
fn on_file(slot: usize, epoch: u64) -> [Option<u64>; 2] {
    let mut e = [None, None];
    e[slot] = Some(epoch);
    e
}

/// What a `Voided` names for one slot.
fn named(v: &Voided, slot: usize) -> Option<u64> {
    [v.switch, v.model][slot]
}

const SWITCH: usize = 0;
const MODEL: usize = 1;

#[test]
fn a_request_asked_in_x_and_a_wall_seen_there_are_void_once_the_window_is_in_y() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    asked.note([Some(100), Some(200)], in_window(&w));
    w.say("clear", Y, true);
    assert_eq!(asked.bound_to(Some(X), Y), Voided { switch: Some(100), model: Some(200), cap: true });
}

#[test]
fn a_request_asked_while_the_window_was_in_doubt_is_about_where_it_lands() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    w.say("clear", Y, false);
    assert_eq!(in_window(&w), None);
    asked.note(on_file(SWITCH, 100), in_window(&w));
    w.say("clear", Y, true);
    // the wall in X is still not Y's; the request, made in doubt, stays
    assert_eq!(asked.bound_to(Some(X), Y), Voided { cap: true, ..Voided::default() });
}

#[test]
fn a_request_older_than_the_first_conversation_ever_bound_stays() {
    let mut asked = Asked::default();
    asked.note(on_file(SWITCH, 100), None);
    assert_eq!(asked.bound_to(None, X), Voided::default());
}

#[test]
fn the_same_conversation_said_again_voids_nothing() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    asked.note(on_file(SWITCH, 100), in_window(&w));
    assert_eq!(asked.bound_to(Some(X), X), Voided::default());
}

#[test]
fn a_newer_request_is_about_where_the_window_was_when_it_showed_up() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    asked.note(on_file(SWITCH, 100), in_window(&w));
    // replaced while the window is in doubt: the replacement is about the conversation it lands in
    w.say("clear", Y, false);
    asked.note(on_file(SWITCH, 101), in_window(&w));
    w.say("clear", Y, true);
    assert_eq!(asked.bound_to(Some(X), Y), Voided { cap: true, ..Voided::default() });
    // and a void is spent once: the same change again takes nothing more
    assert_eq!(asked.bound_to(Some(Y), Y), Voided::default());
}

// Each slot is its own request: a model request replaced in Y does not make the switch request of X about Y
// (the two used to share one token, so the replacement re-dated both).

#[test]
fn a_request_in_the_other_slot_does_not_redate_the_one_asked_earlier() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    asked.note(on_file(SWITCH, 100), in_window(&w));
    w.say("clear", Y, false);
    // a model request shows up while the window is in doubt; the switch request of X is untouched
    asked.note([Some(100), Some(200)], in_window(&w));
    w.say("clear", Y, true);
    assert_eq!(asked.bound_to(Some(X), Y), Voided { switch: Some(100), model: None, cap: true });
}

// A request written between the last look and the change of conversation was not judged: the void names the
// epoch that was, so the caller leaves the new one where it is and the next look judges it in the new window.

#[test]
fn a_request_that_replaced_the_one_judged_before_the_window_changed_is_not_the_one_voided() {
    for slot in [SWITCH, MODEL] {
        let mut w = Win::new();
        w.say("startup", X, true);
        let mut asked = Asked::default();
        asked.note(on_file(slot, 100), in_window(&w));
        // the window moves to Y; a request written meanwhile (epoch 101) has not been noted yet
        w.say("clear", Y, true);
        let v = asked.bound_to(Some(X), Y);
        assert_eq!(named(&v, slot), Some(100), "slot {slot}: the void names the request that was judged");
        assert_ne!(named(&v, slot), Some(101), "slot {slot}: never the one written since");
        // the next look dates 101 to Y: it stays while the window stays in Y, and is void once the window leaves Y
        asked.note(on_file(slot, 101), in_window(&w));
        assert_eq!(asked.bound_to(Some(Y), Y), Voided::default(), "slot {slot}: the same conversation voids nothing");
        w.say("clear", Z, true);
        assert_eq!(named(&asked.bound_to(Some(Y), Z), slot), Some(101), "slot {slot}: asked in Y, void in Z");
    }
}

const Z: &str = "cccccccc-0000-4000-8000-00000000000c";

// Leaving the window for an empty one (`tally session clear` moving the account): everything asked so far was
// asked in the window that ends, whether it was about a conversation or waiting to learn which.

#[test]
fn a_request_asked_in_doubt_is_void_when_the_window_is_left_for_an_empty_one() {
    for slot in [SWITCH, MODEL] {
        // held-fresh-then-new-child (A1, A2): the window was in doubt when the request showed up
        let mut w = Win::new();
        w.say("startup", X, true);
        w.say("clear", Y, false);
        let mut asked = Asked::default();
        asked.note(on_file(slot, 100), in_window(&w));
        let v = asked.leave();
        assert_eq!(named(&v, slot), Some(100), "slot {slot}");
        assert_eq!(named(&v, 1 - slot), None, "slot {slot}: nothing in the other slot to void");
    }
}

#[test]
fn a_request_asked_in_a_conversation_is_void_when_the_window_is_left_for_an_empty_one() {
    for slot in [SWITCH, MODEL] {
        // B: no hold, the window is bound to X, the request is about X and could not be carried out
        let mut w = Win::new();
        w.say("startup", X, true);
        let mut asked = Asked::default();
        asked.note(on_file(slot, 100), in_window(&w));
        assert_eq!(named(&asked.leave(), slot), Some(100), "slot {slot}");
        // and a request noted in X while the window was then put in doubt (A1 after the bind)
        let mut asked = Asked::default();
        asked.note(on_file(slot, 100), in_window(&w));
        w.say("clear", Y, false);
        asked.note(on_file(slot, 100), in_window(&w));
        assert_eq!(named(&asked.leave(), slot), Some(100), "slot {slot}: in doubt now, still void");
    }
}

#[test]
fn leaving_voids_both_slots_and_nothing_that_was_not_asked() {
    let mut w = Win::new();
    w.say("startup", X, true);
    let mut asked = Asked::default();
    assert_eq!(asked.leave(), Voided::default(), "nothing on file, nothing to void");
    asked.note([Some(100), Some(200)], in_window(&w));
    assert_eq!(asked.leave(), Voided { switch: Some(100), model: Some(200), cap: false });
    // a request that shows up after the window was left is a request of the next window
    asked.note([Some(101), None], None);
    assert_eq!(asked.leave().switch, Some(101), "only what a later look noted");
}

// A plan for an empty window is not ended by a newer request either: `tally session clear` has answered "moved"
// by the time it is looked at again, and cancelling it then is the lie the stage D close-out review removed.

#[test]
fn a_plan_for_an_empty_window_older_than_the_newest_request_still_applies() {
    let fresh = |token| Intent { kind: Kind::Fresh, id: String::new(), revision: 0, token };
    let mut w = Win::new();
    w.say("startup", X, true);
    assert_eq!(w.judge(&fresh(7), 7, false), Verdict::Apply);
    assert_eq!(w.judge(&fresh(7), 8, false), Verdict::Apply, "a request that came after the plan does not end it");
    w.say("clear", Y, false);
    assert_eq!(w.judge(&fresh(7), 8, false), Verdict::Apply, "in doubt too");
}

// A plan that opens an empty window carries no conversation (`identity::decide` puts `fresh` first for the same
// reason), so a window in doubt does not stop it: stopping it after the request was answered "moved" is a lie.

#[test]
fn a_plan_for_an_empty_window_is_not_held_by_a_window_in_doubt() {
    let fresh = Intent { kind: Kind::Fresh, id: String::new(), revision: 0, token: 0 };
    // a clear whose new file is not there yet
    let mut w = Win::new();
    w.say("startup", X, true);
    w.say("clear", Y, false);
    assert!(w.b.blocked());
    assert_eq!(w.judge(&fresh, 0, false), Verdict::Apply);
    // a fork that may or may not be the foreground
    let mut w = Win::new();
    w.say("startup", X, true);
    w.say("fork", Y, true);
    assert!(w.b.blocked());
    assert_eq!(w.judge(&fresh, 0, false), Verdict::Apply);
    // never bound at all, and bound and sure
    assert_eq!(Win::new().judge(&fresh, 0, false), Verdict::Apply);
    let mut w = Win::new();
    w.say("startup", X, true);
    assert_eq!(w.judge(&fresh, 0, false), Verdict::Apply);
    // the same doubt still stops a plan that carries a conversation
    let mut w = Win::new();
    w.say("startup", X, true);
    w.say("clear", Y, false);
    assert_eq!(w.judge(&plan(&w, Kind::Request, X, 0), 0, false), Verdict::Wait);
}
