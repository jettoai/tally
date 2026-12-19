//! Claude Code's "this session belongs to another account" dialog, read off a screen (B-5936).
//! Pure functions over the screen text, no I/O. The Swift side (TallyCLI/SessionOwnerDialog.swift) is
//! a thin shell over `tally_ffi`; the reading itself lives here.
//!
//! The unit is a Swift `Character` (a grapheme cluster), not a `char`: the Swift reader this replaced
//! counted and compared Characters, and a flag or a combining mark makes the two disagree.
//! tests/ownerparity/run.sh replays the old Swift against this crate over every screen the
//! supervisor suite reads.

mod lenient;
mod look;
mod proof;
mod swiftchar;

pub use lenient::stage;
pub use look::{wants_screen, Look};
pub use proof::{proof, Proof, Row, Skip};

/// Which of the two stages is on a screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    Ask,
    Confirm,
}
