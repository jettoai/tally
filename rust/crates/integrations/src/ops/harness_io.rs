//! File primitives shared by the `.claude.json`, Codex hooks and Harness tools removals: ports of
//! `HarnessIO` (Tally/Core/Harness/HarnessTypes.swift) and of Foundation's atomic `Data.write`.
//! Paths are plain strings, as in the Swift code, so a path compares the same way on both sides.
use crate::receipt::schema::new_uuid;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;

extern "C" {
    pub(crate) fn flock(fd: i32, operation: i32) -> i32;
}
pub(crate) const LOCK_EX: i32 = 2;
pub(crate) const LOCK_NB: i32 = 4;
#[cfg(target_os = "macos")]
const O_NOFOLLOW: i32 = 0x100;
#[cfg(not(target_os = "macos"))]
const O_NOFOLLOW: i32 = 0x20000;

/// The two `HarnessError` situations the callers tell apart, plus plain I/O.
#[derive(Debug)]
pub enum IoError {
    /// `HarnessIO.rejectSymlink`.
    Symlink,
    /// `File changed since preview` / `File changed during preparation`.
    Changed,
    /// `Not a readable regular file within the size limit` and `File exceeds the size limit`.
    NotRegular,
    /// `Another Tally operation is running`.
    Busy,
    /// `HarnessLockError`: the lock file could not be opened.
    LockOpen,
    Io(std::io::Error),
}

impl From<std::io::Error> for IoError {
    fn from(e: std::io::Error) -> Self {
        IoError::Io(e)
    }
}

pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
        0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
        0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
        0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
        0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
        0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] =
        [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    let mut padded = data.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&((data.len() as u64) * 8).to_be_bytes());
    for block in padded.chunks(64) {
        let mut w = [0u32; 64];
        for (i, word) in block.chunks(4).enumerate() {
            w[i] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let mut v = h;
        for i in 0..64 {
            let s1 = v[4].rotate_right(6) ^ v[4].rotate_right(11) ^ v[4].rotate_right(25);
            let ch = (v[4] & v[5]) ^ (!v[4] & v[6]);
            let t1 = v[7].wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = v[0].rotate_right(2) ^ v[0].rotate_right(13) ^ v[0].rotate_right(22);
            let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
            let t2 = s0.wrapping_add(maj);
            v = [t1.wrapping_add(t2), v[0], v[1], v[2], v[3].wrapping_add(t1), v[4], v[5], v[6]];
        }
        for i in 0..8 {
            h[i] = h[i].wrapping_add(v[i]);
        }
    }
    h.iter().map(|x| format!("{x:08x}")).collect()
}

pub fn is_symlink(path: &str) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink())
}

/// `HarnessIO.exists`: the path resolves, or it is a symlink (even a dangling one).
pub fn exists(path: &str) -> bool {
    Path::new(path).exists() || is_symlink(path)
}

pub fn reject_symlink(path: &str) -> Result<(), IoError> {
    if is_symlink(path) {
        return Err(IoError::Symlink);
    }
    Ok(())
}

/// `HarnessIO.data`: None when nothing is there; a regular file of at most 4 MiB otherwise.
pub fn data(path: &str) -> Result<Option<Vec<u8>>, IoError> {
    const LIMIT: u64 = 4_194_304;
    if !exists(path) {
        return Ok(None);
    }
    let meta = fs::symlink_metadata(path)?;
    if !meta.file_type().is_file() || meta.len() > LIMIT {
        return Err(IoError::NotRegular);
    }
    let bytes = fs::read(path)?;
    if bytes.len() as u64 > LIMIT {
        return Err(IoError::NotRegular);
    }
    Ok(Some(bytes))
}

