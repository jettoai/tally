//! The unified removal receipt (`~/.tally/integrations/receipt.json`) that replaces the four
//! scattered ledgers, the importer for those ledgers, and the projector that keeps the old
//! `manifest.json` readable by the Swift app during the transition.
use std::path::PathBuf;

pub mod legacy;
pub mod schema;
pub mod store;

#[derive(Debug)]
pub enum Error {
    /// The receipt (or a legacy ledger that must be readable) is not what its schema says.
    InvalidReceipt(String),
    /// Another process holds the receipt lock; nothing was changed.
    LockBusy,
    Io(std::io::Error),
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}

/// Everything ambient the engine needs, passed in so tests aim it at a temporary home and the
/// parity runner can fix the clock. Nothing here reads `HOME` or the clock itself.
#[derive(Debug, Clone)]
pub struct Env {
    pub home: PathBuf,
    pub tally_dir: PathBuf,
    pub owner: String,
    pub edition: schema::Edition,
    /// Seconds since the Unix epoch.
    pub now: i64,
    pub version: String,
}

impl Env {
    pub fn new(home: PathBuf, owner: &str, edition: schema::Edition, now: i64, version: &str) -> Env {
        let tally_dir = tally_sys::paths::tally_dir(&home);
        Env { home, tally_dir, owner: owner.to_string(), edition, now, version: version.to_string() }
    }
}

/// `ISO8601DateFormatter().string(from:)`: UTC, whole seconds, `Z` suffix.
pub fn iso8601(epoch: i64) -> String {
    let days = epoch.div_euclid(86_400);
    let secs = epoch.rem_euclid(86_400);
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        secs / 3_600,
        secs % 3_600 / 60,
        secs % 60
    )
}

#[cfg(test)]
mod tests {
    use super::iso8601;

    #[test]
    fn iso8601_matches_known_instants() {
        assert_eq!(iso8601(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso8601(1_700_000_000), "2023-11-14T22:13:20Z");
        assert_eq!(iso8601(951_782_400), "2000-02-29T00:00:00Z");
        assert_eq!(iso8601(1_796_601_600), "2026-12-07T00:00:00Z");
    }
}
