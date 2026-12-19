//! Which conversation a supervised Claude is in, from SessionStart reports and the status line, row by
//! row of the dual-channel table and the event table of the design (jettoai/tally#30). Expected answers
//! are written from those tables; a time, an arrival order or a preferred channel never settles a
//! disagreement, so every conflict row is run in both orders.

use std::collections::HashMap;
use tally_terminal_host::claude_start::binding::{Adoption, Binding, Claim, Evidence, HoldReason, Report, Source};
use tally_terminal_host::claude_start::intent::{judge, Intent, Kind, Verdict, World};
use tally_terminal_host::claude_start::transcript::FileState;

const X: &str = "aaaaaaaa-0000-4000-8000-00000000000a";
const Y: &str = "bbbbbbbb-0000-4000-8000-00000000000b";
const Z: &str = "cccccccc-0000-4000-8000-00000000000c";

fn path(id: &str) -> String {
    format!("/home/projects/-w/{id}.jsonl")
}

/// A binding and the disk it is shown: a file exists once `file` says so.
struct T {
    b: Binding,
    disk: HashMap<String, (u64, u64)>,
    seq: u64,
}

impl T {
    fn new() -> T {
        T { b: Binding::new(), disk: HashMap::new(), seq: 0 }
    }
    fn file(&mut self, id: &str, ino: u64) {
        self.disk.insert(path(id), (1, ino));
    }
    fn state(&self, p: &str) -> FileState {
        self.disk.get(p).map_or(FileState::Pending, |&(dev, ino)| FileState::Readable { dev, ino })
    }
    fn claim(&self, id: &str) -> Claim {
        Claim::new(id, &path(id), &self.state(&path(id)))
    }
    fn start(&mut self, source: &str, id: &str) {
        self.seq += 1;
        let claim = self.claim(id);
        self.b.start(Report { seq: self.seq, source: Source::parse(source), claim, valid: true });
    }
    fn start_invalid(&mut self, source: &str, id: &str) {
        self.seq += 1;
        let claim = self.claim(id);
        self.b.start(Report { seq: self.seq, source: Source::parse(source), claim, valid: false });
    }
    fn statusline(&mut self, id: Option<&str>) {
        let c = id.map(|i| self.claim(i));
        self.b.statusline(c);
    }
    fn settle(&mut self) -> Adoption {
        let disk = self.disk.clone();
        self.b.observe(&|c| disk.get(&c.path).map_or(FileState::Pending, |&(dev, ino)| FileState::Readable { dev, ino }));
        self.b.settle()
    }
}

fn bind(id: &str, evidence: Evidence, revision: u64) -> Adoption {
    Adoption::Bind { id: id.into(), path: path(id), evidence, revision }
}

fn hold(reason: HoldReason, revision: u64) -> Adoption {
    Adoption::Hold { reason, revision }
}

#[test]
fn one_channel_alone_binds_with_its_own_evidence_and_the_same_thing_again_is_not_news() {
    let mut t = T::new();
    t.file(X, 1);
    t.start("startup", X);
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 1));
    // the same event reported again (a new arrival, same id and file): nothing moves
    t.start("startup", X);
    assert_eq!(t.settle(), Adoption::NoChange);
    assert_eq!(t.b.revision(), 1);

    let mut s = T::new();
    s.file(X, 1);
    s.statusline(Some(X));
    assert_eq!(s.settle(), bind(X, Evidence::Statusline, 1));
    s.statusline(Some(X));
    assert_eq!(s.settle(), Adoption::NoChange);
    // both channels naming the same id and file keep the level of either; a SessionStart arriving after the status line changes nothing
    s.start("startup", X);
    assert_eq!(s.settle(), Adoption::NoChange);
    assert_eq!(s.b.bound().map(|b| b.id.as_str()), Some(X));
}

#[test]
fn a_report_older_than_one_already_taken_is_dropped() {
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.start("startup", X);
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 1));
    t.start("clear", Y);
    t.b.start(Report { seq: 1, source: Source::Clear, claim: t.claim(Z), valid: true });
    // the stale arrival (seq 1 after seq 2) is not Z
    assert_eq!(t.settle(), bind(Y, Evidence::SessionStart, 2));
}

