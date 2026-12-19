//! Short window addresses: `t` plus a lowercase base36 number without leading zeros (`t7`, `t1a`).
//!
//! ONE COUNTER FOR BOTH PROVIDERS, persisted before the address is published, so a number that was
//! ever handed out is never handed out again (a gap after a crash is fine, a repeat is not).

use crate::{private_options, write_private_atomic, Error};
use std::io::Read;
use std::path::Path;

const DIGITS: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";

pub fn format(mut n: u64) -> String {
    let mut out = Vec::new();
    while n > 0 {
        out.push(DIGITS[(n % 36) as usize]);
        n /= 36;
    }
    out.push(b't');
    out.reverse();
    String::from_utf8(out).unwrap_or_default()
}

/// The number behind an address, or None for anything that is not exactly the form `format` makes
/// (no uppercase, no leading zero, no zero, nothing that overflows u64).
pub fn parse(s: &str) -> Option<u64> {
    let digits = s.strip_prefix('t')?;
    if digits.is_empty() || digits.starts_with('0') {
        return None;
    }
    let mut n: u64 = 0;
    for c in digits.bytes() {
        let d = DIGITS.iter().position(|x| *x == c)? as u64;
        n = n.checked_mul(36)?.checked_add(d)?;
    }
    Some(n)
}

/// The next address from the counter in `dir` (created owner-only if missing). The lock is held while
/// the incremented counter is made durable, so two supervisors starting together get two numbers.
pub fn allocate(dir: &Path) -> Result<String, Error> {
    std::fs::create_dir_all(dir)?;
    let lock = private_options().create(true).truncate(false).write(true).open(dir.join("counter.lock"))?;
    lock.lock()?;
    let path = dir.join("counter");
    let current = match std::fs::File::open(&path) {
        Ok(mut f) => {
            let mut text = String::new();
            f.read_to_string(&mut text).map_err(|_| Error::CorruptCounter)?;
            text.trim().parse::<u64>().map_err(|_| Error::CorruptCounter)?
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
        Err(e) => return Err(e.into()),
    };
    let next = current.checked_add(1).ok_or(Error::Exhausted)?;
    write_private_atomic(&path, format!("{next}\n").as_bytes(), true)?;
    Ok(format(next))
}
