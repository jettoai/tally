//! UniFFI surface for the ownership-dialog screen reader (tally_owner_dialog). Plain enums, no
//! `throws`: a screen that is not the dialog is a normal answer. The reason words stay in Swift
//! (`OwnerCopySkip`); only the case crosses, and the Swift mapping has no `default`.
use std::panic::{catch_unwind, AssertUnwindSafe};

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiOwnerStage {
    Ask,
    Confirm,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiOwnerRow {
    Exit,
    Login,
    Copy,
    Confirm,
    Back,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct FfiOwnerProof {
    pub stage: FfiOwnerStage,
    pub rows: Vec<FfiOwnerRow>,
    pub cursor: FfiOwnerRow,
}

/// What the proof reader answered: a proof, or the reason it stopped.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum FfiOwnerReading {
    Proved { proof: FfiOwnerProof },
    Skipped { reason: FfiOwnerSkip },
}

/// Why a read stopped (the proof reader). `Unreadable` is only ever a panic caught at this boundary.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiOwnerSkip {
    NotDialog,
    Target,
    Source,
    NoCopy,
    Shape,
    Cursor,
    Unreadable,
}

fn stage_of(s: tally_owner_dialog::Stage) -> FfiOwnerStage {
    match s {
        tally_owner_dialog::Stage::Ask => FfiOwnerStage::Ask,
        tally_owner_dialog::Stage::Confirm => FfiOwnerStage::Confirm,
    }
}

fn row_of(r: tally_owner_dialog::Row) -> FfiOwnerRow {
    use tally_owner_dialog::Row;
    match r {
        Row::Exit => FfiOwnerRow::Exit,
        Row::Login => FfiOwnerRow::Login,
        Row::Copy => FfiOwnerRow::Copy,
        Row::Confirm => FfiOwnerRow::Confirm,
        Row::Back => FfiOwnerRow::Back,
    }
}

/// Which stage of the dialog is on `text`, or nil. A panic reads as the ask stage: the screen gates
/// then hold the write, the side to err on.
#[uniffi::export]
pub fn owner_dialog_read_stage(text: String) -> Option<FfiOwnerStage> {
    catch_unwind(AssertUnwindSafe(|| tally_owner_dialog::stage(&text)))
        .unwrap_or(Some(tally_owner_dialog::Stage::Ask))
        .map(stage_of)
}

/// Whether `text` is, word for word, the dialog the move to `to` (from `from` when known) should be
/// looking at, and where its cursor is. A panic is `Unreadable`: nothing is pressed.
#[uniffi::export]
pub fn owner_dialog_read_proof(text: String, to: String, from: Option<String>) -> FfiOwnerReading {
    use tally_owner_dialog::Skip;
    let read = catch_unwind(AssertUnwindSafe(|| tally_owner_dialog::proof(&text, &to, from.as_deref())));
    match read {
        Ok(Ok(p)) => FfiOwnerReading::Proved {
            proof: FfiOwnerProof { stage: stage_of(p.stage), rows: p.rows.into_iter().map(row_of).collect(), cursor: row_of(p.cursor) },
        },
        Ok(Err(skip)) => FfiOwnerReading::Skipped {
            reason: match skip {
                Skip::NotDialog => FfiOwnerSkip::NotDialog,
                Skip::Target => FfiOwnerSkip::Target,
                Skip::Source => FfiOwnerSkip::Source,
                Skip::NoCopy => FfiOwnerSkip::NoCopy,
                Skip::Shape => FfiOwnerSkip::Shape,
                Skip::Cursor => FfiOwnerSkip::Cursor,
            },
        },
        Err(_) => FfiOwnerReading::Skipped { reason: FfiOwnerSkip::Unreadable },
    }
}

/// Whether this tick reads the screen for the dialog (`tally_owner_dialog::wants_screen`). Plain
/// facts in, one answer out; a panic reads as no read.
#[uniffi::export]
pub fn owner_dialog_wants_screen(
    has_move: bool, seen: bool, alarmed: bool, waiting: bool, pane: bool, composer_proven: bool, since_launch: f64,
) -> bool {
    let look = tally_owner_dialog::Look { has_move, seen, alarmed, waiting, pane, composer_proven, since_launch };
    catch_unwind(AssertUnwindSafe(|| tally_owner_dialog::wants_screen(&look))).unwrap_or(false)
}
