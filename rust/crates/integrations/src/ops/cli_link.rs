//! `IntegrationsStore.removeCLISymlink(at:)`: takes the CLI link away, and nothing else.
use super::owned_files::{remove_item, ErrorKind, OpError, Outcome};
use std::path::Path;

/// False when there is no symlink at `link` (absent, or a regular file somebody else put there).
/// Like Swift, any symlink counts as ours, a dangling one included; the stricter "is it Tally's
/// destination" check is B2's (plan D5).
pub fn remove(link: &Path) -> Result<bool, OpError> {
    if std::fs::read_link(link).is_err() {
        return Ok(false);
    }
    remove_item(link)?;
    Ok(true)
}

/// The link as one per-file outcome: nothing there is `Absent`; something that is not a symlink, or
/// a symlink whose destination `points_at_ours` does not accept (a Homebrew link, say), is
/// `KeptForeign` and left alone; one that cannot be looked at, or will not go, is `Failed`.
pub fn remove_outcome(link: &Path, points_at_ours: impl Fn(&Path) -> bool) -> Outcome<OpError> {
    match std::fs::symlink_metadata(link) {
        Err(e) if matches!(e.raw_os_error(), Some(2) | Some(20)) => return Outcome::Absent,
        Err(e) => return Outcome::Failed(OpError::new(ErrorKind::Unreadable, &e)),
        Ok(meta) if !meta.file_type().is_symlink() => return Outcome::KeptForeign,
        Ok(_) => {}
    }
    match std::fs::read_link(link) {
        Ok(destination) if points_at_ours(&destination) => {}
        Ok(_) => return Outcome::KeptForeign,
        Err(e) => return Outcome::Failed(OpError::new(ErrorKind::Unreadable, &e)),
    }
    match remove_item(link) {
        Ok(()) => Outcome::Removed,
        Err(e) => Outcome::Failed(e),
    }
}
