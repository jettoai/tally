//! The pin store of jettoai/tally#29: what is kept, what returns it, and what ends it. Expected
//! values are written out (the key parts, the verdict table), not derived from the code under test.
use std::path::{Path, PathBuf};
use tally_core::accounts::conversation_pin::{self as cp, Listing, Lookup, Verdict};

const ID: &str = "763815df-1111-4222-8333-444455556666";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";

struct World {
    dir: PathBuf,
    cwd: String,
    other_cwd: String,
    state: PathBuf,
}

fn scratch() -> PathBuf {
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let dir = std::env::temp_dir().join(format!("pin{}-{}", std::process::id(), NEXT.fetch_add(1, std::sync::atomic::Ordering::SeqCst)));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

fn world() -> World {
    let root = scratch();
    let (cwd, other) = (root.join("proj"), root.join("elsewhere"));
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    let state = root.join("claude.json");
    sign_in(&state, "b@example.test");
    World { dir: root.join("pins"), cwd: cwd.to_str().unwrap().into(), other_cwd: other.to_str().unwrap().into(), state }
}

fn sign_in(state: &Path, mail: &str) {
    std::fs::write(state, format!("{{\"oauthAccount\":{{\"emailAddress\":\"{mail}\"}}}}")).unwrap();
}

fn save(w: &World, conversation: &str, account: &str, request: &str) -> cp::Pin {
    cp::save(&w.dir, "claude", &w.cwd, conversation, account, Some(&w.state), request).unwrap()
}

fn listing(w: &World) -> Listing<'_> {
    Listing { in_snapshot: true, home_on_disk: true, signed_out: false, state_file: Some(&w.state) }
}

#[test]
fn a_saved_pin_comes_back_for_the_same_key_and_only_that_key() {
    let w = world();
    save(&w, ID, "claude:.claude-B", "1:100");
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID).unwrap().account, "claude:.claude-B");
    assert!(cp::load(&w.dir, "claude", &w.cwd, OTHER).is_none(), "a new conversation or a fork inherits nothing");
    assert!(cp::load(&w.dir, "claude", &w.other_cwd, ID).is_none(), "another directory inherits nothing");
    assert!(cp::load(&w.dir, "codex", &w.cwd, ID).is_none(), "another provider inherits nothing");
}

#[test]
fn the_file_is_private_and_holds_a_digest_not_the_address() {
    use std::os::unix::fs::PermissionsExt;
    let w = world();
    save(&w, ID, "B", "1:100");
    let file = std::fs::read_dir(&w.dir).unwrap().flatten().next().unwrap().path();
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::metadata(&w.dir).unwrap().permissions().mode() & 0o777, 0o700);
    let text = std::fs::read_to_string(file).unwrap();
    assert!(!text.contains("b@example.test"), "{text}");
    assert!(text.contains("identityEmail"), "{text}");
}

#[test]
fn saving_what_is_already_there_keeps_the_revision_and_a_new_request_or_account_moves_it() {
    let w = world();
    assert_eq!(save(&w, ID, "B", "1:100").revision, 1);
    assert_eq!(save(&w, ID, "B", "1:100").revision, 1);
    let again = save(&w, ID, "B", "1:200");
    assert_eq!((again.revision, again.requests), (2, vec!["1:100".to_string(), "1:200".to_string()]));
    assert_eq!(save(&w, ID, "C", "1:300").revision, 3);
}

#[test]
fn only_the_last_eight_requests_are_kept() {
    let w = world();
    for n in 0..12 {
        save(&w, ID, "B", &format!("1:{n}"));
    }
    let p = cp::load(&w.dir, "claude", &w.cwd, ID).unwrap();
    assert_eq!(p.requests.len(), 8);
    assert_eq!(p.requests.first().unwrap(), "1:4");
    assert!(cp::has_request(&w.dir, "claude", &w.cwd, "1:11"));
    assert!(!cp::has_request(&w.dir, "claude", &w.cwd, "1:3"));
    assert!(!cp::has_request(&w.dir, "claude", &w.other_cwd, "1:11"));
}

#[test]
fn clear_removes_only_that_conversations_pin() {
    let w = world();
    save(&w, ID, "B", "1:100");
    save(&w, OTHER, "C", "1:101");
    assert!(cp::clear(&w.dir, "claude", &w.cwd, ID).unwrap());
    assert!(!cp::clear(&w.dir, "claude", &w.cwd, ID).unwrap(), "nothing left to remove");
    assert!(cp::load(&w.dir, "claude", &w.cwd, ID).is_none());
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, OTHER).unwrap().account, "C");
}

