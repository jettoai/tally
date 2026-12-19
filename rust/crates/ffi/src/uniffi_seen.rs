//! UniFFI surface of `session-send::seen`: the person looked at a window. (A `--wait` taking a turn is
//! `FfiSendCompletion::mark_consumed`, where the turn and its state already are.) False: nothing written.
use std::path::Path;
use tally_session_send::seen;

/// The person looked at this window: its `seen` mark moves to the turn count the ledger holds now.
#[uniffi::export]
pub fn seen_mark(state_dir: String, supervisor_pid: u32, supervisor_start: String) -> bool {
    matches!(seen::mark_seen(Path::new(&state_dir), supervisor_pid, &supervisor_start), Ok(Some(_)))
}
