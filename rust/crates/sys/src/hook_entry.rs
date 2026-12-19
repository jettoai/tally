//! Whether the program a registered hook runs can start at all: the first word of its command must
//! resolve to a regular file this user may execute. A registration whose entry is missing, a folder,
//! a broken link or not executable is not ready, however well its JSON matches.
use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// The first word of a hook command: up to the first blank, or inside the quotes it opens with.
fn first_word(command: &str) -> Option<&str> {
    let command = command.trim_start();
    let word = match command.chars().next()? {
        quote @ ('"' | '\'') => command[1..].split(quote).next()?,
        _ => command.split_whitespace().next()?,
    };
    (!word.is_empty()).then_some(word)
}

fn runnable(path: &Path) -> bool {
    // `metadata` follows links, so a broken link and a folder both fail here.
    std::fs::metadata(path).map(|m| m.is_file()).unwrap_or(false) && can_execute(path)
}

/// The same `access(X_OK)` both the Codex and the Claude health checks end with.
fn can_execute(path: &Path) -> bool {
    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else { return false };
    // SAFETY: `c_path` is a valid NUL-terminated string for the duration of the call.
    unsafe { libc::access(c_path.as_ptr(), libc::X_OK) == 0 }
}

/// A word with a slash is a path and must be absolute (a hook runs in whatever directory the host
/// is in); a bare word is looked up in `path_var`, the way a shell would.
pub fn hook_entry_runnable(command: &str, path_var: &str) -> bool {
    let Some(word) = first_word(command) else { return false };
    if word.contains('/') {
        return Path::new(word).is_absolute() && runnable(Path::new(word));
    }
    path_var.split(':').filter(|d| Path::new(d).is_absolute()).any(|dir| runnable(&PathBuf::from(dir).join(word)))
}

/// `ok`, `missing`, `not-regular-file` or `not-executable`: the path must be absolute and, once `.`/`..`
/// are folded and links followed, name a regular file this user may execute. A folder with an execute
/// bit is not a helper: bash refuses it with exit 126, which Codex treats as a non-blocking hook error.
pub fn file_health(path: &str) -> &'static str {
    match resolve(path) {
        None => "missing",
        Some(p) if !p.is_file() => "not-regular-file",
        Some(p) if !can_execute(&p) => "not-executable",
        Some(_) => "ok",
    }
}

/// The path with `.`, `..` and doubled slashes folded, then symlinks resolved; None when it is not
/// absolute or names nothing.
fn resolve(path: &str) -> Option<PathBuf> {
    if !path.starts_with('/') {
        return None;
    }
    let mut folded = PathBuf::from("/");
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                folded.pop();
            }
            word => folded.push(word),
        }
    }
    std::fs::canonicalize(folded).ok()
}

/// The program a registered Claude hook command starts: the first word after `marker`, in the
/// single-quoted form (`'a'\''b'` is `a'b`) or a bare word. None when there is none.
pub fn harness_first_word(command: &str, marker: &str) -> Option<String> {
    let mut rest = command.strip_prefix(marker).unwrap_or(command);
    if !rest.starts_with('\'') {
        let word = rest.split(' ').next().unwrap_or("");
        return (!word.is_empty()).then(|| word.to_string());
    }
    let mut word = String::new();
    loop {
        let after = rest.strip_prefix('\'')?;
        let close = after.find('\'')?;
        word.push_str(&after[..close]);
        rest = &after[close + 1..];
        match rest.strip_prefix("\\'") {
            Some(more) => {
                word.push('\'');
                rest = more;
            }
            None => break,
        }
    }
    (rest.is_empty() || rest.starts_with(' ')).then_some(word)
}

/// `ok`, a `file_health` word, or `unparsed` when the command names no program.
pub fn harness_command_health(command: &str, marker: &str) -> &'static str {
    harness_first_word(command, marker).map_or("unparsed", |w| file_health(&w))
}

#[derive(Debug, PartialEq, Eq)]
pub struct EntryHealth {
    pub ok: bool,
    /// The distinct programs the registrations start, in order of first appearance.
    pub executables: Vec<String>,
    pub broken: usize,
    /// The first failure found.
    pub problem: Option<&'static str>,
}

pub fn harness_entry_health(commands: &[String], marker: &str) -> EntryHealth {
    let problems: Vec<&str> = commands.iter().map(|c| harness_command_health(c, marker)).filter(|h| *h != "ok").collect();
    let mut executables: Vec<String> = Vec::new();
    for word in commands.iter().filter_map(|c| harness_first_word(c, marker)) {
        if !executables.contains(&word) {
            executables.push(word);
        }
    }
    EntryHealth { ok: problems.is_empty(), executables, broken: problems.len(), problem: problems.first().copied() }
}

/// The canonical path when `path` is a runnable helper (`file_health` is `ok`).
pub fn harness_validate(path: &str) -> Option<String> {
    if file_health(path) != "ok" {
        return None;
    }
    resolve(path).map(|p| p.to_string_lossy().into_owned())
}

