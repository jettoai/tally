mod common;
use common::scratch;
use tally_session_send::registry::{publish, Reading};
use tally_session_send::request::{
    conversation_is_pinned, peer_is_pinned_child, pin, publish_exclusive, remove_if_same, verify, Pin, Stale,
};
use tally_session_send::Error;

const NOW: i64 = 1_000_000;
const LIFE: i64 = 900_000;

fn reading(child: Option<u32>, conversation: Option<&str>) -> Reading {
    Reading {
        supervisor_pid: 100,
        supervisor_start: "A".into(),
        provider: "claude".into(),
        checkout: Some("/work/repo".into()),
        phase: "idle".into(),
        child_pid: child,
        child_start: child.map(|c| format!("s{c}")),
        conversation_id: conversation.map(Into::into),
    }
}

/// A published window and the pin resolved against it.
fn pinned(child: u32, conversation: &str) -> (std::path::PathBuf, std::path::PathBuf, Pin) {
    let (state, counter) = (scratch("state"), scratch("counter"));
    publish(&state, &counter, &reading(Some(child), Some(conversation))).unwrap();
    let p = pin(&state, 100, "A", NOW, LIFE).unwrap();
    (state, counter, p)
}

#[test]
fn a_pin_carries_the_whole_binding_it_was_resolved_against() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let rec = publish(&state, &counter, &reading(Some(5), Some("c1"))).unwrap();
    let p = pin(&state, 100, "A", NOW, LIFE).unwrap();
    assert_eq!(p.address, "t1");
    assert_eq!((p.provider.as_str(), p.supervisor_pid, p.supervisor_start.as_str()), ("claude", 100, "A"));
    assert_eq!((p.child_pid, p.child_start.as_deref(), p.conversation_id.as_deref()), (Some(5), Some("s5"), Some("c1")));
    assert_eq!(p.binding_id, rec.binding_id);
    assert_eq!(p.deadline_ms, NOW + LIFE);
    assert_eq!(p.request_id.len(), 36);
    // Two pins are two requests.
    assert_ne!(p.request_id, pin(&state, 100, "A", NOW, LIFE).unwrap().request_id);
    // A pin round-trips through the request file as camelCase JSON.
    let json = serde_json::to_value(&p).unwrap();
    assert_eq!(json["bindingId"], rec.binding_id);
    assert_eq!(json["childStart"], "s5");
    assert_eq!(serde_json::from_value::<Pin>(json).unwrap(), p);
}

#[test]
fn an_unchanged_window_verifies_and_a_sidecar_without_the_exact_claim_gets_no_pin() {
    let (state, _counter, p) = pinned(5, "c1");
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s5")), Ok(()));
    // A supervisor from before pins wrote the sidecar without `exact`: it would never read a pin.
    let path = state.join("100.send-address-v1.json");
    let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    v.as_object_mut().unwrap().remove("exact");
    std::fs::write(&path, serde_json::to_vec(&v).unwrap()).unwrap();
    assert!(pin(&state, 100, "A", NOW, LIFE).is_none());
}

#[test]
fn a_clear_after_resolving_makes_the_pin_stale() {
    let (state, counter, p) = pinned(5, "c1");
    publish(&state, &counter, &reading(Some(5), Some("c2"))).unwrap();
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s5")), Err(Stale::Moved("conversation")));
}

#[test]
fn a_replaced_child_or_a_sleep_and_wake_makes_the_pin_stale_and_the_address_stays() {
    let (state, counter, p) = pinned(5, "c1");
    let asleep = publish(&state, &counter, &Reading { phase: "sleeping".into(), ..reading(None, None) }).unwrap();
    assert_eq!(asleep.address, p.address);
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), None), Err(Stale::Moved("child process")));
    publish(&state, &counter, &reading(Some(9), Some("c1"))).unwrap();
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s9")), Err(Stale::Moved("child process")));
}

