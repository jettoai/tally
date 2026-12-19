//! The per-file entry points of the Harness tools removal, for the engine: the same file undoing as
//! `remove`, but only the files the caller names, one result each, and the old receipt retired
//! last, once every file in it has a settled result. `remove` stays the one-shot form the parity
//! oracle pins.
use super::{encode, receipt, retire, shared_skills, undo_file, Error, Receipt, Undo};
use crate::ops::harness_io::{data, replace, Lock};
use crate::ops::owned_files::{path_settled, Outcome};
use std::collections::HashSet;

/// The old tools receipt of `root`, validated, held under the Harness lock the caller took.
pub struct Tools<'a> {
    _lock: &'a Lock,
    root: String,
    receipt: Receipt,
    shared: HashSet<String>,
}

impl<'a> Tools<'a> {
    /// None when there is no receipt. Reads and validates only; nothing is written.
    pub fn open(lock: &'a Lock, root: &str) -> Result<Option<Tools<'a>>, Error> {
        let Some(mut receipt) = receipt(root)? else { return Ok(None) };
        receipt.phase = "removing".into();
        let shared = shared_skills(root);
        Ok(Some(Tools { _lock: lock, root: root.to_string(), receipt, shared }))
    }

    /// The files the receipt lists, in its order.
    pub fn paths(&self) -> Vec<&str> {
        self.receipt.files.iter().map(|f| f.path.as_str()).collect()
    }

    /// Marks the receipt `removing` on disk, as `remove` does before it touches a file.
    pub fn begin(&self) -> Result<(), Error> {
        let path = format!("{}/tools/manifest.json", self.receipt.configuration.state_root);
        replace(&path, data(&path)?.as_deref(), Some(&encode(&self.receipt)?))?;
        Ok(())
    }

    /// One file of the receipt and nothing else. A path the receipt does not list is refused. A
    /// config file already back at its before-state, or no longer registering our hooks, is
    /// `Absent` and is not written (a later edit of the user's survives a resume); a skill another
    /// installation owns is `KeptForeign`.
    pub fn remove_path(&self, path: &str) -> Outcome<Error> {
        let Some(file) = self.receipt.files.iter().find(|f| f.path == path) else {
            return Outcome::Failed(Error::InvalidToolsReceipt);
        };
        match undo_file(file, &self.receipt, &self.shared, true) {
            Ok(Undo::Removed) => Outcome::Removed,
            Ok(Undo::Absent) => Outcome::Absent,
            Ok(Undo::Shared) => Outcome::KeptForeign,
            Err(e) => Outcome::Failed(e),
        }
    }

    /// Archives the receipt as `removed-<batch>.json` and drops the live one, but only when every
    /// file in it has a result and none failed; a partial scope keeps it. True when it is retired.
    /// Run again with the same `batch` after an interruption, it finds its own archive and finishes.
    pub fn finish(&self, batch: &str, results: &[(&str, &Outcome<Error>)]) -> Result<bool, Error> {
        if batch.is_empty() || batch.len() > 64 || !batch.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
            return Err(Error::BadBatchId);
        }
        if !self.receipt.files.iter().all(|f| path_settled(results, &f.path)) {
            return Ok(false);
        }
        let live = format!("{}/tools/manifest.json", self.receipt.configuration.state_root);
        retire(&self.root, &live, &self.receipt, batch)?;
        Ok(true)
    }
}
