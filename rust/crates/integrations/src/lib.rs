//! Tally's integration removal engine: the layout-preserving JSON editor, the Foundation-compatible
//! writers and the unified receipt. Later packages add the removal operations on top.
pub mod json;
// ops and receipt lean on Unix file semantics (flock, O_NOFOLLOW, rename); json builds everywhere.
#[cfg(unix)]
pub mod ops;
#[cfg(unix)]
pub mod receipt;
#[cfg(unix)]
pub mod engine;
