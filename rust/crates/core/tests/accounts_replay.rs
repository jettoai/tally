//! Replays of three failure samples from the account-row plan (docs: 帳號暱稱與登入失效列, section 5),
//! driven through the public rules the Swift store calls: logging out (row 1), Retry pressed on one
//! account while another polls and answers arrive out of order (row 6), and removing the last
//! account (row 12). Each script states what the screen must say at each step.
use tally_core::accounts::ledger::{Ledger, Retry};
use tally_core::accounts::rows::{
    publish_memory, resolve_row_phase, snapshot_may_publish, transitions, Listed, Presence, RowFacts,
    RowPhase,
};

fn listed(id: &str, signed_out: bool) -> Listed {
    Listed { id: id.into(), signed_out }
}

/// Row 1: A signs out (its Keychain item is gone, the home is still there) while B's read is still
/// out. The same update that adopts the discovery must turn A into a signed-out row, with no
/// fold, and A's late answer must not bring a healthy row back.
#[test]
fn row_1_a_logout_shows_as_signed_out_in_the_same_update_and_a_late_answer_cannot_undo_it() {
    let mut ledger = Ledger::default();
    // A round starts: it remembers what each account's generation was, then asks A and B.
    let round_started_under = ledger.snapshot();
    let before = [listed("claude:.claude2", false), listed("claude:.claude3", false)];
    // The watcher adopts a discovery in which A is dormant.
    let after = [listed("claude:.claude2", true), listed("claude:.claude3", false)];
    let t = transitions(&before, &after);
    assert_eq!(t.signed_out, ["claude:.claude2"]);
    for id in &t.signed_out {
        ledger.invalidate(id);
    }
    let phase = resolve_row_phase(RowFacts {
        removed: false,
        disabled: false,
        home: Presence::Present,
        credential: Presence::Absent,
        reading: false,
    });
    assert_eq!(phase, RowPhase::SignedOut);
    assert!(!phase.uses_failure_fold(), "shown at once, not after two quiet rounds");
    // A's answer, asked for before the logout, comes home: dropped. B's is kept.
    let started = |id: &str| round_started_under.get(id).copied().unwrap_or(0);
    assert!(!ledger.accepts("claude:.claude2", started("claude:.claude2")));
    assert!(ledger.accepts("claude:.claude3", started("claude:.claude3")));
}

/// Row 6: B is polling; Retry is pressed twice on A; A's old round answer and the retry's answer
/// come home out of order.
#[test]
fn row_6_retry_reads_only_this_account_coalesces_and_keeps_only_the_newest_answer() {
    let mut ledger = Ledger::default();
    let round_started_under = ledger.current("a");
    let b_started_under = ledger.current("b");
    let Retry::Start(retry_gen) = ledger.retry("a") else { panic!("first press starts a read") };
    assert!(ledger.is_reading("a"), "the row reads at once");
    assert_eq!(ledger.retry("a"), Retry::Coalesced, "a second press adds no read");
    assert!(!ledger.is_reading("b"));
    // Out of order: the retry's answer first, then the round's old one.
    assert!(ledger.finish("a", retry_gen), "the newest answer is taken");
    assert!(!ledger.accepts("a", round_started_under), "the older one has no effect");
    assert!(!ledger.finish("a", round_started_under));
    assert!(!ledger.is_reading("a"));
    assert!(ledger.accepts("b", b_started_under), "B is untouched");
}

/// Row 12: the only account is removed. The row goes, the generation moves, and the snapshot is
/// rewritten as an empty list rather than left naming a home that is in the Trash.
#[test]
fn row_12_removing_the_last_account_publishes_an_empty_snapshot() {
    let mut had_accounts = false;
    // Launch: nothing published yet, an empty list is "not looked yet" and must not wipe the file.
    assert!(!snapshot_may_publish(false, false, had_accounts));
    // First round publishes one account.
    had_accounts = publish_memory(had_accounts, 1);
    assert!(snapshot_may_publish(false, false, had_accounts));
    // The user removes it: discovery lists nothing, and the next publish is the empty list.
    let t = transitions(&[listed("codex:.codex", false)], &[]);
    assert_eq!(t.gone, ["codex:.codex"]);
    had_accounts = publish_memory(had_accounts, 0);
    assert!(snapshot_may_publish(false, false, had_accounts), "empty list after a removal is an answer");
    // A shipped-build-only rule: an unshipped build or a demo never publishes.
    assert!(!snapshot_may_publish(true, false, had_accounts));
    assert!(!snapshot_may_publish(false, true, had_accounts));
}

