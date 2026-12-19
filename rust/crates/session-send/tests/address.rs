mod common;
use common::scratch;
use std::collections::HashSet;
use tally_session_send::address::{allocate, format, parse};
use tally_session_send::registry::{publish, read, Reading};
use tally_session_send::Error;

#[test]
fn format_and_parse_agree_on_hand_computed_values() {
    // Hand-computed base36: 7 -> 7, 35 -> z, 36 -> 10, 1295 -> zz, 1296 -> 100.
    for (n, text) in [(1u64, "t1"), (7, "t7"), (35, "tz"), (36, "t10"), (1295, "tzz"), (1296, "t100")] {
        assert_eq!(format(n), text);
        assert_eq!(parse(text), Some(n));
    }
}

#[test]
fn parse_refuses_everything_format_does_not_make() {
    let overflow = format!("t{}", "z".repeat(14));
    for bad in ["", "t", "t0", "t01", "T7", "tZ", "7", "t-1", "t 7", "t7 ", "t7_", "t\u{ff17}", overflow.as_str()] {
        assert_eq!(parse(bad), None, "{bad:?}");
    }
}

#[test]
fn allocation_counts_up_and_survives_restarts() {
    let dir = scratch("alloc");
    assert_eq!(allocate(&dir).unwrap(), "t1");
    assert_eq!(allocate(&dir).unwrap(), "t2");
    assert_eq!(std::fs::read_to_string(dir.join("counter")).unwrap().trim(), "2");
}

#[test]
fn parallel_allocation_never_repeats() {
    let dir = scratch("parallel");
    let handles: Vec<_> = (0..16)
        .map(|_| {
            let d = dir.clone();
            std::thread::spawn(move || (0..10).map(|_| allocate(&d).unwrap()).collect::<Vec<_>>())
        })
        .collect();
    let all: Vec<String> = handles.into_iter().flat_map(|h| h.join().unwrap()).collect();
    assert_eq!(all.len(), 160);
    assert_eq!(all.iter().collect::<HashSet<_>>().len(), 160);
}

#[test]
fn a_damaged_counter_hands_out_nothing() {
    let dir = scratch("corrupt");
    std::fs::write(dir.join("counter"), "not a number").unwrap();
    assert_eq!(allocate(&dir), Err(Error::CorruptCounter));
    std::fs::write(dir.join("counter"), format!("{}", u64::MAX)).unwrap();
    assert_eq!(allocate(&dir), Err(Error::Exhausted));
}

fn reading(pid: u32, start: &str, provider: &str, child: Option<u32>) -> Reading {
    Reading {
        supervisor_pid: pid,
        supervisor_start: start.into(),
        provider: provider.into(),
        checkout: Some("/work/repo".into()),
        phase: "idle".into(),
        child_pid: child,
        child_start: child.map(|c| format!("s{c}")),
        conversation_id: None,
    }
}

#[test]
fn one_supervisor_keeps_its_address_through_everything_but_a_new_process() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let first = publish(&state, &counter, &reading(100, "A", "claude", Some(5))).unwrap();
    assert_eq!(first.address, "t1");

    // Same tick again: nothing changes, the file is not rewritten.
    let path = state.join("100.send-address-v1.json");
    let before = std::fs::metadata(&path).unwrap().modified().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    assert_eq!(publish(&state, &counter, &reading(100, "A", "claude", Some(5))).unwrap(), first);
    assert_eq!(std::fs::metadata(&path).unwrap().modified().unwrap(), before);

    // An account handoff or Enter after sleep gives the window a new child: same address, new binding.
    let asleep = publish(&state, &counter, &Reading { phase: "sleeping".into(), ..reading(100, "A", "claude", None) }).unwrap();
    let woken = publish(&state, &counter, &reading(100, "A", "claude", Some(9))).unwrap();
    assert_eq!((asleep.address.as_str(), woken.address.as_str()), ("t1", "t1"));
    assert_ne!(asleep.binding_id, first.binding_id);
    assert_ne!(woken.binding_id, asleep.binding_id);

    // The same pid with another kernel start is another process: a new address, never the old one.
    let reused = publish(&state, &counter, &reading(100, "B", "claude", Some(5))).unwrap();
    assert_eq!(reused.address, "t2");
    assert!(read(&state, 100, "A").is_none());
}

#[test]
fn both_providers_draw_from_one_counter() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let a = publish(&state, &counter, &reading(1, "x", "claude", Some(2))).unwrap();
    let b = publish(&state, &counter, &reading(3, "y", "codex", Some(4))).unwrap();
    assert_eq!((a.address.as_str(), b.address.as_str()), ("t1", "t2"));
}

#[cfg(unix)]
#[test]
fn the_sidecar_and_the_counter_are_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let (state, counter) = (scratch("state"), scratch("counter"));
    publish(&state, &counter, &reading(1, "x", "claude", Some(2))).unwrap();
    for file in [state.join("1.send-address-v1.json"), counter.join("counter"), counter.join("counter.lock")] {
        assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600, "{file:?}");
    }
}

#[test]
fn a_live_address_is_never_allocated_twice() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    publish(&state, &counter, &reading(1, "x", "claude", Some(2))).unwrap();
    std::fs::remove_file(counter.join("counter")).unwrap();
    assert_eq!(
        publish(&state, &counter, &reading(3, "y", "claude", Some(4))).unwrap_err(),
        Error::Duplicate("t1".into())
    );
}

#[test]
fn an_unreadable_or_foreign_sidecar_reads_as_absent() {
    let state = scratch("state");
    std::fs::write(state.join("7.send-address-v1.json"), "{").unwrap();
    assert!(read(&state, 7, "x").is_none());
    std::fs::write(state.join("8.send-address-v1.json"), r#"{"version":2}"#).unwrap();
    assert!(read(&state, 8, "x").is_none());
}
