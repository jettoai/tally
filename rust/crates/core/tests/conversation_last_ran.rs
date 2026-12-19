//! The last-ran record of jettoai/tally#29 package C1. Expected values are written out (the order of
//! the layers, the refusals, the generations), not derived from the code under test.
use std::cell::Cell;
use std::path::{Path, PathBuf};
use tally_core::accounts::conversation_last_ran::{self as lr, Account, Choice, Higher, Recorded, Resumed, Why};
use tally_core::accounts::conversation_pin::Listing;
use tally_core::accounts::eligibility::Eligibility;

const ID: &str = "763815df-1111-4222-8333-444455556666";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";

struct World {
    pins: PathBuf,
    cwd: String,
    other_cwd: String,
    state: PathBuf,
}

fn world() -> World {
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let root = std::env::temp_dir().join(format!("lastran{}-{}", std::process::id(), NEXT.fetch_add(1, std::sync::atomic::Ordering::SeqCst)));
    let _ = std::fs::remove_dir_all(&root);
    let (cwd, other) = (root.join("proj"), root.join("elsewhere"));
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    let root = std::fs::canonicalize(root).unwrap();
    let state = root.join("claude.json");
    sign_in(&state, "a@example.test");
    World { pins: root.join("pins"), cwd: root.join("proj").to_str().unwrap().into(), other_cwd: root.join("elsewhere").to_str().unwrap().into(), state }
}

fn sign_in(state: &Path, mail: &str) {
    std::fs::write(state, format!("{{\"oauthAccount\":{{\"emailAddress\":\"{mail}\"}}}}")).unwrap();
}

fn ran(w: &World, conversation: &str, account: &str, generation: u64) -> Recorded {
    lr::record(&w.pins, "claude", &w.cwd, conversation, account, Some(&w.state), generation).unwrap()
}

fn account(w: &World, eligibility: Eligibility, in_snapshot: bool, capped: bool) -> Account<'_> {
    Account { listing: Listing { in_snapshot, home_on_disk: in_snapshot, signed_out: false, state_file: Some(&w.state) }, eligibility, capped }
}

fn good(w: &World) -> Account<'_> {
    account(w, Eligibility::Eligible, true, false)
}

/// Run `resume_account` and say how often the facts were read and the ranking ran.
fn resume(w: &World, conversation: Option<&str>, higher: Higher, facts: Account<'_>) -> (Result<Resumed, Choice>, u32, u32) {
    let (facts_read, ranked) = (Cell::new(0), Cell::new(0));
    let got = lr::resume_account(&w.pins, "claude", &w.cwd, conversation, higher, |_| { facts_read.set(facts_read.get() + 1); facts }, || { ranked.set(ranked.get() + 1); Some("GM".into()) });
    (got, facts_read.get(), ranked.get())
}

#[test]
fn a_known_resume_with_a_record_never_runs_the_ranking_and_a_new_conversation_always_does() {
    let w = world();
    ran(&w, ID, "A", 100);
    let (got, facts, ranked) = resume(&w, Some(ID), Higher::None, good(&w));
    assert_eq!((got, facts, ranked), (Ok(Resumed::LastRan("A".into())), 1, 0), "the record decides; GM is never asked");
    // not a known resume (a new conversation), another conversation, another directory, another provider
    for conversation in [None, Some(OTHER)] {
        let (got, facts, ranked) = resume(&w, conversation, Higher::None, good(&w));
        assert_eq!((got, facts, ranked), (Ok(Resumed::Ranked(Some("GM".into()))), 0, 1), "{conversation:?} inherits nothing");
    }
    assert_eq!(lr::lookup(&w.pins, "claude", &w.other_cwd, ID), lr::Lookup::Absent);
    assert_eq!(lr::lookup(&w.pins, "codex", &w.cwd, ID), lr::Lookup::Absent);
}

#[test]
fn each_layer_above_wins_and_neither_the_record_nor_the_ranking_is_touched() {
    let w = world();
    ran(&w, ID, "A", 100);
    // `--account` > conversation pin > project or app pin > cap > this record
    for higher in [Higher::AccountFlag, Higher::ConversationPin, Higher::ProjectPin, Higher::Cap] {
        let (got, facts, ranked) = resume(&w, Some(ID), higher, good(&w));
        assert_eq!((got, facts, ranked), (Ok(Resumed::Higher(higher)), 0, 0), "{higher:?}");
    }
}

#[test]
fn the_four_revocations_and_an_unconfirmed_account_stop_the_launch_and_never_rank() {
    let w = world();
    ran(&w, ID, "A", 100);
    for (why, word) in [(Eligibility::Removing, "removing"), (Eligibility::Disabled, "disabled"), (Eligibility::SignedOut, "signedOut"), (Eligibility::NoSubscription, "noSubscription"), (Eligibility::Unknown, "unknown")] {
        let (got, facts, ranked) = resume(&w, Some(ID), Higher::None, account(&w, why, true, false));
        assert_eq!(got, Err(Choice::Refused { account: "A".into(), why: Why::Revoked(why) }), "{word}");
        assert_eq!((facts, ranked), (1, 0), "{word}: refused, never landed on GM");
        assert_eq!(why.name(), word);
    }
    // listed in nothing the snapshot knows but its home is still on disk
    let unlisted = Account { listing: Listing { in_snapshot: false, home_on_disk: true, signed_out: false, state_file: Some(&w.state) }, eligibility: Eligibility::Eligible, capped: false };
    let (got, _, ranked) = resume(&w, Some(ID), Higher::None, unlisted);
    assert_eq!((got, ranked), (Err(Choice::Refused { account: "A".into(), why: Why::Unlisted }), 0));
    assert!(matches!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Found(_)), "a refusal keeps the history");
}