/// The helper a hook registration names, from this process's own binary `raw`: inside the app bundle the
/// Swift CLI sits behind the stable entry `Contents/Helpers/tally`, which is preferred when it is valid.
pub fn choose_harness_executable(raw: &str) -> Option<String> {
    const SWIFT: &str = "/Contents/Helpers/swift/tally";
    let own = resolve(raw)?.to_string_lossy().into_owned();
    own.strip_suffix(SWIFT)
        .and_then(|bundle| harness_validate(&format!("{bundle}/Contents/Helpers/tally")))
        .or_else(|| harness_validate(&own))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("hook_entry-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn file(dir: &Path, name: &str, mode: u32) -> PathBuf {
        let path = dir.join(name);
        std::fs::write(&path, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
        path
    }

    #[test]
    fn only_a_present_executable_file_is_ready() {
        let dir = scratch("cases");
        let ok = file(&dir, "tally", 0o755);
        let plain = file(&dir, "plain", 0o644);
        let folder = dir.join("folder");
        std::fs::create_dir(&folder).unwrap();
        let broken = dir.join("broken");
        symlink(dir.join("gone"), &broken).unwrap();
        let good_link = dir.join("link");
        symlink(&ok, &good_link).unwrap();
        let ready = |p: &Path| hook_entry_runnable(&format!("{} codex-session-hook", p.display()), "");
        assert!(ready(&ok), "executable file");
        assert!(ready(&good_link), "link to an executable file");
        assert!(!ready(&plain), "no execute permission");
        assert!(!ready(&folder), "a folder");
        assert!(!ready(&broken), "a broken link");
        assert!(!ready(&dir.join("missing")), "absent");
        assert!(!hook_entry_runnable("", ""), "empty command");
        assert!(!hook_entry_runnable("relative/tally x", ""), "relative path");
    }

    const MARK: &str = "TALLY_HARNESS_ENTRY=1 ";

    #[test]
    fn a_harness_entry_is_healthy_only_as_an_absolute_runnable_regular_file() {
        let dir = scratch("health");
        let ok = file(&dir, "tally", 0o755);
        let plain = file(&dir, "plain", 0o644);
        std::fs::create_dir(dir.join("folder")).unwrap();
        symlink(dir.join("gone"), dir.join("broken")).unwrap();
        symlink(&ok, dir.join("link")).unwrap();
        let health = |p: &Path| file_health(&p.display().to_string());
        assert_eq!(health(&ok), "ok");
        assert_eq!(health(&dir.join("link")), "ok", "a link to a runnable file");
        assert_eq!(health(&dir.join("sub/../tally")), "ok", "`..` is folded before any link is followed");
        assert_eq!(health(&plain), "not-executable");
        assert_eq!(health(&dir.join("folder")), "not-regular-file", "a folder with an execute bit");
        assert_eq!(health(&dir.join("broken")), "missing");
        assert_eq!(file_health("tally"), "missing", "a bare word is not looked up in PATH");
        assert_eq!(file_health("rel/tally"), "missing");
    }

    #[test]
    fn the_first_word_survives_spaces_and_apostrophes_and_the_marker_is_stripped_once() {
        assert_eq!(harness_first_word("TALLY_HARNESS_ENTRY=1 '/a b/tally' x", MARK).as_deref(), Some("/a b/tally"));
        assert_eq!(harness_first_word(r"TALLY_HARNESS_ENTRY=1 '/a'\''b/tally' x", MARK).as_deref(), Some("/a'b/tally"));
        assert_eq!(harness_first_word("/bare/tally x", MARK).as_deref(), Some("/bare/tally"));
        for none in ["", "TALLY_HARNESS_ENTRY=1 ", "TALLY_HARNESS_ENTRY=1 '/a", "TALLY_HARNESS_ENTRY=1 '/a'b x", r"'/a'\' x"] {
            assert_eq!(harness_first_word(none, MARK), None, "{none:?}");
        }
    }

    #[test]
    fn registrations_report_the_distinct_programs_and_the_first_failure() {
        let dir = scratch("entries");
        let ok = file(&dir, "tally", 0o755);
        std::fs::create_dir(dir.join("folder")).unwrap();
        let cmd = |p: &Path| format!("{MARK}'{}' hook", p.display());
        let all = [cmd(&ok), cmd(&ok)];
        assert_eq!(harness_entry_health(&all, MARK), EntryHealth { ok: true, executables: vec![ok.display().to_string()], broken: 0, problem: None });
        let mixed = [cmd(&ok), cmd(&dir.join("folder")), "'".to_string()];
        let health = harness_entry_health(&mixed, MARK);
        assert_eq!((health.ok, health.broken, health.problem), (false, 2, Some("not-regular-file")));
        assert_eq!(health.executables.len(), 2, "an unparsed command names no program");
    }

    #[test]
    fn the_stable_entry_is_preferred_inside_a_bundle_and_only_when_it_runs() {
        let dir = scratch("bundle");
        let swift = dir.join("App/Contents/Helpers/swift");
        std::fs::create_dir_all(&swift).unwrap();
        let inner = file(&swift, "tally", 0o755);
        let own = std::fs::canonicalize(&inner).unwrap();
        let (raw, want) = (inner.display().to_string(), own.display().to_string());
        assert_eq!(choose_harness_executable(&raw).as_deref(), Some(want.as_str()), "no entry beside it");
        let entry = file(&dir.join("App/Contents/Helpers"), "tally", 0o644);
        assert_eq!(choose_harness_executable(&raw).as_deref(), Some(want.as_str()), "an entry that cannot run");
        std::fs::set_permissions(&entry, std::fs::Permissions::from_mode(0o755)).unwrap();
        let preferred = std::fs::canonicalize(&entry).unwrap().display().to_string();
        assert_eq!(choose_harness_executable(&raw), Some(preferred));
        assert_eq!(choose_harness_executable("relative/tally"), None);
    }

    #[test]
    fn quoted_and_bare_first_words() {
        let dir = scratch("words");
        let spaced = dir.join("with space");
        std::fs::create_dir(&spaced).unwrap();
        let tool = file(&spaced, "tally", 0o755);
        assert!(hook_entry_runnable(&format!("\"{}\" run", tool.display()), ""));
        assert!(!hook_entry_runnable(&format!("{} run", tool.display()), ""), "unquoted space splits the word");
        assert!(hook_entry_runnable("tally run", &format!("/nowhere:{}", spaced.display())));
        assert!(!hook_entry_runnable("tally run", "/nowhere:relative"));
    }
}