#[test]
fn two_fresh_channels_that_disagree_hold_in_either_order() {
    for ss_first in [true, false] {
        let mut t = T::new();
        t.file(X, 1);
        t.file(Y, 2);
        if ss_first {
            t.start("startup", X);
            t.statusline(Some(Y));
        } else {
            t.statusline(Some(Y));
            t.start("startup", X);
        }
        assert_eq!(t.settle(), hold(HoldReason::Conflict, 1), "ss_first={ss_first}");
        assert!(t.b.blocked() && t.b.bound().is_none());
        // the status line coming round to the SessionStart's conversation settles it
        t.statusline(Some(X));
        assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 2), "ss_first={ss_first}");
    }
    // bound by SessionStart, then the status line names another one
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.start("startup", X);
    t.settle();
    t.statusline(Some(Y));
    assert_eq!(t.settle(), hold(HoldReason::Conflict, 2));
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 3));
}

#[test]
fn the_same_id_in_another_file_holds() {
    let mut t = T::new();
    t.file(X, 1);
    t.start("startup", X);
    t.settle();
    t.file(X, 9);
    t.start("resume", X);
    assert_eq!(t.settle(), hold(HoldReason::Replaced, 2));
    // the bound file itself swapped under a quiet window is the same row
    let mut u = T::new();
    u.file(X, 1);
    u.statusline(Some(X));
    u.settle();
    u.file(X, 5);
    assert_eq!(u.settle(), hold(HoldReason::Replaced, 2));
    u.disk.remove(&path(X));
    assert_eq!(u.settle(), hold(HoldReason::Replaced, 2));
}

#[test]
fn a_status_line_read_before_a_clear_is_revoked_and_its_old_sidecar_never_returns() {
    let mut t = T::new();
    t.file(X, 1);
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::Statusline, 1));
    // clear into Y, whose file is not there yet: X is masked at once
    t.start("clear", Y);
    t.statusline(Some(X));
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    assert!(t.b.bound().is_none() && t.b.blocked());
    // the sidecar still says X, tick after tick: not a report
    for _ in 0..3 {
        t.statusline(Some(X));
        assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    }
    t.file(Y, 2);
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(Y, Evidence::SessionStart, 3));
    // adopted Y: the old X sidecar neither returns as news nor conflicts
    t.statusline(Some(X));
    assert_eq!(t.settle(), Adoption::NoChange);
    // a resume of X by name does bring it back as a conversation
    t.file(X, 1);
    t.start("resume", X);
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 4));
}

#[test]
fn consecutive_clears_never_adopt_the_one_in_between() {
    let mut t = T::new();
    t.file(X, 1);
    t.start("startup", X);
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 1));
    // Verified X, clear Y: hold X, candidate Y
    t.start("clear", Y);
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    // clear Z: hold, candidate Z
    t.start("clear", Z);
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    // Y's file arrives late: refused
    t.file(Y, 2);
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    assert!(t.b.bound().is_none());
    // the report of Y arriving again after Z's is as old as it is
    t.b.start(Report { seq: 2, source: Source::Clear, claim: t.claim(Y), valid: true });
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    // Z's real file completes: verified Z
    t.file(Z, 3);
    assert_eq!(t.settle(), bind(Z, Evidence::SessionStart, 3));
    assert_eq!(t.b.bound().map(|b| b.id.as_str()), Some(Z));
}

#[test]
fn compact_reconfirms_the_same_file_and_waits_on_another_id() {
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.start("startup", X);
    t.settle();
    // the same id and file again: nothing is replayed or reset
    t.start("compact", X);
    assert_eq!(t.settle(), Adoption::NoChange);
    assert_eq!(t.b.revision(), 1);
    // another id: wait, do not move
    t.start("compact", Y);
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    assert!(t.b.bound().is_none());
}

