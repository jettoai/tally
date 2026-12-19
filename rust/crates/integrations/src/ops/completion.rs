//! `IntegrationsStore.removeCompletionFile(at:)`: the zsh completion script, only while it is ours.
use super::owned_files::{remove_if_ours, text_outstanding, ErrorKind, OpError};
use super::pass_over_files::{removal_pass, Pass};
use std::path::{Path, PathBuf};

const MARKER: &str = "tally-completion";

/// `completionFileIsOurs`: the shape of the script the app writes, not a proof of ownership (the
/// receipt is that); asked only about a path the receipt already names.
pub fn is_ours(text: &str) -> bool {
    text.starts_with("#compdef tally\n") && text.contains(MARKER)
}

pub fn remove_file(file: &Path) -> Result<bool, OpError> {
    remove_if_ours(file, is_ours)
}

/// `removeCompletionFiles`: the receipt keeps what is still owed.
pub fn remove_pass(paths: &[PathBuf]) -> Pass<OpError> {
    let owes = |p: &Path| text_outstanding(p, is_ours);
    removal_pass(paths, &owes, &|p| remove_file(p).map(|_| ()), OpError::bare(ErrorKind::Io))
}