#[test]
fn the_same_child_pid_republished_with_another_start_time_is_a_moved_child() {
    let (state, counter, p) = pinned(5, "c1");
    publish(&state, &counter, &Reading { child_start: Some("s5-later".into()), ..reading(Some(5), Some("c1")) }).unwrap();
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s5")), Err(Stale::Moved("child process")));
}

#[test]
fn a_reused_child_pid_is_not_the_pinned_child() {
    let (state, _counter, p) = pinned(5, "c1");
    // The sidecar still says pid 5 started at s5, but the kernel now says pid 5 started later.
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s77")), Err(Stale::ChildReplaced));
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), None), Err(Stale::ChildReplaced));
}

#[test]
fn a_reused_supervisor_pid_or_a_closed_window_is_gone() {
    let (state, counter, p) = pinned(5, "c1");
    // Same pid, another process: the sidecar is rewritten for it, under a new address.
    publish(&state, &counter, &Reading { supervisor_start: "B".into(), ..reading(Some(5), Some("c1")) }).unwrap();
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s5")), Err(Stale::WindowGone));
    std::fs::remove_file(state.join("100.send-address-v1.json")).unwrap();
    assert_eq!(verify(&state, &p, NOW + 1, Some("A"), Some("s5")), Err(Stale::WindowGone));
}

#[test]
fn a_supervisor_pid_that_now_belongs_to_another_process_is_gone_even_with_the_old_sidecar_in_place() {
    let (state, _counter, p) = pinned(5, "c1");
    // The sidecar still reads as pinned, but the kernel says that pid started at another time.
    assert_eq!(verify(&state, &p, NOW + 1, Some("B"), Some("s5")), Err(Stale::WindowGone));
    assert_eq!(verify(&state, &p, NOW + 1, None, Some("s5")), Err(Stale::WindowGone));
}

#[test]
fn a_pin_expires_at_its_deadline_and_not_a_millisecond_before() {
    let (state, _counter, p) = pinned(5, "c1");
    // `now >= deadline` is expired: one tick before it still verifies.
    assert_eq!(verify(&state, &p, NOW + LIFE - 1, Some("A"), Some("s5")), Ok(()));
    assert_eq!(verify(&state, &p, NOW + LIFE, Some("A"), Some("s5")), Err(Stale::Expired));
}

#[test]
fn a_socket_peer_must_be_the_pinned_child_by_pid_and_start() {
    let (_state, _counter, p) = pinned(5, "c1");
    assert!(peer_is_pinned_child(&p, 5, "s5"));
    assert!(!peer_is_pinned_child(&p, 5, "s6"));
    assert!(!peer_is_pinned_child(&p, 6, "s5"));
}

fn request_json(epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"x\"}}").into_bytes()
}

#[test]
fn two_senders_racing_for_one_slot_leave_exactly_one_winner() {
    let dir = scratch("slot");
    let results: Vec<Result<(), Error>> = (0..8)
        .map(|i| {
            let dir = dir.clone();
            std::thread::spawn(move || publish_exclusive(&dir, "100.exact-v1", &request_json(NOW + i), NOW, LIFE))
        })
        .collect::<Vec<_>>()
        .into_iter()
        .map(|h| h.join().unwrap())
        .collect();
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    assert_eq!(results.iter().filter(|r| matches!(r, Err(Error::Busy))).count(), 7);
}

#[test]
fn the_losing_sender_does_not_touch_the_winners_request() {
    let dir = scratch("slot");
    publish_exclusive(&dir, "100.exact-v1", &request_json(NOW), NOW, LIFE).unwrap();
    let before = std::fs::read(dir.join("100.exact-v1")).unwrap();
    assert_eq!(publish_exclusive(&dir, "100.exact-v1", &request_json(NOW + 5), NOW + 5, LIFE), Err(Error::Busy));
    assert_eq!(std::fs::read(dir.join("100.exact-v1")).unwrap(), before);
}

