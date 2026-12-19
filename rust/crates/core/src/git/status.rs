//! What a work tree holds that exists nowhere else: every staged, unstaged, conflicted and
//! untracked path, read from git's NUL-separated porcelain so any file name is unambiguous.
//! Fail-closed: a git error, a timeout, a short read or a line that does not parse is an Err,
//! never an empty list.
use super::run_raw;
use std::fmt;
use std::path::Path;
use std::time::Duration;

/// One changed path. `path` is display-safe (control characters and non-UTF-8 bytes escaped).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub xy: String,
    pub path: String,
}

impl fmt::Display for Change {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} {}", self.xy, self.path)
    }
}

/// `--untracked-files=all` overrides `status.showUntrackedFiles=no|normal`, so neither a user
/// config nor a collapsed untracked directory can hide a file. fsmonitor is off so a stale
/// daemon cannot report a clean tree.
const ARGS: [&str; 8] = [
    "-c",
    "core.fsmonitor=false",
    "status",
    "--porcelain=v1",
    "-z",
    "--untracked-files=all",
    "--ignore-submodules=none",
    "--no-renames",
];

pub fn changes(cwd: &Path) -> Result<Vec<Change>, String> {
    let r = run_raw(cwd, &ARGS, Duration::from_secs(60));
    if r.code != 0 {
        let why = if r.code == 124 { "timed out".to_string() } else { format!("exit {}: {}", r.code, r.err.trim()) };
        return Err(format!("git status failed ({why})"));
    }
    if !r.read_ok {
        return Err("git status output could not be read in full".into());
    }
    parse(&r.out)
}

pub fn parse(out: &[u8]) -> Result<Vec<Change>, String> {
    if out.is_empty() {
        return Ok(Vec::new());
    }
    if out.last() != Some(&0) {
        return Err("git status output was cut short".into());
    }
    out[..out.len() - 1]
        .split(|b| *b == 0)
        .map(|rec| {
            if rec.len() < 4 || rec[2] != b' ' || !rec[..2].iter().all(|b| b.is_ascii_graphic() || *b == b' ') {
                return Err(format!("unreadable git status entry: {}", escape(rec)));
            }
            Ok(Change { xy: String::from_utf8_lossy(&rec[..2]).into_owned(), path: escape(&rec[3..]) })
        })
        .collect()
}

/// `\n`, `\t`, `\r`, `\\`, `\xNN` for other control characters and for bytes that are not UTF-8.
fn escape(b: &[u8]) -> String {
    let mut s = String::new();
    for chunk in b.utf8_chunks() {
        for c in chunk.valid().chars() {
            match c {
                '\n' => s.push_str("\\n"),
                '\t' => s.push_str("\\t"),
                '\r' => s.push_str("\\r"),
                '\\' => s.push_str("\\\\"),
                c if c.is_control() => s.push_str(&format!("\\x{:02x}", c as u32)),
                c => s.push(c),
            }
        }
        for byte in chunk.invalid() {
            s.push_str(&format!("\\x{byte:02x}"));
        }
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_xy_and_escapes_awkward_names() {
        let got = parse(b"M  a.txt\0 M b c\0?? d\ne\0UU \tx \0?? \xff\x01\0").unwrap();
        let shown: Vec<String> = got.iter().map(|c| c.to_string()).collect();
        assert_eq!(shown, ["M  a.txt", " M b c", "?? d\\ne", "UU \\tx ", "?? \\xff\\x01"]);
        assert_eq!(parse(b"?? \xe2\x82A\0").unwrap()[0].path, "\\xe2\\x82A", "a cut-off sequence escapes byte by byte");
    }

    #[test]
    fn empty_is_clean_and_damage_is_an_error() {
        assert_eq!(parse(b"").unwrap(), vec![]);
        assert!(parse(b"M  a.txt").is_err(), "no trailing NUL means cut short");
        assert!(parse(b"M a\0").is_err(), "no space after XY");
        assert!(parse(b"M  \0").is_err(), "no path");
    }
}