#[test]
fn a_fork_while_something_is_bound_never_takes_the_foreground() {
    // the foreground is still X (the status line says so): the fork was elsewhere
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.start("startup", X);
    t.settle();
    t.start("fork", Y);
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    assert_ne!(t.b.bound().map(|b| b.id.as_str()), Some(Y));
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 3));
    // the foreground did move to Y (the status line says Y too): adopted
    let mut u = T::new();
    u.file(X, 1);
    u.file(Y, 2);
    u.start("startup", X);
    u.settle();
    u.start("fork", Y);
    u.statusline(Some(Y));
    assert_eq!(u.settle(), bind(Y, Evidence::SessionStart, 2));
    // a fork when nothing is bound is the new branch of a fork launch
    let mut f = T::new();
    f.file(Y, 2);
    f.start("fork", Y);
    assert_eq!(f.settle(), bind(Y, Evidence::SessionStart, 1));
}

#[test]
fn a_resume_or_picker_choice_moves_the_binding_only_when_the_new_file_is_verified() {
    let mut t = T::new();
    t.file(X, 1);
    t.start("startup", X); // the picker's own temporary conversation
    assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 1));
    t.start("resume", Y);
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    assert!(t.b.blocked());
    t.file(Y, 2);
    assert_eq!(t.settle(), bind(Y, Evidence::SessionStart, 3));
    // a start whose file is not there yet holds from the first look
    let mut s = T::new();
    s.start("startup", X);
    assert_eq!(s.settle(), hold(HoldReason::Transition, 1));
    s.file(X, 1);
    assert_eq!(s.settle(), bind(X, Evidence::SessionStart, 2));
}

#[test]
fn a_report_that_cannot_be_checked_or_a_word_nobody_knows_holds_only_what_it_could_have_moved() {
    // bound, then an unreadable clear: the old one is gone either way
    let mut t = T::new();
    t.file(X, 1);
    t.start("startup", X);
    t.settle();
    t.start_invalid("clear", Y);
    assert_eq!(t.settle(), hold(HoldReason::Transition, 2));
    assert!(t.b.bound().is_none());
    // an unknown source while bound: hold; with nothing bound: nothing
    let mut u = T::new();
    u.file(X, 1);
    u.start("telepathy", X);
    assert_eq!(u.settle(), Adoption::NoChange);
    u.start("startup", X);
    u.settle();
    u.start("telepathy", Y);
    assert_eq!(u.settle(), hold(HoldReason::UnknownSource, 2));
    // an uncheckable compact holds; a checkable compact of the bound file lifts it
    let mut c = T::new();
    c.file(X, 1);
    c.start("startup", X);
    c.settle();
    c.start_invalid("compact", X);
    assert_eq!(c.settle(), hold(HoldReason::Ambiguous, 2));
    c.start("compact", X);
    assert_eq!(c.settle(), bind(X, Evidence::SessionStart, 3));
}

#[test]
fn a_lost_report_distrusts_the_old_binding_until_a_later_report_confirms() {
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::Statusline, 1));
    t.b.lost();
    t.statusline(Some(X));
    assert_eq!(t.settle(), hold(HoldReason::Lost, 2));
    assert!(t.b.blocked());
    // the sidecar of the distrusted binding is not a confirmation
    t.statusline(Some(X));
    assert_eq!(t.settle(), hold(HoldReason::Lost, 2));
    t.start("clear", Y);
    assert_eq!(t.settle(), bind(Y, Evidence::SessionStart, 3));
}

// Line review of 94b782d..b7653ca, C1: the newest report decides what the window waits for.

