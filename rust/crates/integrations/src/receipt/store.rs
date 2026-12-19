//! Reading and atomically writing the unified receipt (`<tally dir>/integrations/receipt.json`).
//! Every write goes through a [`Lock`] on `<tally dir>/integrations/.lock`: two processes doing
//! load, change, save would otherwise overwrite each other's progress.
use super::schema::{new_uuid, Receipt};
use super::{iso8601, Error};
use std::fs::{File, OpenOptions, TryLockError};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

#[cfg(target_os = "macos")]
const O_NOFOLLOW: i32 = 0x100;
#[cfg(not(target_os = "macos"))]
const O_NOFOLLOW: i32 = 0x20000;

/// The exclusive receipt lock. Dropping it closes the descriptor, which releases the lock; the
/// `.lock` file stays, so its inode is stable for every later holder.
#[derive(Debug)]
pub struct Lock {
    _file: File,
    tally_dir: PathBuf,
}

/// Takes the lock without waiting. Only a held lock maps to [`Error::LockBusy`]; a failure to open
/// the file (a symlink at `.lock` included) is an I/O error.
pub fn acquire(tally_dir: &Path) -> Result<Lock, Error> {
    let dir = tally_dir.join("integrations");
    std::fs::create_dir_all(&dir)?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(O_NOFOLLOW)
        .open(dir.join(".lock"))?;
    match file.try_lock() {
        Ok(()) => Ok(Lock { _file: file, tally_dir: tally_dir.to_path_buf() }),
        Err(TryLockError::WouldBlock) => Err(Error::LockBusy),
        Err(TryLockError::Error(e)) => Err(e.into()),
    }
}

pub fn receipt_path(tally_dir: &Path) -> PathBuf {
    tally_dir.join("integrations").join("receipt.json")
}

/// The stored receipt; a fresh empty one when nothing was stored yet.
pub fn load(tally_dir: &Path, now: i64) -> Result<Receipt, Error> {
    let bytes = match std::fs::read(receipt_path(tally_dir)) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Receipt::empty(&iso8601(now))),
        Err(e) => return Err(e.into()),
    };
    let receipt: Receipt = serde_json::from_slice(&bytes).map_err(|e| Error::InvalidReceipt(e.to_string()))?;
    if receipt.schema != Receipt::SCHEMA {
        return Err(Error::InvalidReceipt(format!("schema {}", receipt.schema)));
    }
    receipt.validate()?;
    Ok(receipt)
}

/// Temp file beside the target, fsync, rename over it, fsync the directory. Needs the lock, so a
/// write without one does not compile:
///
/// ```compile_fail,E0061
/// # use tally_integrations::receipt::{schema::Receipt, store};
/// # let mut receipt = Receipt::empty("t");
/// store::save(&mut receipt).unwrap();
/// ```
///
/// A substantive change (anything but `updatedAt`) gets a new `generation`, so a plan made against
/// the old state can tell it is stale.
pub fn save(lock: &Lock, receipt: &mut Receipt) -> Result<(), Error> {
    receipt.validate()?;
    let tally_dir = &lock.tally_dir;
    let unchanged = load(tally_dir, 0).is_ok_and(|stored| {
        let (mut a, mut b) = (stored, receipt.clone());
        a.updated_at = String::new();
        b.updated_at = String::new();
        a == b
    });
    if !unchanged {
        receipt.generation = new_uuid();
    }
    let target = receipt_path(tally_dir);
    let dir = target.parent().expect("receipt path has a parent");
    let mut bytes = serde_json::to_vec_pretty(receipt).map_err(|e| Error::InvalidReceipt(e.to_string()))?;
    bytes.push(b'\n');
    let tmp = dir.join(format!("receipt.json.tmp-{}", new_uuid()));
    let mut file = OpenOptions::new().create_new(true).write(true).open(&tmp)?;
    let written = file.write_all(&bytes).and_then(|()| file.sync_all());
    if let Err(e) = written.and_then(|()| std::fs::rename(&tmp, &target)) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    File::open(dir)?.sync_all()?;
    Ok(())
}
