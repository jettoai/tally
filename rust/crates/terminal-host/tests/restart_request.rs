//! A switch or model request a dead supervisor left is taken over by the next window that resumes the
//! same full conversation (jettoai/tally#29, package C2). The expected outcomes come from the brief:
//! a live owner, a reused pid, no id, another id and a request past seven days are never taken; two
//! claimants get one winner; a claimant that dies is replaced unless it may already have started the
//! child, which is never redone. Owners are real processes (a live `sleep`, a reaped `true`).
mod common;
use common::scratch;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Barrier};
use tally_terminal_host::proc_tty::start_text;
use tally_terminal_host::recovery::Proc;
use tally_terminal_host::restart_request::{begin_spawn, claim, drop_superseded, finish, keeps_dead_slot, superseded, Kind, KEEP_MS};

const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";
const NOW: u64 = 1_800_000_000_000;
const NOT_SERVED: &dyn Fn(Kind, u32, u64) -> bool = &|_, _, _| false;

fn me() -> Proc {
    let pid = std::process::id();
    Proc { pid, start: start_text(pid).expect("this process has a start") }
}

/// A live process that is not this one, and the Proc that names it.
fn sleeper() -> (Child, Proc) {
    let c = Command::new("/bin/sleep").arg("60").stdin(Stdio::null()).spawn().unwrap();
    let pid = c.id();
    let start = (0..50)
        .find_map(|_| {
            let s = start_text(pid);
            if s.is_none() {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            s
        })
        .expect("the sleeper has a start");
    (c, Proc { pid, start })
}

/// A pid that existed and is gone.
fn dead_pid() -> u32 {
    let mut c = Command::new("/usr/bin/true").spawn().unwrap();
    let pid = c.id();
    c.wait().unwrap();
    pid
}

fn tally() -> PathBuf {
    let d = scratch("restart").join(".tally");
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn switch_body(epoch: u64, account: &str, conversation: &str) -> String {
    format!("{epoch}\n{account}\n{conversation}\npicker\n")
}

fn model_body(epoch: u64, model: &str, conversation: &str) -> String {
    format!("{epoch}\n{model}\n\n{conversation}\n")
}

fn put(t: &Path, kind: Kind, pid: u32, body: &str) {
    let dir = t.join(kind.name());
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(pid.to_string()), body).unwrap();
}

fn present(t: &Path, kind: Kind, pid: u32) -> bool {
    t.join(kind.name()).join(pid.to_string()).exists()
}

fn take(t: &Path, conversation: &str, who: &Proc) -> Vec<(Kind, String)> {
    claim(t, conversation, who, NOW, NOT_SERVED).into_iter().map(|c| (c.kind, c.body)).collect()
}

#[test]
fn a_request_of_a_dead_supervisor_is_taken_by_the_window_resuming_its_conversation() {
    let t = tally();
    let owner = dead_pid();
    let body = switch_body(NOW - 5_000, "claude:B", ID);
    put(&t, Kind::Switch, owner, &body);
    assert_eq!(take(&t, ID, &me()), vec![(Kind::Switch, body)]);
}

#[test]
fn a_live_owner_and_a_reused_pid_are_never_taken() {
    let t = tally();
    let (mut live, _) = sleeper();
    // a request for a pid some process holds: the owner, or whatever the pid was reused by (a legacy file has no start time)
    put(&t, Kind::Switch, live.id(), &switch_body(NOW - 1_000, "claude:B", ID));
    let parent = std::os::unix::process::parent_id();
    put(&t, Kind::Model, parent, &model_body(NOW - 1_000, "opus", ID));
    assert_eq!(take(&t, ID, &me()), vec![]);
    assert!(present(&t, Kind::Switch, live.id()) && present(&t, Kind::Model, parent));
    live.kill().unwrap();
    live.wait().unwrap();
}

#[test]
fn a_request_without_the_full_id_or_with_another_one_is_never_taken() {
    let t = tally();
    let (none, short, other) = (dead_pid(), dead_pid() + 1_000_000, dead_pid() + 2_000_000);
    put(&t, Kind::Switch, none, &format!("{}\nclaude:B\n\n\n", NOW - 1_000));
    put(&t, Kind::Switch, short, &format!("{}\nclaude:B\n", NOW - 1_000));
    put(&t, Kind::Switch, other, &switch_body(NOW - 1_000, "claude:B", OTHER));
    assert_eq!(take(&t, ID, &me()), vec![]);
    assert_eq!(take(&t, &ID[..8], &me()), vec![], "a prefix of the id is not the id");
    assert!(!keeps_dead_slot(Kind::Switch, &format!("{}\nclaude:B\n\n\n", NOW - 1_000), NOW), "an id-less request is swept as before");
    assert!(keeps_dead_slot(Kind::Switch, &switch_body(NOW - 1_000, "claude:B", ID), NOW));
}

#[test]
fn two_conversations_each_get_their_own_request_and_neither_disturbs_the_other() {
    let t = tally();
    let (a, b) = (dead_pid(), dead_pid() + 1_000_000);
    put(&t, Kind::Switch, a, &switch_body(NOW - 2_000, "claude:A", ID));
    put(&t, Kind::Switch, b, &switch_body(NOW - 1_000, "claude:B", OTHER));
    let got = take(&t, ID, &me());
    assert_eq!(got.len(), 1);
    assert!(got[0].1.contains("claude:A"));
    assert!(present(&t, Kind::Switch, b), "the other conversation's request is untouched");
    let again = take(&t, OTHER, &me());
    assert!(again[0].1.contains("claude:B"));
}

#[test]
fn two_claimants_at_once_give_exactly_one_winner() {
    for round in 0..15 {
        let t = Arc::new(tally());
        put(&t, Kind::Switch, dead_pid(), &switch_body(NOW - 1_000, "claude:B", ID));
        let (mut kid, other) = sleeper();
        let gate = Arc::new(Barrier::new(2));
        let handles: Vec<_> = [me(), other]
            .into_iter()
            .map(|who| {
                let (t, gate) = (t.clone(), gate.clone());
                std::thread::spawn(move || {
                    gate.wait();
                    take(&t, ID, &who).len()
                })
            })
            .collect();
        let won: usize = handles.into_iter().map(|h| h.join().unwrap()).sum();
        assert_eq!(won, 1, "round {round}: one claimant only");
        kid.kill().unwrap();
        kid.wait().unwrap();
    }
}

#[test]
fn two_requests_in_the_same_millisecond_take_effect_once_and_both_files_go() {
    let t = tally();
    let (low, high) = (dead_pid(), dead_pid() + 1_000_000);
    put(&t, Kind::Switch, low, &switch_body(NOW - 1_000, "claude:A", ID));
    put(&t, Kind::Switch, high, &switch_body(NOW - 1_000, "claude:B", ID));
    let got = claim(&t, ID, &me(), NOW, NOT_SERVED);
    assert_eq!(got.len(), 1, "one effect for one conversation");
    assert!(got[0].body.contains("claude:B"), "the same millisecond is settled by the higher pid, the same way every time");
    assert!(begin_spawn(&t, &got[0].id, &me()) && finish(&t, &got[0].id, &me(), true));
    assert!(!present(&t, Kind::Switch, low) && !present(&t, Kind::Switch, high), "the older one is superseded and removed with it");
    assert_eq!(take(&t, ID, &me()), vec![], "once");
}

#[test]
fn a_newer_request_wins_over_an_older_one_of_the_same_kind_and_both_kinds_arrive_together() {
    let t = tally();
    put(&t, Kind::Switch, dead_pid(), &switch_body(NOW - 9_000, "claude:A", ID));
    put(&t, Kind::Switch, dead_pid() + 1_000_000, &switch_body(NOW - 3_000, "claude:B", ID));
    put(&t, Kind::Model, dead_pid() + 2_000_000, &model_body(NOW - 2_000, "opus", ID));
    let got = take(&t, ID, &me());
    assert_eq!(got.len(), 2);
    assert!(got.iter().any(|(k, b)| *k == Kind::Switch && b.contains("claude:B")));
    assert!(got.iter().any(|(k, b)| *k == Kind::Model && b.starts_with(&format!("{}\nopus", NOW - 2_000))));
}

#[test]
fn a_legacy_model_request_and_the_handoff_token() {
    let t = tally();
    let (m, h) = (dead_pid(), dead_pid() + 1_000_000);
    put(&t, Kind::Model, m, &model_body(NOW - 1_000, "sonnet", ID));
    put(&t, Kind::Switch, h, &switch_body(NOW - 1_000, "--handoff", ID));
    let got = take(&t, ID, &me());
    assert_eq!(got.len(), 1, "--handoff follows the cap rules of a running session and is left alone");
    assert_eq!(got[0].0, Kind::Model);
    assert!(present(&t, Kind::Switch, h));
}

#[test]
fn a_request_the_pin_store_already_holds_is_not_taken_again() {
    let t = tally();
    let owner = dead_pid();
    put(&t, Kind::Switch, owner, &switch_body(NOW - 1_000, "claude:B", ID));
    let served = move |k: Kind, pid: u32, epoch: u64| k == Kind::Switch && pid == owner && epoch == NOW - 1_000;
    assert!(claim(&t, ID, &me(), NOW, &served).is_empty());
}

#[test]
fn a_claimant_that_died_before_starting_is_replaced_and_one_that_may_have_started_is_not() {
    let t = tally();
    let owner = dead_pid();
    let body = switch_body(NOW - 1_000, "claude:B", ID);
    put(&t, Kind::Switch, owner, &body);
    // first claimant: a process that is gone by the time the successor looks
    let gone = Proc { pid: dead_pid(), start: "1".into() };
    let first = claim(&t, ID, &gone, NOW, NOT_SERVED);
    assert_eq!(first.len(), 1);
    // it died before "about to start the child": the successor takes the same record over
    let second = claim(&t, ID, &me(), NOW, NOT_SERVED);
    assert_eq!(second.len(), 1);
    assert_eq!(second[0].id, first[0].id, "the same record, not a new one");
    assert!(!begin_spawn(&t, &second[0].id, &gone), "a replaced claimant may not go on");
    // the successor reaches "about to start the child" and dies there
    assert!(begin_spawn(&t, &second[0].id, &me()));
    let (mut kid, third) = sleeper();
    // while the claimant lives nobody else takes it
    assert_eq!(claim(&t, ID, &third, NOW, NOT_SERVED).len(), 0);
    kid.kill().unwrap();
    kid.wait().unwrap();
    let after = Proc { pid: std::process::id(), start: "a start that is not this process's".into() };
    assert_eq!(claim(&t, ID, &after, NOW, NOT_SERVED).len(), 0, "the outcome cannot be judged: marked interrupted, never redone");
    assert_eq!(claim(&t, ID, &me(), NOW, NOT_SERVED).len(), 0);
    assert!(present(&t, Kind::Switch, owner), "the request stays until it expires, nothing is applied twice");
}

#[test]
fn finishing_removes_a_request_only_while_it_still_says_what_was_claimed() {
    let t = tally();
    let owner = dead_pid();
    put(&t, Kind::Switch, owner, &switch_body(NOW - 1_000, "claude:B", ID));
    let got = claim(&t, ID, &me(), NOW, NOT_SERVED);
    assert!(!finish(&t, &got[0].id, &me(), true), "finish before begin is refused");
    assert!(begin_spawn(&t, &got[0].id, &me()));
    put(&t, Kind::Switch, owner, &switch_body(NOW - 10, "claude:A", ID)); // a later write into the same slot
    assert!(finish(&t, &got[0].id, &me(), true));
    assert!(present(&t, Kind::Switch, owner), "a different request in the slot is not ours to remove");
}

#[test]
fn a_started_request_whose_file_could_not_be_removed_is_not_applied_again() {
    let t = tally();
    let owner = dead_pid();
    let body = switch_body(NOW - 1_000, "claude:B", ID);
    put(&t, Kind::Switch, owner, &body);
    let got = claim(&t, ID, &me(), NOW, NOT_SERVED);
    assert!(begin_spawn(&t, &got[0].id, &me()) && finish(&t, &got[0].id, &me(), true));
    put(&t, Kind::Switch, owner, &body); // the removal "failed": the same file is back
    assert_eq!(take(&t, ID, &me()), vec![]);
    assert!(!present(&t, Kind::Switch, owner), "and the leftover goes");
}

#[test]
fn a_failed_start_is_recorded_and_not_retried_by_itself() {
    let t = tally();
    put(&t, Kind::Switch, dead_pid(), &switch_body(NOW - 1_000, "claude:B", ID));
    let got = claim(&t, ID, &me(), NOW, NOT_SERVED);
    assert!(begin_spawn(&t, &got[0].id, &me()) && finish(&t, &got[0].id, &me(), false));
    assert_eq!(take(&t, ID, &me()), vec![]);
}

#[test]
fn seven_days_is_the_edge_and_an_expired_request_of_a_dead_supervisor_is_swept() {
    let t = tally();
    let (edge, old, kept) = (dead_pid(), dead_pid() + 1_000_000, std::os::unix::process::parent_id());
    put(&t, Kind::Switch, edge, &switch_body(NOW - KEEP_MS, "claude:B", ID));
    put(&t, Kind::Switch, old, &switch_body(NOW - KEEP_MS - 1, "claude:A", ID));
    put(&t, Kind::Model, kept, &model_body(NOW - KEEP_MS - 1, "opus", ID));
    let got = take(&t, ID, &me());
    assert_eq!(got.len(), 1);
    assert!(got[0].1.contains("claude:B"), "exactly seven days old is still taken");
    assert!(!present(&t, Kind::Switch, old), "past seven days with no owner: gone");
    assert!(present(&t, Kind::Model, kept), "past seven days but the owner pid is alive: kept");
    assert!(!keeps_dead_slot(Kind::Switch, &switch_body(NOW - KEEP_MS - 1, "claude:A", ID), NOW));
}

#[test]
fn the_slot_of_the_claiming_process_itself_is_never_taken() {
    let t = tally();
    put(&t, Kind::Switch, std::process::id(), &switch_body(NOW - 1_000, "claude:B", ID));
    assert_eq!(take(&t, ID, &me()), vec![]);
}

#[test]
fn writers_and_claims_running_together_lose_nothing() {
    let t = Arc::new(tally());
    let target = dead_pid();
    put(&t, Kind::Switch, target, &switch_body(NOW - 1_000, "claude:B", ID));
    let writer = {
        let t = t.clone();
        std::thread::spawn(move || {
            for i in 0..60u32 {
                put(&t, Kind::Model, 3_000_000 + i, &model_body(NOW - 500, "opus", OTHER));
            }
        })
    };
    let claimer = {
        let t = t.clone();
        std::thread::spawn(move || (0..30).map(|_| claim(&t, ID, &me(), NOW, NOT_SERVED).len()).sum::<usize>())
    };
    writer.join().unwrap();
    assert_eq!(claimer.join().unwrap(), 30, "the claimant keeps its own claim on every look, nobody else's file is taken");
    for i in 0..60u32 {
        assert!(present(&t, Kind::Model, 3_000_000 + i), "another conversation's request {i} survived the sweeps");
    }
}

#[test]
fn an_owner_killed_but_not_yet_reaped_has_gone_for_this_purpose() {
    let t = tally();
    let mut zombie = Command::new("/usr/bin/true").spawn().unwrap();
    let pid = zombie.id();
    std::thread::sleep(std::time::Duration::from_millis(300)); // exited, and its parent (this test) has not waited
    put(&t, Kind::Switch, pid, &switch_body(NOW - 1_000, "claude:B", ID));
    assert_eq!(take(&t, ID, &me()).len(), 1);
    zombie.wait().unwrap();
}

#[test]
fn a_request_past_seven_days_is_never_taken_even_when_it_is_the_only_one() {
    let t = tally();
    let owner = dead_pid();
    put(&t, Kind::Switch, owner, &switch_body(NOW - KEEP_MS - 1, "claude:B", ID));
    assert_eq!(take(&t, ID, &me()), vec![]);
    assert!(!present(&t, Kind::Switch, owner));
}

#[test]
fn a_child_one_millisecond_after_the_request_supersedes_it_and_the_same_millisecond_does_not() {
    // the request is written at 1_000 ms; a child's start is in microseconds
    assert!(!superseded(1_000, 999_000), "a child before the request");
    assert!(!superseded(1_000, 1_000_000), "the same millisecond");
    assert!(!superseded(1_000, 1_000_999), "inside the request's millisecond");
    assert!(superseded(1_000, 1_001_000), "one millisecond after");
    assert!(!superseded(1_000_000, 1_000_000), "microseconds are not read as milliseconds");
}

#[test]
fn requests_older_than_the_last_child_of_their_conversation_are_removed_and_nothing_else_is() {
    let t = tally();
    let (old_switch, old_model, newer, other, ) = (dead_pid(), dead_pid() + 1_000_000, dead_pid() + 2_000_000, dead_pid() + 3_000_000);
    let (mut live, _) = sleeper();
    put(&t, Kind::Switch, old_switch, &switch_body(NOW - 60_000, "claude:B", ID));
    put(&t, Kind::Model, old_model, &model_body(NOW - 60_000, "opus", ID));
    put(&t, Kind::Switch, newer, &switch_body(NOW - 1_000, "claude:B", ID));
    put(&t, Kind::Switch, other, &switch_body(NOW - 60_000, "claude:B", OTHER));
    put(&t, Kind::Switch, live.id(), &switch_body(NOW - 60_000, "claude:A", ID));
    assert_eq!(drop_superseded(&t, ID, (NOW - 30_000) * 1000), 2);
    assert!(!present(&t, Kind::Switch, old_switch) && !present(&t, Kind::Model, old_model));
    assert!(present(&t, Kind::Switch, newer), "written after the child started");
    assert!(present(&t, Kind::Switch, other), "another conversation");
    assert!(present(&t, Kind::Switch, live.id()), "a live owner may still read it");
    live.kill().unwrap();
    live.wait().unwrap();
}
