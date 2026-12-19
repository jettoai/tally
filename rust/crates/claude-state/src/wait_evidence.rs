//! What the supervisor wrote down about one pinned `--wait` request (TallyCLI SessionWaitEvidence),
//! as both turn judges read it. A request has no evidence unless its receipt carries this.
//!
//! The only attribution rule: the ONE prompt of that text must be written within a short window after
//! the supervisor's Return write. A prompt written before the Return was somebody else's; one written
//! long after it was not what this Return opened.
//!
//! NAMED BLIND SPOTS (the same four the CLI help names): a Claude main turn that has not reached the
//! transcript yet; an unrecognised interleave on the shared Claude TTY; a same-conversation submission
//! that bypasses the supervisor (another terminal or IDE typing the same text); a competing prompt
//! written in the same millisecond as the Return and landing after the last read.

use crate::parse_timestamp;
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WaitEvidence {
    /// Which release row let the line through; the caller has already checked it fits the provider.
    pub released_by: String,
    /// Wall clock of the successful Return write, in milliseconds since the unix epoch.
    pub return_at_ms: i64,
    /// Codex: the `turn_id` of the native UserMessage the relay saw after the Return. None on Claude.
    pub turn_id: Option<String>,
}

/// The records carry millisecond stamps, so a prompt may read one millisecond earlier than the Return.
pub const RETURN_SLACK_MS: i64 = 1;
/// A conservative first value: how long after the Return the prompt may be stamped. Unmeasured.
pub const ATTRIBUTION_WINDOW_MS: i64 = 3000;

pub(crate) fn timestamp_ms(v: &Value) -> Option<i64> {
    v["timestamp"].as_str().and_then(parse_timestamp).map(|s| (s * 1000.0).round() as i64)
}

/// Why a prompt stamped `at_ms` cannot be the one this Return opened, or None when it can.
pub(crate) fn time_refusal(at_ms: Option<i64>, ev: &WaitEvidence) -> Option<&'static str> {
    match at_ms {
        None => Some("prompt_time_missing"),
        Some(at) if at < ev.return_at_ms - RETURN_SLACK_MS => Some("prompt_before_return"),
        Some(at) if at > ev.return_at_ms + ATTRIBUTION_WINDOW_MS => Some("prompt_after_window"),
        Some(_) => None,
    }
}
