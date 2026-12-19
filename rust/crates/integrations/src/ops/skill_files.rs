//! `IntegrationsStore.removeSkill(in:)`, `removeSkillFiles` and `clearFormerSkillFolders`: the
//! `SKILL.md` files under `<home>/skills/<folder>`, only while they carry our marker.
use super::owned_files::{carries, remove_owned_in_folder, text_outstanding, ErrorKind, OpError};
use super::pass_over_files::{removal_pass, Pass};
use std::path::{Path, PathBuf};

/// Folders the skill has lived in before (`formerSkillFolderNames`).
const FORMER_FOLDERS: [&str; 1] = ["tally"];

pub fn is_ours(text: &str) -> bool {
    text.contains("tally-skill v")
}

/// Removes the skill file when it is ours, then its folder when nothing else lives in it.
pub fn remove_file(file: &Path) -> Result<bool, OpError> {
    remove_owned_in_folder(file, is_ours)
}

/// The same file name in each former folder of `file`'s own config home.
pub fn former_files(file: &Path) -> Vec<PathBuf> {
    let home = file.parent().and_then(Path::parent).and_then(Path::parent).unwrap_or(Path::new(""));
    let name = file.file_name().unwrap_or_default();
    FORMER_FOLDERS.iter().map(|f| home.join("skills").join(f).join(name)).collect()
}

/// Each install and the folders it has left. Every target is tried before the first failure is
/// returned: one file that will not go must not shelter the next, whichever account it belongs to.
pub fn remove_files(files: &[PathBuf]) -> Result<(), OpError> {
    let mut failure = None;
    for file in files {
        for target in std::iter::once(file.clone()).chain(former_files(file)) {
            if let Err(e) = remove_file(&target) {
                failure.get_or_insert(e);
            }
        }
    }
    failure.map_or(Ok(()), Err)
}

/// `skillPathOutstanding`: a remembered SKILL.md path still owes a removal, in the folder it is in
/// now and in every folder the skill has left.
pub fn path_outstanding(path: &Path) -> bool {
    std::iter::once(path.to_path_buf()).chain(former_files(path)).any(|t| text_outstanding(&t, is_ours))
}

/// The skill pass of `removeSkill()`: one path at a time, the receipt keeps what is still owed.
pub fn remove_pass(paths: &[PathBuf]) -> Pass<OpError> {
    removal_pass(paths, &path_outstanding, &|p| remove_files(&[p.to_path_buf()]), OpError::bare(ErrorKind::Io))
}

/// `oursAmong`: a file that cannot be read is not ours, quietly.
fn ours_among(files: Vec<PathBuf>) -> Vec<PathBuf> {
    files.into_iter().filter(|f| carries(f, is_ours).unwrap_or(false)).collect()
}

/// Lets go of every former folder beside `file` that is ours. Every candidate is tried before the
/// first failure is returned. True when anything was removed.
pub fn clear_former(file: &Path) -> Result<bool, OpError> {
    let (mut failure, mut cleared) = (None, false);
    for former in ours_among(former_files(file)) {
        match remove_file(&former) {
            Ok(_) => cleared = true,
            Err(e) => {
                failure.get_or_insert(e);
            }
        }
    }
    failure.map_or(Ok(cleared), Err)
}
