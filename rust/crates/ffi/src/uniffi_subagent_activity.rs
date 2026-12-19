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

/// `subagent_activity_newest_write` split by what wrote it (`tally_core::subagent_activity::newest_writes_by_class`).
#[derive(uniffi::Record)]
pub struct FfiWritesByClass {
    /// Newest agent-work write after `since`.
    pub work: Option<SystemTime>,
    /// Newest write of any other kind after `since`, and its path relative to `subagents/`.
    pub other_at: Option<SystemTime>,
    pub other_path: Option<String>,
}

/// None when the scan panicked: a caller releasing a move on "no agent work was written" must read that as unknown.
#[uniffi::export]
pub fn subagent_activity_newest_writes_by_class(transcript: String, since: SystemTime) -> Option<FfiWritesByClass> {
    catch_unwind(AssertUnwindSafe(|| {
        let w = tally_core::subagent_activity::newest_writes_by_class(std::path::Path::new(&transcript), since)?;
        let (other_at, other_path) = match w.other {
            Some((at, path)) => (Some(at), Some(path.to_string_lossy().into_owned())),
            None => (None, None),
        };
        Some(FfiWritesByClass { work: w.work, other_at, other_path })
    }))
    .ok()
    .flatten()
}

/// The readings an empty census needs to release a pin move (`tally_core::subagent_activity::CensusOverride`).
#[derive(uniffi::Record)]
pub struct FfiCensusOverride {
    pub census_current: bool,
    pub live: u32,
    pub background: Option<u32>,
    pub census_updated_at: f64,
    pub boundary: f64,
    pub turn_ended: bool,
    pub tool_call_open: bool,
    pub newest_work_write_after_boundary: Option<f64>,
}

/// Whether every reading holds; a panic reads as no.
#[uniffi::export]
pub fn subagent_census_releases_move(facts: FfiCensusOverride) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        tally_core::subagent_activity::census_releases_move(&tally_core::subagent_activity::CensusOverride {
            census_current: facts.census_current,
            live: facts.live as usize,
            background: facts.background,
            census_updated_at: facts.census_updated_at,
            boundary: facts.boundary,
            turn_ended: facts.turn_ended,
            tool_call_open: facts.tool_call_open,
            newest_work_write_after_boundary: facts.newest_work_write_after_boundary,
        })
    }))
    .unwrap_or(false)
}
