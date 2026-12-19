use tally_session_send::machine_attach::{pick, Expected};
use tally_session_send::resolve::{Candidate, SupervisorKey};

const NODE: &str = "2a93fffa-b5ad-4e4c-97d2-b214a9f329fa";

fn row(address: &str, pid: u32, start: &str) -> Candidate {
    Candidate { address: Some(address.into()), supervisor_pid: Some(pid), supervisor_start: Some(start.into()), ..Default::default() }
}

/// The roster: t7 is supervisor 4242 started "Fri Dec 11 10:00:00 2026" (a start with spaces), t8 is another window.
fn rows() -> Vec<Candidate> {
    vec![row("t7", 4242, "Fri Dec 11 10:00:00 2026"), row("t8", 5000, "Fri Dec 11 10:05:00 2026")]
}

fn ask(node: &str, address: &str, pid: u32, start: &str) -> Result<SupervisorKey, (&'static str, i32)> {
    pick(NODE, &rows(), &Expected { node_id: node, address, supervisor_pid: pid, supervisor_start: start }).map_err(|r| (r.kind, r.exit_code))
}

#[test]
fn only_all_four_values_equal_names_the_window() {
    let start = "Fri Dec 11 10:00:00 2026";
    assert_eq!(ask(NODE, "t7", 4242, start), Ok(SupervisorKey { pid: 4242, start: start.into() }));
    // Another Mac: refused before the roster is looked at, whatever the rest says.
    assert_eq!(ask("00000000-0000-4000-8000-000000000000", "t7", 4242, start), Err(("node_mismatch", 5)));
    // The address is the same and the supervisor is another: the address was reused by a newer window.
    assert_eq!(ask(NODE, "t7", 4243, start), Err(("stale_target", 4)));
    // Same address and pid, the pid was reused by another process start.
    assert_eq!(ask(NODE, "t7", 4242, "Fri Dec 11 10:00:01 2026"), Err(("stale_target", 4)));
    // The supervisor is the listed one, now under another address.
    assert_eq!(ask(NODE, "t9", 4242, start), Err(("stale_target", 4)));
    // The address and the process of two different windows: neither row has both.
    assert_eq!(ask(NODE, "t8", 4242, start), Err(("stale_target", 4)));
    // Nothing answers to it at all.
    assert_eq!(ask(NODE, "t9", 9999, "x"), Err(("window_not_found", 3)));
    assert_eq!(pick(NODE, &[], &Expected { node_id: NODE, address: "t7", supervisor_pid: 4242, supervisor_start: start }).unwrap_err().kind, "window_not_found");
}

#[test]
fn the_message_starts_with_the_kind_the_caller_reports() {
    let r = pick(NODE, &rows(), &Expected { node_id: NODE, address: "t7", supervisor_pid: 1, supervisor_start: "s" }).unwrap_err();
    assert!(r.message.starts_with("stale_target: "), "{}", r.message);
}
