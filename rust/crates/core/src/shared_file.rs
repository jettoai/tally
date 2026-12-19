//! Conditional swap for a file that programs outside this process may rewrite at any moment
//! (a hand-edited config). A plain rename always wins, so a value read a moment ago would be
//! written back over a newer outside edit. Here the old file is taken away, compared with what
//! the caller read, and the new bytes are published only into an empty path. The three places
//! that put bytes at `path` (`recover`, `put_back`, the publish in `swap_with`) are hard links,
//! which fail when `path` exists, so a swap that loses a race writes nothing. The only rename
//! moves `path` aside to `<path>.taken`.
//!
//! Between the take and the publish `path` does not exist; a reader that sees it missing reads
//! the default. Cooperating processes avoid that gap with an flock on `<path>.lock` (never
//! removed). Blind spot: an in-place writer that opened the file before the take and writes after
//! the compare writes into an inode no longer at `path`, and that write is lost.
use std::fs::{self, File, OpenOptions, TryLockError};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::Duration;

const LOCK_TRIES: u32 = 100;
const LOCK_WAIT: Duration = Duration::from_millis(5);

/// A point inside `swap_with`, reported after the step completes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Locked,
    Staged,
    Taken,
    Compared,
    Published,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Swap {
    /// True only when `replacement` was published.
    pub swapped: bool,
    /// The file as of the return: `replacement` when swapped, otherwise what is at `path` now.
    /// None when the lock could not be had: the file was not read, because without the lock the
    /// read can land in another process's swap gap and see an empty file.
    pub current: Option<Vec<u8>>,
}

fn aux(path: &Path, ext: &str) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(".");
    s.push(ext);
    PathBuf::from(s)
}

fn missing(path: &Path) -> bool {
    fs::symlink_metadata(path).is_err()
}

/// The exclusive lock, or None after the bounded wait or when the lock file cannot be used.
fn lock(path: &Path) -> Option<File> {
    let f = OpenOptions::new().create(true).truncate(false).write(true).open(aux(path, "lock")).ok()?;
    for i in 0..LOCK_TRIES {
        match f.try_lock() {
            Ok(()) => return Some(f),
            Err(TryLockError::WouldBlock) if i + 1 < LOCK_TRIES => sleep(LOCK_WAIT),
            Err(_) => return None,
        }
    }
    None
}

/// Undo an interrupted swap: if `path` is gone and the taken file is there, link it back; drop
/// leftovers. A failed link keeps the taken file for the next try.
fn recover(path: &Path) {
    let (taken, new) = (aux(path, "taken"), aux(path, "new"));
    if missing(path) && !missing(&taken) {
        match fs::hard_link(&taken, path) {
            Ok(()) => {}
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            Err(_) => return,
        }
    }
    let _ = fs::remove_file(&taken);
    let _ = fs::remove_file(&new);
}

/// Put the taken file back; an outside file that appeared meanwhile stays. True when nothing is
/// left to restore.
fn put_back(taken: &Path, path: &Path) -> bool {
    match fs::hard_link(taken, path) {
        Ok(()) => true,
        Err(e) => e.kind() == ErrorKind::AlreadyExists,
    }
}

fn stage(path: &Path, new: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut f = OpenOptions::new().write(true).create_new(true).open(new)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    if let Ok(m) = fs::metadata(path) {
        fs::set_permissions(new, m.permissions())?;
    }
    Ok(())
}

/// A lost swap, read under the lock the caller still holds.
fn lost(path: &Path) -> Swap {
    Swap { swapped: false, current: Some(fs::read(path).unwrap_or_default()) }
}

/// The file's bytes (empty when absent), read under the lock so the swap gap is never seen.
/// None when the lock cannot be had: a plain read could land in the gap and return a missing
/// file as empty, so the caller keeps what it already knows.
pub fn read(path: &Path) -> Option<Vec<u8>> {
    let guard = lock(path)?;
    recover(path);
    let bytes = fs::read(path).unwrap_or_default();
    drop(guard);
    Some(bytes)
}

/// Replace the file with `replacement` only if it still holds `expected` (an absent file counts
/// as empty). When it does not, or anything goes wrong, nothing is written.
pub fn swap(path: &Path, expected: &[u8], replacement: &[u8]) -> Swap {
    swap_with(path, expected, replacement, &mut |_| {})
}

/// `swap`, reporting each step to `step` so a test can write to the file at that point.
pub fn swap_with(path: &Path, expected: &[u8], replacement: &[u8], step: &mut dyn FnMut(Step)) -> Swap {
    let Some(_guard) = lock(path) else { return Swap { swapped: false, current: None } };
    step(Step::Locked);
    recover(path);
    let (taken, new) = (aux(path, "taken"), aux(path, "new"));
    if stage(path, &new, replacement).is_err() {
        let _ = fs::remove_file(&new);
        return lost(path);
    }
    step(Step::Staged);
    let had = match fs::rename(path, &taken) {
        Ok(()) => true,
        Err(e) if e.kind() == ErrorKind::NotFound => false,
        Err(_) => {
            let _ = fs::remove_file(&new);
            return lost(path);
        }
    };
    step(Step::Taken);
    let same = if had { fs::read(&taken).is_ok_and(|b| b == expected) } else { expected.is_empty() };
    step(Step::Compared);
    // The taken file is dropped only once it is back at `path` or an outside file superseded it.
    let settled = if !same {
        !had || put_back(&taken, path)
    } else {
        match fs::hard_link(&new, path) {
            Ok(()) => {
                step(Step::Published);
                let _ = fs::remove_file(&new);
                let _ = fs::remove_file(&taken);
                return Swap { swapped: true, current: Some(replacement.to_vec()) };
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => true,
            Err(_) => !had || put_back(&taken, path),
        }
    };
    let _ = fs::remove_file(&new);
    if settled {
        let _ = fs::remove_file(&taken);
    }
    lost(path)
}
