//! `IntegrationsStore.removeShimScript(at:)`, `removeShim(_:)` and `stripBlock(in:)`: the PATH
//! shims in `~/.tally/bin` and the marked block they share in `~/.zshenv`.
use super::owned_files::{carries, decode, file_data, remove_item, remove_outcome, ErrorKind, OpError, Outcome};
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

const BLOCK_BEGIN: &str = "# >>> tally integration >>>";
const BLOCK_END: &str = "# <<< tally integration <<<";
const SHIM_HEADER: &str = "# tally-shim v";
/// `Shim.allCases`.
pub const SHIMS: [&str; 2] = ["claude", "codex"];

/// `shimHeaderLine`: the second line, after the shebang. Swift splits on Characters, where CR LF is
/// ONE character and so never a separator: a line ended by CR LF does not end here.
fn header_line(text: &str) -> Option<&str> {
    let bytes = text.as_bytes();
    let mut breaks = (0..bytes.len()).filter(|&i| bytes[i] == b'\n' && (i == 0 || bytes[i - 1] != b'\r'));
    let start = breaks.next()? + 1;
    Some(&text[start..breaks.next().unwrap_or(text.len())])
}

/// `shimScriptIsOurs`: the header on the second line, and nothing else, says so (a script of
/// somebody else's that mentions it in its body is not ours).
pub fn script_is_ours(text: &str) -> bool {
    cfg!(feature = "mutant-foreign-shim") || header_line(text).is_some_and(|l| l.starts_with(SHIM_HEADER))
}

/// An absent script is a removed one, and one with no Tally header is not ours to take; one that
/// cannot be read or will not delete is an error, so the caller keeps its receipt and the block.
pub fn remove_script(path: &Path) -> Result<(), OpError> {
    if carries(path, script_is_ours)? {
        remove_item(path)?;
    }
    Ok(())
}

/// `shimScriptMayRemain`: a script is, or may be, there. One that cannot be looked at counts as there.
fn may_remain(path: &Path) -> bool {
    file_data(path).map_or(true, |d| d.is_some())
}

/// `removeShim`: the script goes, and the PATH block with it only when no shim file is left at all
/// (any file of either name counts, ours or not, and so does one that cannot be looked at).
pub fn remove_shim(bin_dir: &Path, zshenv: &Path, name: &str) -> Result<(), OpError> {
    remove_script(&bin_dir.join(name))?;
    if !SHIMS.iter().any(|s| may_remain(&bin_dir.join(s))) {
        strip_block(zshenv)?;
    }
    Ok(())
}

/// Content with every marker block removed. A half-open block is an error (never guess: a
/// mis-strip could eat user lines). Lines split on `\n` only, so a CRLF file never matches.
fn stripped(content: &str) -> Result<String, OpError> {
    let mut lines: Vec<&str> = content.split('\n').collect();
    while let Some(begin) = lines.iter().position(|l| *l == BLOCK_BEGIN) {
        let Some(end) = lines[begin..].iter().position(|l| *l == BLOCK_END) else {
            if cfg!(feature = "mutant-halfopen") {
                lines.truncate(begin);
                break;
            }
            return Err(OpError::bare(ErrorKind::HalfOpenBlock));
        };
        lines.drain(begin..=begin + end);
    }
    while lines.len() > 1 && lines[lines.len() - 1].is_empty() && lines[lines.len() - 2].is_empty() {
        lines.pop();
    }
    Ok(lines.join("\n"))
}

/// A file that cannot be read as text is left alone and reported as done (Swift's `try?`).
pub fn strip_block(file: &Path) -> Result<(), OpError> {
    let Some(text) = fs::read(file).ok().and_then(|b| decode(&b)) else { return Ok(()) };
    replace_file(file, stripped(&text)?.as_bytes())
}

/// What `String.write(atomically: true)` leaves: a new file renamed over the path (so a symlink
/// there is replaced by a regular file, not written through), carrying the old mode bits.
fn replace_file(path: &Path, bytes: &[u8]) -> Result<(), OpError> {
    let io = |e: std::io::Error| OpError::new(ErrorKind::Io, &e);
    let mode = fs::symlink_metadata(path).map(|m| m.permissions().mode() & 0o7777).map_err(io)?;
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let tmp = path.with_file_name(format!(".{name}.tally-{}.tmp", std::process::id()));
    let written = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)
        .and_then(|mut f| f.write_all(bytes).and_then(|_| f.sync_all()))
        .and_then(|_| fs::set_permissions(&tmp, fs::Permissions::from_mode(mode)))
        .and_then(|_| fs::rename(&tmp, path));
    written.map_err(|e| {
        let _ = fs::remove_file(&tmp);
        io(e)
    })
}

/// One shim script as one outcome: only a script with our header goes; somebody else's stays.
pub fn remove_script_outcome(path: &Path) -> Outcome<OpError> {
    remove_outcome(path, script_is_ours, false)
}

/// The PATH block in `zshenv`, asked after the scripts were handled. A shim file of either name
/// still in `bin_dir` (the one this run did not select included) keeps the block, `KeptForeign`;
/// one that cannot be looked at, a half-open block or a file that is not UTF-8 is `Failed`. A file
/// with no block is `Absent` and is not written (the strip would also trim its trailing blank lines).
pub fn strip_block_outcome(bin_dir: &Path, zshenv: &Path) -> Outcome<OpError> {
    let mut remains = false;
    for name in SHIMS {
        match file_data(&bin_dir.join(name)) {
            Err(e) => return Outcome::Failed(e),
            Ok(found) => remains |= found.is_some(),
        }
    }
    if remains {
        return Outcome::KeptForeign;
    }
    let text = match file_data(zshenv) {
        Ok(None) => return Outcome::Absent,
        Ok(Some(bytes)) => match decode(&bytes) {
            Some(t) => t,
            None => return Outcome::Failed(OpError::bare(ErrorKind::Unreadable)),
        },
        Err(e) => return Outcome::Failed(e),
    };
    if !text.split('\n').any(|l| l == BLOCK_BEGIN) {
        return Outcome::Absent;
    }
    match stripped(&text).and_then(|t| replace_file(zshenv, t.as_bytes())) {
        Ok(()) => Outcome::Removed,
        Err(e) => Outcome::Failed(e),
    }
}