/// Row 7 (login renewal): the notification is refused, the Terminal window is closed and nothing
/// changes for 300 seconds, while B reads in the background and A's own read from before the
/// renewal is still out. A keeps "Unconfirmed" through all of it; only a read of A that STARTS after
/// the result was filed and comes back with numbers clears it, and B's success never does.
#[test]
fn row_7_a_renewal_nobody_confirmed_stays_on_the_row_until_the_same_account_reads_again() {
    use tally_core::accounts::renewal::{apply, availability, RenewalEvent::*, RenewalFacts, RenewalResult, RenewalState};
    let facts = RenewalFacts { demo: false, can_start: true, settling: false };
    let mut stamps = 0u64; // the host's read-order counter: every read start and every result takes one
    let mut take = || { stamps += 1; stamps };
    let old_a_read = take(); // A's read from before the renewal, still out
    let mut a = RenewalState::default();
    a = apply(a, Accepted { attempt: 1 });
    a = apply(a, Failed { attempt: 1, result: RenewalResult::Unconfirmed, stamp: take() });
    assert_eq!(a.result, Some(RenewalResult::Unconfirmed));
    assert_eq!(availability(a, facts, 0), Ok(()), "a failure leaves Retry available at once");
    a = apply(a, ReadSucceeded { stamp: old_a_read });
    assert_eq!(a.result, Some(RenewalResult::Unconfirmed), "A's read from before the renewal is not proof");
    // Retry pressed: it is a new attempt, and a new read starting after the result.
    let retry_read = take();
    a = apply(a, Accepted { attempt: 2 });
    assert_eq!(a.result, Some(RenewalResult::Unconfirmed), "pressing Retry clears nothing");
    a = apply(a, Failed { attempt: 2, result: RenewalResult::Rejected, stamp: take() });
    a = apply(a, ReadSucceeded { stamp: retry_read });
    assert_eq!(a.result, Some(RenewalResult::Rejected), "that read started before this result was filed");
    a = apply(a, ReadSucceeded { stamp: take() });
    assert_eq!(a.result, None);
}

/// Row 8: the account was never signed out, so nothing moves its ledger generation. A background
/// ROUND that started before the failed renewal comes home with good numbers: the row keeps the
/// result. The next round, which started after it, comes home the same way: the row clears. The
/// generation is the same for both rounds, so only the read-order stamp can tell them apart.
#[test]
fn row_8_a_background_round_that_started_after_the_failure_clears_it_and_the_earlier_one_does_not() {
    use tally_core::accounts::renewal::{apply, RenewalEvent::*, RenewalResult, RenewalState};
    let ledger = Ledger::default();
    let mut stamps = 0u64;
    let mut take = || { stamps += 1; stamps };
    let round_before = (take(), ledger.snapshot().get("a").copied().unwrap_or(0));
    let mut a = apply(RenewalState::default(), Accepted { attempt: 1 });
    a = apply(a, Failed { attempt: 1, result: RenewalResult::Rejected, stamp: take() });
    let round_after = (take(), ledger.snapshot().get("a").copied().unwrap_or(0));
    assert_eq!(round_before.1, round_after.1, "no sign-out: both rounds ran under one generation");
    a = apply(a, ReadSucceeded { stamp: round_before.0 });
    assert_eq!(a.result, Some(RenewalResult::Rejected), "the round already out when it failed proves nothing");
    a = apply(a, ReadSucceeded { stamp: round_after.0 });
    assert_eq!(a.result, None, "the round that began after it does");
}
