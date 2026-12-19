//! Screen-based state detection for coding agents that publish no native state, driven by the
//! vendored herdr v0.9.5 manifests. Pure functions only: the caller supplies a provider id, a
//! screen sample that passed `screen.rs` validation, the current window generation and a
//! monotonic `now`. Claude and Codex report state natively and are never detected here.

pub mod manifest;
pub mod regions;
pub mod screen;

use std::time::Instant;

pub use manifest::Manifest;
pub use regions::Region;
pub use screen::{
    begin_sample, finish_sample, ActiveBuffer, Attempt, CapturedScreen, Rejection, SampleBudget,
    SampleOutcome, ScreenSample, WindowGeneration,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Working,
    Blocked,
    Idle,
    Unknown,
}

/// `rule_id` and `manifest_version` are `None` when no manifest applies; with a manifest but no
/// usable evidence only `manifest_version` is set. `idle` appears only from an explicit rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Verdict {
    pub state: State,
    pub rule_id: Option<String>,
    pub manifest_version: Option<String>,
}

impl Verdict {
    fn unknown() -> Self {
        Self {
            state: State::Unknown,
            rule_id: None,
            manifest_version: None,
        }
    }
}

pub struct SampleInput<'a> {
    /// The newest accepted sample, if any.
    pub sample: Option<&'a ScreenSample<'a>>,
    pub generation: WindowGeneration,
    pub now: Instant,
}

/// `provider_id` must be herdr's canonical id (the caller canonicalizes aliases).
pub fn detect(provider_id: &str, input: SampleInput<'_>) -> Verdict {
    if matches!(provider_id, "claude" | "codex") {
        return Verdict::unknown();
    }
    let Some(manifest) = manifest::bundled(provider_id) else {
        return Verdict::unknown();
    };
    match input.sample {
        Some(s) if s.is_fresh(input.generation, input.now) => {
            manifest.evaluate(s.text, s.osc_title, s.osc_progress)
        }
        _ => manifest.verdict(State::Unknown, None),
    }
}
