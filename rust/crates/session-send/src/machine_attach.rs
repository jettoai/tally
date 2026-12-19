//! `tally session machine attach`: another Mac comes back to one window of this one. The caller read
//! the window off `machine list`; this decides whether the roster still holds that very window. The
//! address alone never names it (addresses are reused), so the node id, the address, the supervisor pid
//! and the supervisor start must ALL match one row. What it hands back is the supervisor key the
//! existing attach path (`terminal_host_plan_attach`) takes, so the host guards stay where they are.

use crate::resolve::{Candidate, SupervisorKey};

/// What the caller read: the Mac and the window's generation.
pub struct Expected<'a> {
    pub node_id: &'a str,
    pub address: &'a str,
    pub supervisor_pid: u32,
    pub supervisor_start: &'a str,
}

/// Why no window is attached to. `message` starts with `kind`, like the host refusals of `tally attach`.
#[derive(Debug, PartialEq, Eq)]
pub struct Refusal {
    pub kind: &'static str,
    pub exit_code: i32,
    pub message: String,
}

fn refuse(kind: &'static str, exit_code: i32, why: &str) -> Refusal {
    Refusal { kind, exit_code, message: format!("{kind}: {why}") }
}

/// The window `want` names among `rows`, or why not. Exit codes: 3 not found (as `tally attach`), 4
/// stale (as a stale send), 5 another Mac.
pub fn pick(local_node: &str, rows: &[Candidate], want: &Expected) -> Result<SupervisorKey, Refusal> {
    if want.node_id != local_node {
        return Err(refuse("node_mismatch", 5, "this is not the Mac the window was listed on; nothing was opened"));
    }
    let same_address = |r: &&Candidate| r.address.as_deref() == Some(want.address);
    let same_process = |r: &&Candidate| r.supervisor_pid == Some(want.supervisor_pid) && r.supervisor_start.as_deref() == Some(want.supervisor_start);
    if rows.iter().any(|r| same_address(&r) && same_process(&r)) {
        return Ok(SupervisorKey { pid: want.supervisor_pid, start: want.supervisor_start.to_string() });
    }
    // Something answers to the address or to the process, just not both: the window was replaced.
    if rows.iter().any(|r| same_address(&r) || same_process(&r)) {
        return Err(refuse("stale_target", 4, &format!("{} is no longer the window that was listed; list the windows again", want.address)));
    }
    Err(refuse("window_not_found", 3, &format!("this Mac has no window {}", want.address)))
}
