//! `IntegrationsStore.removePromptCommand(in:)` and `removePromptCommandEveryName`: the slash
//! command files under `<home>/commands`, only while they carry our marker.
use super::owned_files::{remove_owned_in_folder, text_outstanding, ErrorKind, OpError};
use super::pass_over_files::{removal_pass, Pass};
use std::path::{Path, PathBuf};

pub fn is_ours(text: &str) -> bool {
    text.contains("tally-command v")
}

/// Removes the file when it is ours, then the commands folder when nothing else lives in it.
pub fn remove_file(file: &Path) -> Result<(), OpError> {
    remove_owned_in_folder(file, is_ours).map(|_| ())
}

/// The file itself and the sibling each former name would have written in the same folder.
pub fn removal_targets(file: &Path, former_names: &[&str]) -> Vec<PathBuf> {
    let home = file.parent().and_then(Path::parent).unwrap_or(Path::new(""));
    let mut targets = vec![file.to_path_buf()];
    targets.extend(former_names.iter().map(|n| home.join("commands").join(format!("{n}.md"))));
    targets
}

/// `promptCommandPathOutstanding`: owed under any name the command has had.
pub fn path_outstanding(path: &Path, former_names: &[&str]) -> bool {
    removal_targets(path, former_names).iter().any(|t| text_outstanding(t, is_ours))
}

/// The command pass of `removePromptCommands`: the receipt keeps what is still owed.
pub fn remove_pass(paths: &[PathBuf], former_names: &[&str]) -> Pass<OpError> {
    removal_pass(
        paths,
        &|p| path_outstanding(p, former_names),
        &|p| remove_every_name(p, former_names),
        OpError::bare(ErrorKind::Io),
    )
}

/// Every name is tried before the first failure is returned: one file that will not go must not
/// shelter the next.
pub fn remove_every_name(file: &Path, former_names: &[&str]) -> Result<(), OpError> {
    let mut failure = None;
    for target in removal_targets(file, former_names) {
        if let Err(e) = remove_file(&target) {
            failure.get_or_insert(e);
        }
    }
    failure.map_or(Ok(()), Err)
}