#[test]
fn an_expired_or_unreadable_request_is_a_husk_and_is_replaced() {
    let dir = scratch("slot");
    publish_exclusive(&dir, "100.exact-v1", &request_json(NOW), NOW, LIFE).unwrap();
    // Exactly at the limit it is still live; one millisecond past it is a husk.
    assert_eq!(publish_exclusive(&dir, "100.exact-v1", &request_json(NOW + LIFE), NOW + LIFE, LIFE), Err(Error::Busy));
    publish_exclusive(&dir, "100.exact-v1", &request_json(NOW + LIFE + 1), NOW + LIFE + 1, LIFE).unwrap();
    std::fs::write(dir.join("100.exact-v1"), "{").unwrap();
    publish_exclusive(&dir, "100.exact-v1", &request_json(NOW), NOW, LIFE).unwrap();
}

#[cfg(unix)]
#[test]
fn a_published_request_is_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch("slot");
    publish_exclusive(&dir, "100.exact-v1", &request_json(NOW), NOW, LIFE).unwrap();
    assert_eq!(std::fs::metadata(dir.join("100.exact-v1")).unwrap().permissions().mode() & 0o777, 0o600);
}

#[test]
fn two_windows_in_one_checkout_are_pinned_apart_and_one_moving_does_not_stale_the_other() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let other = |pid: u32, start: &str, child: u32| Reading {
        supervisor_pid: pid,
        supervisor_start: start.into(),
        child_pid: Some(child),
        child_start: Some(format!("s{child}")),
        conversation_id: Some(format!("conv{pid}")),
        ..reading(None, None)
    };
    publish(&state, &counter, &other(100, "A", 5)).unwrap();
    publish(&state, &counter, &other(200, "B", 6)).unwrap();
    let first = pin(&state, 100, "A", NOW, LIFE).unwrap();
    let second = pin(&state, 200, "B", NOW, LIFE).unwrap();
    assert_eq!((first.address.as_str(), second.address.as_str()), ("t1", "t2"));
    // The second window clears its conversation: only its own pin goes stale.
    publish(&state, &counter, &Reading { conversation_id: Some("fresh".into()), ..other(200, "B", 6) }).unwrap();
    assert_eq!(verify(&state, &first, NOW + 1, Some("A"), Some("s5")), Ok(()));
    assert_eq!(verify(&state, &second, NOW + 1, Some("B"), Some("s6")), Err(Stale::Moved("conversation")));
}

#[test]
fn removing_a_request_deletes_only_the_slot_and_content_that_was_read() {
    let dir = scratch("slot");
    let (exact, plain) = (request_json(NOW + 1), request_json(NOW));
    publish_exclusive(&dir, "100.exact-v1", &exact, NOW, LIFE).unwrap();
    std::fs::write(dir.join("100"), &plain).unwrap();
    // The plain request was read; an exact one landed in the other slot meanwhile.
    assert!(remove_if_same(&dir, "100", &plain));
    assert_eq!(std::fs::read(dir.join("100.exact-v1")).unwrap(), exact);
    assert!(!dir.join("100").exists());
    assert!(!remove_if_same(&dir, "100", &plain), "a second removal finds nothing");
    // A different request in the same slot (another requestId) is left exactly as it is.
    let other = br#"{"epoch":1000001,"pin":{"requestId":"b"}}"#;
    std::fs::write(dir.join("100"), other).unwrap();
    assert!(!remove_if_same(&dir, "100", br#"{"epoch":1000001,"pin":{"requestId":"a"}}"#));
    assert_eq!(std::fs::read(dir.join("100")).unwrap(), other);
    // Key order is not content.
    assert!(remove_if_same(&dir, "100", br#"{"pin":{"requestId":"b"},"epoch":1000001}"#));
}

#[test]
fn a_native_frame_may_name_only_the_conversation_the_pin_recorded() {
    let (_state, _counter, p) = pinned(5, "c1");
    assert!(conversation_is_pinned(&p, "c1"));
    assert!(!conversation_is_pinned(&p, "c2"));
    let (state, counter) = (scratch("state"), scratch("counter"));
    publish(&state, &counter, &reading(Some(5), None)).unwrap();
    let none = pin(&state, 100, "A", NOW, LIFE).unwrap();
    assert!(!conversation_is_pinned(&none, "c1"));
}