#[test]
fn a_write_that_cannot_happen_is_an_error_and_leaves_the_old_pin() {
    let w = world();
    save(&w, ID, "B", "1:100");
    // a plain file where the directory must be: nothing can be created under it
    let blocked = w.dir.with_file_name("blocked");
    std::fs::write(&blocked, b"x").unwrap();
    assert!(cp::save(&blocked, "claude", &w.cwd, ID, "C", None, "1:200").is_err());
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID).unwrap().account, "B");
}

#[test]
fn keys_that_are_not_plain_are_refused() {
    let w = world();
    assert!(cp::save(&w.dir, "claude", &w.cwd, "../x", "B", None, "1:1").is_err());
    assert!(cp::save(&w.dir, "claude", &w.cwd, ID, "", None, "1:1").is_err());
}

#[test]
fn the_verdict_table() {
    let w = world();
    let pin = save(&w, ID, "B", "1:100");
    let kept = || cp::load(&w.dir, "claude", &w.cwd, ID).is_some();
    // listed, signed in as the same address
    assert_eq!(cp::judge(&w.dir, &pin, &listing(&w)), Verdict::Use);
    // logged out: kept
    assert_eq!(cp::judge(&w.dir, &pin, &Listing { signed_out: true, ..listing(&w) }), Verdict::SignedOut);
    assert!(kept());
    // not in this snapshot but the home is still there: kept
    assert_eq!(cp::judge(&w.dir, &pin, &Listing { in_snapshot: false, ..listing(&w) }), Verdict::Unlisted);
    assert!(kept());
    // the state file cannot be read: no evidence against it, kept
    assert_eq!(cp::judge(&w.dir, &pin, &Listing { state_file: Some(Path::new("/nonexistent/.claude.json")), ..listing(&w) }), Verdict::Use);
    assert!(kept());
    // the same id logged in as somebody else: dropped, never given to the new login
    sign_in(&w.state, "someone-else@example.test");
    assert_eq!(cp::judge(&w.dir, &pin, &listing(&w)), Verdict::Displaced);
    assert!(!kept());
    // gone from the fleet and from the disk: dropped
    sign_in(&w.state, "b@example.test");
    let pin = save(&w, ID, "B", "1:200");
    assert_eq!(cp::judge(&w.dir, &pin, &Listing { in_snapshot: false, home_on_disk: false, ..listing(&w) }), Verdict::Gone);
    assert!(!kept());
}

#[test]
fn a_pin_written_without_an_identity_survives_a_relogin_it_cannot_see() {
    let w = world();
    let pin = cp::save(&w.dir, "claude", &w.cwd, ID, "B", Some(Path::new("/nonexistent/.claude.json")), "1:1").unwrap();
    assert_eq!((pin.identity_uuid.clone(), pin.identity_email.clone()), (None, None));
    sign_in(&w.state, "anyone@example.test");
    assert_eq!(cp::judge(&w.dir, &pin, &listing(&w)), Verdict::Use);
}

#[test]
fn a_file_that_cannot_be_used_is_not_the_same_as_no_pin() {
    let w = world();
    assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Absent);
    let pin = save(&w, ID, "B", "1:1");
    assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Found(pin));
    let file = std::fs::read_dir(&w.dir).unwrap().flatten().map(|e| e.path()).find(|p| p.extension().is_some_and(|x| x == "json")).unwrap();
    for broken in ["", "{not json", "{\"version\":2}"] {
        std::fs::write(&file, broken).unwrap();
        assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Unreadable, "{broken:?}");
        assert!(cp::load(&w.dir, "claude", &w.cwd, ID).is_none());
    }
    // a pin file that names another conversation (copied or renamed by hand) is not this one's
    save(&w, OTHER, "C", "1:2");
    let other = std::fs::read_dir(&w.dir).unwrap().flatten().map(|e| e.path()).find(|p| std::fs::read_to_string(p).is_ok_and(|t| t.contains(OTHER))).unwrap();
    std::fs::copy(&other, &file).unwrap();
    assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Unreadable);
}

fn handoff(w: &World, conversation: &str, account: &str, request: &str) -> cp::HandoffPinWrite {
    cp::save_for_handoff(&w.dir, "claude", &w.cwd, conversation, account, Some(&w.state), request).unwrap().expect("a write that can be taken back")
}

fn withdraw(w: &World, write: &cp::HandoffPinWrite, after: Option<&str>, other: bool) -> Result<bool, cp::Error> {
    cp::withdraw_if_not_carried(&w.dir, write, after, other)
}

fn pin_file(w: &World) -> PathBuf {
    std::fs::read_dir(&w.dir).unwrap().flatten().map(|e| e.path()).find(|p| p.extension().is_some_and(|x| x == "json")).unwrap()
}

#[test]
fn withdraw_keeps_pin_when_same_conversation_is_carried() {
    let w = world();
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!(withdraw(&w, &write, Some(ID), false), Ok(false));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID).unwrap().account, "B");
}

