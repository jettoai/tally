//! What every file removal of package 5 shares: reading the way `IntegrationsStore.receiptFileData`
//! does (absent is `None`, anything else unreadable is an error), the ownership check, and
//! `FileManager.removeItem`. Nothing here decides what is Tally's; each module passes its marker.
use crate::json::{scan::parse_foundation, value::Json};
use std::fs;
use std::io;
use std::path::Path;

/// The subset of the plan's error classes (2.5) that file removals can raise.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    /// The file is there but cannot be read or is not UTF-8; left as it is.
    Unreadable,
    /// A `.zshenv` block with a start line and no end line.
    HalfOpenBlock,
    /// A delete or write failed.
    Io,
}

/// What one per-file removal found and did; the engine records it as the item's state.
#[derive(Debug)]
pub enum Outcome<E> {
    /// Something of ours was there and is gone now.
    Removed,
    /// Nothing there to remove (never installed, or gone already).
    Absent,
    /// Something is there that is not ours, or that another owner still needs; left untouched.
    KeptForeign,
    /// Looking or removing failed; whatever it touched was left as it was.
    Failed(E),
}

impl<E> Outcome<E> {
    /// Nothing more is owed for this item (everything but `Failed`).
    pub fn settled(&self) -> bool {
        !matches!(self, Outcome::Failed(_))
    }
}

/// Whether `path` has a result in `results` and every result it has is settled: the test an old
/// receipt passes, path by path, before it is retired.
pub fn path_settled<E>(results: &[(&str, &Outcome<E>)], path: &str) -> bool {
    let mut mine = results.iter().filter(|(r, _)| *r == path).peekable();
    mine.peek().is_some() && mine.all(|(_, o)| o.settled())
}

#[derive(Debug)]
pub struct OpError {
    pub kind: ErrorKind,
    pub errno: Option<i32>,
}

impl OpError {
    pub fn new(kind: ErrorKind, e: &io::Error) -> OpError {
        OpError { kind, errno: e.raw_os_error() }
    }
    pub fn bare(kind: ErrorKind) -> OpError {
        OpError { kind, errno: None }
    }
}

/// The bytes behind `path` (symlinks followed, as `stat(2)` does). `None` only when it is truly
/// absent (ENOENT, ENOTDIR, which includes a dangling link); a file that is there but cannot be
/// looked at or read is an error.
pub fn file_data(path: &Path) -> Result<Option<Vec<u8>>, OpError> {
    match fs::metadata(path) {
        Ok(_) => {}
        Err(e) if matches!(e.raw_os_error(), Some(2) | Some(20)) => return Ok(None),
        Err(e) => return Err(OpError::new(ErrorKind::Unreadable, &e)),
    }
    fs::read(path).map(Some).map_err(|e| OpError::new(ErrorKind::Unreadable, &e))
}

/// UTF-8 text the way Foundation decodes it: a leading byte order mark is dropped (measured on
/// `String(data:encoding:)` and `String(contentsOf:encoding:)`, fixtures completion-bom and
/// zshenv-bom); anything that is not valid UTF-8 is `None`.
pub fn decode(bytes: &[u8]) -> Option<String> {
    String::from_utf8(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes).to_vec()).ok()
}

/// Whether the text at `path` is ours. False when absent; an error when unreadable or not UTF-8.
pub fn carries(path: &Path, is_ours: impl Fn(&str) -> bool) -> Result<bool, OpError> {
    let Some(bytes) = file_data(path)? else { return Ok(false) };
    let text = decode(&bytes).ok_or(OpError::bare(ErrorKind::Unreadable))?;
    Ok(is_ours(&text))
}

/// `receiptPathOutstanding`: whether a remembered path still owes a removal. A file that cannot be
/// looked at counts as owed; absent and empty are not.
pub fn path_outstanding(path: &Path, carries: impl Fn(&[u8]) -> bool) -> bool {
    match file_data(path) {
        Err(_) => true,
        Ok(None) => false,
        Ok(Some(bytes)) => !bytes.is_empty() && carries(&bytes),
    }
}

/// `receiptTextOutstanding`: owed when it is there and ours, or there and not text.
pub fn text_outstanding(path: &Path, is_ours: impl Fn(&str) -> bool) -> bool {
    path_outstanding(path, |b| decode(b).map_or(true, |t| is_ours(&t)))
}

/// `receiptJSONOutstanding`: owed when the object carries ours, or the file does not parse as one.
pub fn json_outstanding(path: &Path, carries: impl Fn(&Json) -> bool) -> bool {
    path_outstanding(path, |b| match parse_foundation(b) {
        Some(doc @ Json::Object(_)) => carries(&doc),
        _ => true,
    })
}

/// `FileManager.removeItem(at:)`: a link goes without its target, a folder goes with its contents.
pub fn remove_item(path: &Path) -> Result<(), OpError> {
    let meta = fs::symlink_metadata(path).map_err(|e| OpError::new(ErrorKind::Io, &e))?;
    let done = if meta.is_dir() { fs::remove_dir_all(path) } else { fs::remove_file(path) };
    done.map_err(|e| OpError::new(ErrorKind::Io, &e))
}

/// Removes `file` when it carries our marker; false when it is absent or somebody else's.
pub fn remove_if_ours(file: &Path, is_ours: impl Fn(&str) -> bool) -> Result<bool, OpError> {
    if !carries(file, is_ours)? {
        return Ok(false);
    }
    remove_item(file)?;
    Ok(true)
}

/// The file at `file` as one per-file outcome: absent, not ours (kept), unreadable or not UTF-8
/// (failed, left as it is), or removed, with its folder too when `tidy_folder` and nothing else
/// lives there.
pub fn remove_outcome(file: &Path, is_ours: impl Fn(&str) -> bool, tidy_folder: bool) -> Outcome<OpError> {
    let bytes = match file_data(file) {
        Ok(Some(b)) => b,
        Ok(None) => return Outcome::Absent,
        Err(e) => return Outcome::Failed(e),
    };
    match decode(&bytes) {
        None => return Outcome::Failed(OpError::bare(ErrorKind::Unreadable)),
        Some(text) if !is_ours(&text) => return Outcome::KeptForeign,
        Some(_) => {}
    }
    if let Err(e) = remove_item(file) {
        return Outcome::Failed(e);
    }
    if tidy_folder {
        drop_empty_folder(file);
    }
    Outcome::Removed
}

fn drop_empty_folder(file: &Path) {
    if cfg!(feature = "mutant-keep-folder") {
        return;
    }
    if let Some(dir) = file.parent() {
        if fs::read_dir(dir).is_ok_and(|mut entries| entries.next().is_none()) {
            let _ = remove_item(dir);
        }
    }
}

/// `remove_if_ours`, then the folder it lived in when nothing else is left there (a failure to
/// drop the folder is not an error, as in Swift's `try?`).
pub fn remove_owned_in_folder(file: &Path, is_ours: impl Fn(&str) -> bool) -> Result<bool, OpError> {
    if !remove_if_ours(file, is_ours)? {
        return Ok(false);
    }
    drop_empty_folder(file);
    Ok(true)
}
