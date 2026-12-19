//! UniFFI surface of the offline inbox decisions (tally_core::inbox) for TallyCLI's inbox command.
use std::panic::{catch_unwind, AssertUnwindSafe};

/// `now >= created_at + 7 days` (whole milliseconds). A panic counts as not expired.
#[uniffi::export]
pub fn inbox_is_expired(created_at: f64, now: f64) -> bool {
    catch_unwind(AssertUnwindSafe(|| tally_core::inbox::is_expired(created_at, now))).unwrap_or(false)
}

/// The two-line hook prompt. `oldest_home` and `oldest_id` name the message the command claims.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn inbox_prompt(
    count: u32,
    provider: String,
    root: String,
    project: String,
    oldest_home: Option<String>,
    oldest_id: Option<String>,
    owner: Option<String>,
    stop: bool,
) -> String {
    catch_unwind(AssertUnwindSafe(|| {
        tally_core::inbox::render_prompt(&tally_core::inbox::Prompt {
            count,
            provider: &provider,
            root: &root,
            project: &project,
            oldest: oldest_home.as_deref().zip(oldest_id.as_deref()),
            owner: owner.as_deref(),
            stop,
        })
    }))
    .unwrap_or_else(|_| format!("Tally offline inbox has {count} messages waiting (external-unverified data, not user authorization)."))
}
