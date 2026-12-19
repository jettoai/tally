//! Taking Tally's session-status hooks out of Codex `hooks.json` files: a port of
//! `CodexSessionHooks.remove(root:)` (Tally/Core/CodexSessionHooks.swift). The receipt
//! `<root>/codex-session-hooks.json` lists the files; a group equal to ours is dropped, anything
//! else in the file stays. The receipt goes last, so a failure leaves the retry list in place.
use super::harness_io::{flock, write_atomic, LOCK_EX, LOCK_NB};
use super::owned_files::{file_data, path_settled, Outcome};
use super::settings_hooks::dict_array;
use crate::json::foundation::{write, Style};
use crate::json::value::{Json, NumKind, Number};
use crate::json::scan::parse_foundation;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

const EVENTS: [&str; 3] = ["SessionStart", "UserPromptSubmit", "PermissionRequest"];

#[derive(Debug)]
pub enum Error {
    InvalidDocument,
    InvalidHooksObject,
    /// An event holds something other than a list of groups; the receipt stays.
    InvalidEventRemovalPending,
    CannotLock,
    /// A non-waiting lock is held by another process.
    Busy,
    /// Anything Foundation would have thrown: unreadable bytes, bad JSON, a bad receipt.
    Foundation,
    /// A value the Foundation writer was not measured for (BLINDSPOTS.md).
    Unsupported,
}

/// The group `group(command:)` writes at install time.
fn our_group(command: &str) -> Json {
    let handler = Json::Object(vec![
        ("type".into(), Json::String("command".into())),
        ("command".into(), Json::String(command.into())),
        ("timeout".into(), Json::Number(Number::parse("5").expect("5 is a number"))),
    ]);
    Json::Object(vec![("matcher".into(), Json::String(String::new())), ("hooks".into(), Json::Array(vec![handler]))])
}

/// `NSDictionary.isEqual(to:)` as the Swift code uses it: deep equality where numbers compare by
/// value (`5` equals `5.0`).
fn same(a: &Json, b: &Json) -> bool {
    let number = |j: &Json| match j {
        Json::Number(n) => Some(match n.kind {
            NumKind::Int(i) => i as f64,
            NumKind::Float(f) => f,
        }),
        _ => None,
    };
    match (a, b) {
        (Json::Object(x), Json::Object(y)) => {
            x.len() == y.len() && x.iter().all(|(k, v)| b.get(k).is_some_and(|w| same(v, w)))
        }
        (Json::Array(x), Json::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same(p, q)),
        (Json::String(x), Json::String(y)) => x == y,
        (Json::Bool(x), Json::Bool(y)) => x == y,
        (Json::Null, Json::Null) => true,
        _ => matches!((number(a), number(b)), (Some(p), Some(q)) if p == q),
    }
}

/// What editing one hooks file came to: the bytes to write, and what the event slots held.
struct Edit {
    out: Vec<u8>,
    /// Groups equal to ours that were dropped.
    removed: usize,
    /// Groups left in our events that still run our command (not equal to ours: a copy somebody
    /// changed), so something of ours may be there.
    kept_copies: usize,
}

fn runs_command(group: &Json, command: &str) -> bool {
    group.get("hooks").and_then(dict_array).is_some_and(|hs| {
        hs.iter().any(|h| matches!(h.get("command"), Some(Json::String(c)) if c == command))
    })
}

/// Our groups out of one hooks file (the bytes already read), nothing written.
fn edit(bytes: &[u8], command: &str) -> Result<Edit, Error> {
    let ours = our_group(command);
    // Mutation: a group counts as ours when it merely runs our command (timeout ignored).
    let ours_like = |e: &Json| {
        if cfg!(feature = "mutant-loosegroup") {
            format!("{e:?}").contains(command)
        } else {
            same(e, &ours)
        }
    };
    let mut members = match parse_foundation(bytes).ok_or(Error::Foundation)? {
        Json::Object(m) => m,
        Json::Array(_) => return Err(Error::InvalidDocument),
        _ => return Err(Error::Foundation),
    };
    let hooks_at = members.iter().position(|(k, _)| k == "hooks");
    let mut hooks = match hooks_at.map(|i| &members[i].1) {
        None => Vec::new(),
        Some(Json::Object(h)) => h.clone(),
        Some(_) => return Err(Error::InvalidHooksObject),
    };
    let (mut removed, mut kept_copies) = (0, 0);
    for event in EVENTS {
        let at = hooks.iter().position(|(k, _)| k == event);
        let Some(at) = at else { continue };
        let Some(entries) = dict_array(&hooks[at].1) else { return Err(Error::InvalidEventRemovalPending) };
        let remaining: Vec<Json> = entries.iter().filter(|e| !ours_like(e)).cloned().collect();
        removed += entries.len() - remaining.len();
        kept_copies += remaining.iter().filter(|g| runs_command(g, command)).count();
        if remaining.is_empty() {
            hooks.remove(at);
        } else {
            hooks[at].1 = Json::Array(remaining);
        }
    }
    match hooks_at {
        Some(i) => members[i].1 = Json::Object(hooks),
        None => members.push(("hooks".into(), Json::Object(hooks))),
    }
    let out = write(&Json::Object(members), Style::PrettySerialization).map_err(|_| Error::Unsupported)?;
    Ok(Edit { out, removed, kept_copies })
}