#[test]
fn withdraw_keeps_pin_when_carried_conversation_is_unknown() {
    let w = world();
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!(withdraw(&w, &write, None, false), Ok(false));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID).unwrap().account, "B");
}

#[test]
fn withdraw_checks_pin_when_another_window_was_opened() {
    let w = world();
    for after in [Some(ID), None] {
        let write = handoff(&w, ID, "B", "1:100");
        assert_eq!(withdraw(&w, &write, after, true), Ok(true), "after={after:?}");
        assert!(cp::load(&w.dir, "claude", &w.cwd, ID).is_none());
    }
}

/// item3b: C (rev 1) was the person's pin, the move wrote B (rev 2), then carried another conversation.
#[test]
fn withdraw_restores_the_entire_previous_pin() {
    let w = world();
    let c = save(&w, ID, "C", "1:50");
    assert_eq!(c.revision, 1);
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!((write.written_revision, write.previous.clone()), (2, Some(c.clone())));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID).unwrap().requests, vec!["1:50".to_string(), "1:100".to_string()]);
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(true));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID), Some(c), "same account, revision, requests and time as before the move");
    assert!(!cp::has_request(&w.dir, "claude", &w.cwd, "1:100"));
}

#[test]
fn withdraw_removes_its_pin_when_there_was_no_previous_pin() {
    let w = world();
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!(write.previous, None);
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(true));
    assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Absent);
}

/// item3: B was written, then another window pinned the conversation to C before the move settled.
#[test]
fn withdraw_preserves_a_later_pin_write() {
    let w = world();
    save(&w, ID, "A", "1:10");
    let write = handoff(&w, ID, "B", "1:100");
    let c = save(&w, ID, "C", "2:200");
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(false));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID), Some(c));
}

#[test]
fn withdraw_does_not_recreate_a_missing_pin() {
    let w = world();
    save(&w, ID, "C", "1:50");
    let write = handoff(&w, ID, "B", "1:100");
    assert!(cp::clear(&w.dir, "claude", &w.cwd, ID).unwrap());
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(false));
    assert_eq!(cp::lookup(&w.dir, "claude", &w.cwd, ID), Lookup::Absent);
}

#[test]
fn withdraw_preserves_a_replaced_file_with_the_same_revision() {
    let w = world();
    save(&w, ID, "C", "1:50");
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!(write.written_revision, 2);
    // deleted, then built up again to revision 2 by somebody else, a moment later
    assert!(cp::clear(&w.dir, "claude", &w.cwd, ID).unwrap());
    std::thread::sleep(std::time::Duration::from_millis(5));
    save(&w, ID, "D", "3:1");
    let replaced = save(&w, ID, "D", "3:2");
    assert_eq!(replaced.revision, write.written_revision);
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(false));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID), Some(replaced));
}

#[test]
fn withdraw_leaves_an_unreadable_pin_untouched() {
    let w = world();
    let write = handoff(&w, ID, "B", "1:100");
    std::fs::write(pin_file(&w), "{not json").unwrap();
    assert!(withdraw(&w, &write, Some(OTHER), false).is_err());
    assert_eq!(std::fs::read_to_string(pin_file(&w)).unwrap(), "{not json");
}

#[test]
fn handoff_save_leaves_an_unreadable_pin_untouched() {
    let w = world();
    save(&w, ID, "C", "1:50");
    std::fs::write(pin_file(&w), "{not json").unwrap();
    assert!(cp::save_for_handoff(&w.dir, "claude", &w.cwd, ID, "B", Some(&w.state), "1:100").is_err());
    assert_eq!(std::fs::read_to_string(pin_file(&w)).unwrap(), "{not json");
}

#[test]
fn handoff_save_returns_no_receipt_for_an_idempotent_retry() {
    let w = world();
    handoff(&w, ID, "B", "1:100");
    let before = std::fs::read(pin_file(&w)).unwrap();
    assert_eq!(cp::save_for_handoff(&w.dir, "claude", &w.cwd, ID, "B", Some(&w.state), "1:100"), Ok(None));
    assert_eq!(std::fs::read(pin_file(&w)).unwrap(), before);
}

#[test]
fn withdrawing_the_same_write_twice_changes_nothing_the_second_time() {
    let w = world();
    let c = save(&w, ID, "C", "1:50");
    let write = handoff(&w, ID, "B", "1:100");
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(true));
    assert_eq!(withdraw(&w, &write, Some(OTHER), false), Ok(false));
    assert_eq!(cp::load(&w.dir, "claude", &w.cwd, ID), Some(c));
    let none = handoff(&w, OTHER, "B", "1:100");
    assert_eq!(withdraw(&w, &none, Some(ID), false), Ok(true));
    assert_eq!(withdraw(&w, &none, Some(ID), false), Ok(false));
}