/// `HarnessIO.makeDirectory`: every directory it creates is 0700.
pub fn make_directory(path: &str) -> Result<(), IoError> {
    let mut missing = Vec::new();
    let mut at = Path::new(path);
    while !at.exists() {
        missing.push(at);
        match at.parent() {
            Some(parent) => at = parent,
            None => break,
        }
    }
    for dir in missing.into_iter().rev() {
        fs::create_dir(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// `HarnessIO.replace`: compare against `expected` twice, then rename a fully written temporary
/// file over the target. `None` as the replacement removes the file.
pub fn replace(path: &str, expected: Option<&[u8]>, replacement: Option<&[u8]>) -> Result<(), IoError> {
    reject_symlink(path)?;
    if data(path)?.as_deref() != expected {
        return Err(IoError::Changed);
    }
    let Some(replacement) = replacement else {
        if exists(path) {
            fs::remove_file(path)?;
        }
        return Ok(());
    };
    let parent = Path::new(path).parent().and_then(Path::to_str).unwrap_or("/").to_string();
    make_directory(&parent)?;
    let temporary = format!("{parent}/.tally-harness-{}", new_uuid().to_uppercase());
    let mode = fs::symlink_metadata(path).map_or(0o600, |m| m.mode() & 0o7777);
    let result = (|| -> Result<(), IoError> {
        let mut file = fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
        file.set_permissions(fs::Permissions::from_mode(mode))?;
        file.write_all(replacement)?;
        file.sync_all()?;
        reject_symlink(path)?;
        if data(path)?.as_deref() != expected {
            return Err(IoError::Changed);
        }
        fs::rename(&temporary, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// The Harness lock, held until dropped (the descriptor closing releases the flock).
pub struct Lock(#[allow(dead_code)] fs::File);

/// `<directory>/.lock`, exclusive and never waited for.
pub fn lock(directory: &str) -> Result<Lock, IoError> {
    make_directory(directory)?;
    let file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(O_NOFOLLOW)
        .open(format!("{directory}/.lock"))
        .map_err(|_| IoError::LockOpen)?;
    use std::os::fd::AsRawFd;
    // SAFETY: flock on a descriptor this function owns until the returned guard drops.
    if unsafe { flock(file.as_raw_fd(), LOCK_EX | LOCK_NB) } != 0 {
        return Err(IoError::Busy);
    }
    Ok(Lock(file))
}

/// `HarnessIO.locked`: the lock around one closure.
pub fn locked<T>(directory: &str, body: impl FnOnce() -> T) -> Result<T, IoError> {
    let _guard = lock(directory)?;
    Ok(body())
}

/// Foundation's `Data.write(to:options: .atomic)`: a temporary file beside the target renamed over
/// it. Measured on macOS 27: a symlink at the target is REPLACED by a regular file (carrying the
/// link's own mode), an existing file keeps its mode, a new file gets 0666 minus the umask.
pub fn write_atomic(path: &str, bytes: &[u8]) -> Result<(), std::io::Error> {
    let parent = Path::new(path).parent().and_then(Path::to_str).filter(|p| !p.is_empty()).unwrap_or(".");
    let temporary = format!("{parent}/.tally-atomic-{}", new_uuid());
    let existing = fs::symlink_metadata(path).ok();
    let result = (|| {
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o666).open(&temporary)?;
        if let Some(meta) = &existing {
            file.set_permissions(fs::Permissions::from_mode(meta.mode() & 0o7777))?;
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// `HarnessIO.canonical`: realpath of the nearest existing ancestor with the missing tail
/// appended, following links that point at paths not created yet.
pub fn canonical(path: &str) -> String {
    let mut candidate = standardize(path);
    let mut suffix: Vec<String> = Vec::new();
    let mut followed: Vec<String> = Vec::new();
    loop {
        if let Ok(real) = fs::canonicalize(&candidate) {
            let mut out = real.to_string_lossy().into_owned();
            for part in suffix.iter().rev() {
                out = if out == "/" { format!("/{part}") } else { format!("{out}/{part}") };
            }
            return out;
        }
        if let Ok(target) = fs::read_link(&candidate) {
            if followed.len() >= 40 || followed.contains(&candidate) {
                return path.to_string();
            }
            followed.push(candidate.clone());
            let target = target.to_string_lossy().into_owned();
            let next = if target.starts_with('/') {
                target
            } else {
                let dir = candidate.rsplit_once('/').map_or("", |(d, _)| d);
                format!("{dir}/{target}")
            };
            candidate = standardize(&next);
            continue;
        }
        if candidate == "/" {
            return path.to_string();
        }
        let (dir, last) = candidate.rsplit_once('/').unwrap_or(("", &candidate));
        suffix.push(last.to_string());
        candidate = if dir.is_empty() { "/".to_string() } else { dir.to_string() };
    }
}

/// Lexical `standardizedFileURL`: `.`, `..`, doubled and trailing slashes.
fn standardize(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            p => parts.push(p),
        }
    }
    format!("/{}", parts.join("/"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_the_standard_vectors() {
        assert_eq!(sha256_hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(sha256_hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        // Two blocks of padding.
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn standardize_is_lexical() {
        assert_eq!(standardize("/a/./b//c/../d/"), "/a/b/d");
    }
}