#[test]
fn an_account_that_is_gone_or_now_somebody_else_is_dropped_and_the_ranking_takes_over() {
    let w = world();
    ran(&w, ID, "A", 100);
    // the fleet does not list it and its home is gone: it is not "revoked", it left
    let gone = Account { listing: Listing { in_snapshot: false, home_on_disk: false, signed_out: false, state_file: None }, eligibility: Eligibility::Unknown, capped: false };
    let (got, _, ranked) = resume(&w, Some(ID), Higher::None, gone);
    assert_eq!((got, ranked), (Ok(Resumed::Ranked(Some("GM".into()))), 1));
    assert_eq!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Absent, "it can never apply again");
    // the home was signed in as somebody else since the record was written
    ran(&w, ID, "A", 200);
    sign_in(&w.state, "someone-else@example.test");
    let (got, _, ranked) = resume(&w, Some(ID), Higher::None, good(&w));
    assert_eq!((got, ranked), (Ok(Resumed::Ranked(Some("GM".into()))), 1), "never given to the new login");
    assert_eq!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Absent);
}

#[test]
fn a_capped_account_is_left_to_the_ranking_and_the_record_stays() {
    let w = world();
    ran(&w, ID, "A", 100);
    let (got, facts, ranked) = resume(&w, Some(ID), Higher::None, account(&w, Eligibility::Eligible, true, true));
    assert_eq!((got, facts, ranked), (Ok(Resumed::Ranked(Some("GM".into()))), 1, 1));
    assert!(matches!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Found(r) if r.account == "A"), "the cap passes, the history does not");
    assert_eq!(lr::choose(&w.pins, "claude", &w.cwd, Some(ID), Higher::None, |_| account(&w, Eligibility::Eligible, true, true)), Choice::Capped("A".into()));
}

#[test]
fn a_late_report_from_an_older_child_never_overwrites_a_newer_generation() {
    let w = world();
    assert_eq!(ran(&w, ID, "A", 100), Recorded::Written);
    assert_eq!(ran(&w, ID, "B", 300), Recorded::Written, "the same conversation moved across accounts");
    assert_eq!(ran(&w, ID, "A", 200), Recorded::Stale, "the child that started before B reports late");
    assert_eq!(ran(&w, ID, "B", 300), Recorded::Unchanged);
    let lr::Lookup::Found(r) = lr::lookup(&w.pins, "claude", &w.cwd, ID) else { panic!("kept") };
    assert_eq!((r.account.as_str(), r.generation), ("B", 300));
    assert!(lr::record(&w.pins, "claude", &w.cwd, ID, "A", None, 0).is_err(), "generation 0 is no evidence");
}

#[test]
fn the_record_is_private_in_its_own_directory_and_holds_a_digest_not_the_address() {
    use std::os::unix::fs::PermissionsExt;
    let w = world();
    ran(&w, ID, "A", 100);
    let files: Vec<_> = std::fs::read_dir(lr::dir(&w.pins)).unwrap().flatten().collect();
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].metadata().unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::metadata(lr::dir(&w.pins)).unwrap().permissions().mode() & 0o777, 0o700);
    let text = std::fs::read_to_string(files[0].path()).unwrap();
    assert!(!text.contains("a@example.test") && text.contains("identityEmail"), "{text}");
    // a pin's own prune and --auto work on the pin directory and leave this one alone
    assert_eq!(std::fs::read_dir(&w.pins).unwrap().flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count(), 0);
    assert_eq!(lr::forget(&w.pins, "claude", &w.cwd, ID), Ok(true));
    assert_eq!(lr::forget(&w.pins, "claude", &w.cwd, ID), Ok(false));
}

#[test]
fn an_unreadable_record_is_said_not_treated_as_a_conversation_nobody_ran() {
    let w = world();
    ran(&w, ID, "A", 100);
    let file = std::fs::read_dir(lr::dir(&w.pins)).unwrap().flatten().next().unwrap().path();
    std::fs::write(file, "{not json").unwrap();
    assert_eq!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Unreadable);
    // the choice has no account to go back to, so the ranking decides, as it always did
    let (got, facts, ranked) = resume(&w, Some(ID), Higher::None, good(&w));
    assert_eq!((got, facts, ranked), (Ok(Resumed::Ranked(Some("GM".into()))), 0, 1));
    // and the next trusted report replaces it
    assert_eq!(ran(&w, ID, "B", 400), Recorded::Written);
}

#[test]
fn the_pin_store_and_the_last_ran_directory_do_not_touch_each_other() {
    use tally_core::accounts::conversation_pin as cp;
    let w = world();
    ran(&w, ID, "A", 100);
    // a pin written beside an existing record, and then the pin's own clear and prune paths
    cp::save(&w.pins, "claude", &w.cwd, ID, "B", Some(&w.state), "1:100").unwrap();
    assert_eq!(cp::load(&w.pins, "claude", &w.cwd, ID).unwrap().account, "B");
    assert!(cp::has_request(&w.pins, "claude", &w.cwd, "1:100"), "the subdirectory is not read as a pin");
    assert_eq!(cp::clear(&w.pins, "claude", &w.cwd, ID), Ok(true));
    assert!(matches!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Found(r) if r.account == "A"), "ending a pin keeps where it ran");
    // and the other way: a pin saved after the record leaves it alone, whatever the pin prune does
    for n in 0..cp::MAX_PINS + 3 {
        cp::save(&w.pins, "claude", &w.cwd, &format!("{n:08x}-1111-4222-8333-444455556666"), "B", None, &format!("{n}:1")).unwrap();
    }
    assert!(matches!(lr::lookup(&w.pins, "claude", &w.cwd, ID), lr::Lookup::Found(_)), "pin pruning never reaches the records");
}