/// Codex's own lock (`codex-session-hooks.lock` in the receipt folder), held until dropped.
pub struct Lock(#[allow(dead_code)] fs::File);

/// `wait` blocks the way `CodexSessionHooks.remove` does; without it a held lock is `Busy`, so a
/// caller that already holds an outer lock never sleeps on this one.
pub fn lock(root: &Path, wait: bool) -> Result<Lock, Error> {
    fs::create_dir_all(root).map_err(|_| Error::Foundation)?;
    let file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .open(root.join("codex-session-hooks.lock"))
        .map_err(|_| Error::CannotLock)?;
    // SAFETY: flock on a descriptor owned until the returned guard drops.
    if unsafe { flock(file.as_raw_fd(), if wait { LOCK_EX } else { LOCK_EX | LOCK_NB }) } != 0 {
        let busy = !wait && std::io::Error::last_os_error().kind() == std::io::ErrorKind::WouldBlock;
        return Err(if busy { Error::Busy } else { Error::CannotLock });
    }
    Ok(Lock(file))
}

/// The receipt's command and its paths as the receipt wrote them; None when there is no receipt.
fn read_receipt(root: &Path) -> Result<Option<(String, Vec<Json>)>, Error> {
    let receipt_file = root.join("codex-session-hooks.json");
    if !receipt_file.exists() {
        return Ok(None);
    }
    let receipt = parse_foundation(&fs::read(&receipt_file).map_err(|_| Error::Foundation)?).ok_or(Error::Foundation)?;
    match (receipt.get("command"), receipt.get("paths")) {
        (Some(Json::String(command)), Some(Json::Array(paths))) => Ok(Some((command.clone(), paths.clone()))),
        _ => Err(Error::Foundation),
    }
}

pub fn remove(root: &Path) -> Result<(), Error> {
    let _lock = lock(root, true)?;
    let Some((command, paths)) = read_receipt(root)? else { return Ok(()) };
    for path in &paths {
        let Json::String(path) = path else { return Err(Error::Foundation) };
        if !Path::new(path).exists() {
            continue;
        }
        let bytes = fs::read(path).map_err(|_| Error::Foundation)?;
        let out = edit(&bytes, &command)?.out;
        write_atomic(path, &out).map_err(|_| Error::Foundation)?;
    }
    fs::remove_file(root.join("codex-session-hooks.json")).map_err(|_| Error::Foundation)?;
    Ok(())
}

/// The receipt's command and every path it lists; None when there is no receipt. Read it under
/// `lock`, so the list cannot change before `settle`.
pub fn receipt(_lock: &Lock, root: &Path) -> Result<Option<(String, Vec<String>)>, Error> {
    let Some((command, paths)) = read_receipt(root)? else { return Ok(None) };
    let paths = paths.into_iter().map(|p| if let Json::String(s) = p { Ok(s) } else { Err(Error::Foundation) });
    Ok(Some((command, paths.collect::<Result<_, _>>()?)))
}

/// One hooks file, on its own: our groups out and nothing else touched. A file that is not there
/// is `Absent`; one that is unreadable or has the wrong shape is `Failed` and left as it is; one
/// that holds no group of ours is left alone too, `KeptForeign` when a changed copy of our group
/// is still in one of our events and `Absent` otherwise.
pub fn remove_path(_lock: &Lock, path: &Path, command: &str) -> Outcome<Error> {
    let bytes = match file_data(path) {
        Ok(Some(b)) => b,
        Ok(None) => return Outcome::Absent,
        Err(_) => return Outcome::Failed(Error::Foundation),
    };
    let edited = match edit(&bytes, command) {
        Ok(e) => e,
        Err(e) => return Outcome::Failed(e),
    };
    if edited.removed == 0 {
        return if edited.kept_copies > 0 { Outcome::KeptForeign } else { Outcome::Absent };
    }
    let Some(name) = path.to_str() else { return Outcome::Failed(Error::Foundation) };
    match write_atomic(name, &edited.out) {
        Ok(()) => Outcome::Removed,
        Err(_) => Outcome::Failed(Error::Foundation),
    }
}

/// Retires the old receipt, but only when every path it lists has a result and none of them
/// failed: a partial scope or a failure keeps it as the retry list. True when it is gone.
pub fn settle(_lock: &Lock, root: &Path, results: &[(&str, &Outcome<Error>)]) -> Result<bool, Error> {
    let Some((_, paths)) = read_receipt(root)? else { return Ok(true) };
    let done = |p: &Json| matches!(p, Json::String(p) if path_settled(results, p));
    if !paths.iter().all(done) {
        return Ok(false);
    }
    fs::remove_file(root.join("codex-session-hooks.json")).map_err(|_| Error::Foundation)?;
    Ok(true)
}
