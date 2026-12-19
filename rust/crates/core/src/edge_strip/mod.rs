//! The edge strip's decisions (the narrow always-on window along a screen edge with one ring per
//! provider): what a ring says, which rows a hover card keeps, where the card sits, and how hovering
//! moves between cards. Swift reads stores, draws and times; every rule here is Rust's, so no
//! surface re-derives them (rust/crates/ffi/src/uniffi_edgestrip.rs is the Swift surface).

pub mod fold;
pub mod hover;
pub mod layout;
pub mod placement;
pub mod quota;

/// A row or ring colour class. Always keyed on what is LEFT, whatever the display mode shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Normal,
    Warning,
    Critical,
}

/// Under 20 left is critical, under 50 warning (the same thresholds as `MetricSeverity`).
pub fn level_of(left: f64) -> Level {
    if left < 20.0 {
        Level::Critical
    } else if left < 50.0 {
        Level::Warning
    } else {
        Level::Normal
    }
}

/// The figure a ring or row shows: what is left, or what is used when the display mode says so.
pub fn displayed(left: f64, show_used: bool) -> u8 {
    let v = if show_used { 100.0 - left } else { left };
    v.round().clamp(0.0, 100.0) as u8
}
