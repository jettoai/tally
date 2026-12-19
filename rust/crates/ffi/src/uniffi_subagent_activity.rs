//! UniFFI surface of the subagent write scan behind TallyCLI/SessionQuiet.swift.
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::time::SystemTime;

/// The newest write after `since` under the transcript's `subagents/` tree, ignoring Claude Code's
/// `model-calls/` records (tally_core::subagent_activity). A panic reads as "no write".
#[uniffi::export]
pub fn subagent_activity_newest_write(transcript: String, since: SystemTime) -> Option<SystemTime> {
    catch_unwind(AssertUnwindSafe(|| {
        tally_core::subagent_activity::newest_subagent_write(std::path::Path::new(&transcript), since)
    }))
    .unwrap_or(None)
}
