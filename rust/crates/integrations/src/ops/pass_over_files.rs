//! `IntegrationsStore.removalPass` and the `remove…(from: files)` passes built on it
//! (`removeAgentHooks(from:)`, `removeArtifactHook(from:)`, `removeKnockHooks(from:)`,
//! `removeNotificationHook(from:)`, `removeCompletionFiles`): every path is attempted whatever any
//! other did, then the receipt is decided by `owes`, the question the row's detection asks of that
//! path. What went leaves, what is still owed stays, whether the remover threw or quietly did
//! nothing; a path kept with no failure gets the generic "incomplete" one.
use std::path::{Path, PathBuf};

#[derive(Debug, PartialEq, Eq)]
pub struct Pass<E> {
    /// The paths still owed; None when the pass finished.
    pub remembered: Option<Vec<String>>,
    /// The first failure, or `incomplete` when a path is kept without any.
    pub failure: Option<E>,
}

pub fn removal_pass<E>(
    paths: &[PathBuf],
    owes: &dyn Fn(&Path) -> bool,
    remove: &dyn Fn(&Path) -> Result<(), E>,
    incomplete: E,
) -> Pass<E> {
    let mut failure = None;
    for path in paths {
        if let Err(e) = remove(path) {
            failure = failure.or(Some(e));
        }
    }
    let remembered: Vec<String> =
        paths.iter().filter(|p| owes(p)).map(|p| p.to_string_lossy().into_owned()).collect();
    if !remembered.is_empty() && failure.is_none() && !cfg!(feature = "mutant-noincomplete") {
        failure = Some(incomplete);
    }
    Pass { remembered: (!remembered.is_empty()).then_some(remembered), failure }
}