#[test]
fn a_newer_report_that_cannot_be_checked_drops_the_candidate_of_an_earlier_one() {
    // X is bound, the window is cleared into Y (its file is not there yet), and then ANOTHER report moves
    // it again (to Z) that fails the checks: the window may be in Z or anywhere, never known to be in Y.
    for second in ["clear", "resume", "fork", "compact", "startup", "telepathy"] {
        let mut t = T::new();
        t.file(X, 1);
        t.start("startup", X);
        assert_eq!(t.settle(), bind(X, Evidence::SessionStart, 1), "{second}");
        t.start("clear", Y);
        assert_eq!(t.settle(), hold(HoldReason::Transition, 2), "{second}");
        t.start_invalid(second, Z);
        assert_eq!(t.settle(), hold(HoldReason::Transition, 2), "{second}: still waiting");
        // no status line installed: Y's file completing is all that happens next
        t.file(Y, 2);
        assert_eq!(t.settle(), hold(HoldReason::Transition, 2), "{second}: Y must not be adopted");
        assert!(t.b.bound().is_none() && t.b.blocked(), "{second}");
        // a report that can be checked ends the wait, and names what the window is in
        t.file(Z, 3);
        t.start("clear", Z);
        assert_eq!(t.settle(), bind(Z, Evidence::SessionStart, 3), "{second}");
    }
    // the same with the first candidate coming from a fork of another id while X stays bound
    let mut f = T::new();
    f.file(X, 1);
    f.start("startup", X);
    f.settle();
    f.start("fork", Y);
    assert_eq!(f.settle(), hold(HoldReason::Ambiguous, 2));
    f.start_invalid("compact", Z);
    f.file(Y, 2);
    f.statusline(Some(Y));
    let a = f.settle();
    assert!(!matches!(a, Adoption::Bind { ref id, evidence: Evidence::SessionStart, .. } if id == Y), "the dropped candidate came back: {a:?}");
    assert!(f.b.blocked());
}

// C2: a fork or a compact of another id is only settled by a status line reading made AFTER it.

fn judged(t: &T, plan_revision: u64) -> Verdict {
    let plan = Intent { kind: Kind::Request, id: X.into(), revision: plan_revision, token: 7 };
    let w = World { bound: t.b.bound().map(|b| b.id.as_str()), blocked: t.b.blocked(), revision: t.b.revision(), latest_token: 7, cap_active: true };
    judge(&plan, &w)
}

fn after_a_fork_with_the_sidecar_still_old() -> T {
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::Statusline, 1));
    // one poll: the fork report arrives and the sidecar on disk is still the one written before it
    t.start("fork", Y);
    t.statusline(Some(X));
    t
}

#[test]
fn a_fork_is_not_undone_by_the_status_line_reading_that_stood_before_it() {
    let mut t = after_a_fork_with_the_sidecar_still_old();
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    assert!(t.b.bound().is_none() && t.b.blocked());
    assert_eq!(judged(&t, 1), Verdict::Wait, "a plan made at X must not be told to go on");
    // the same reading again, poll after poll, is not news
    for _ in 0..3 {
        t.statusline(Some(X));
        assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    }
    assert_eq!(judged(&t, 1), Verdict::Wait);
}

#[test]
fn a_reading_made_after_the_fork_settles_it() {
    // the status line goes away and comes back saying X: written after the fork
    let mut t = after_a_fork_with_the_sidecar_still_old();
    t.settle();
    t.statusline(None);
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    t.statusline(Some(X));
    assert_eq!(t.settle(), bind(X, Evidence::Statusline, 3));
    assert!(!t.b.blocked());
    // or it says Y: the foreground did move
    let mut u = after_a_fork_with_the_sidecar_still_old();
    u.settle();
    u.statusline(Some(Y));
    assert_eq!(u.settle(), bind(Y, Evidence::SessionStart, 3));
    // or a later report names the bound conversation again
    let mut s = after_a_fork_with_the_sidecar_still_old();
    s.settle();
    s.start("compact", X);
    assert_eq!(s.settle(), bind(X, Evidence::Statusline, 3));
}

#[test]
fn a_compact_of_another_id_waits_for_a_reading_made_after_it_the_same_way() {
    let mut t = T::new();
    t.file(X, 1);
    t.file(Y, 2);
    t.statusline(Some(X));
    t.settle();
    t.start("compact", Y);
    t.statusline(Some(X));
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
    t.statusline(Some(X));
    assert_eq!(t.settle(), hold(HoldReason::Ambiguous, 2));
}
