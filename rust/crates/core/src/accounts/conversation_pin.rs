//! The account a person moved a conversation to, kept so the SAME conversation goes back there
//! whichever supervisor, launcher or process opens it next (jettoai/tally#29).
//!
//! `~/.tally/conversation-pins/`, one private file per (provider, canonical directory, full
//! transcript id). Nothing else is part of the key: a `/clear`, a fork, a new conversation, another
//! directory or another provider is a different key and inherits nothing. The directory's
//! last-conversation pointer is NOT a pin (it records the account last WATCHED, and a launcher
//! still runs the quota checks on it); only a move the person asked for writes here.
//!
//! The account is kept as its id PLUS a digest of who its home was signed in as when the pin was
//! written (`login_claim`: uuid first, address only when a uuid is missing). An id is a config
//! home's name, so a removed home that is logged in again as somebody else carries the same id; the
//! digest is what refuses to give that conversation to the new login. Only positive evidence
//! (`Displaced`) invalidates: a state file that cannot be read keeps the pin.
//!
//! `requests` are the switch requests whose pin this file already holds, so a supervisor that is
//! killed after the pin is durable and before the request is consumed can tell the request is
//! served instead of replaying it.

use super::login_claim::{self, Identity, Standing};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, PartialEq, Eq)]
pub struct Error(pub String);

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error(e.to_string())
    }
}

pub(super) fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// A provider name, an id or an account part that is safe as a file-name component.
pub(super) fn plain(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
}

/// Temp file beside `target`, then rename over it; owner-only.
pub(super) fn write_private_atomic(target: &Path, bytes: &[u8]) -> Result<(), Error> {
    use std::io::Write;
    let dir = target.parent().ok_or_else(|| Error("no parent directory".into()))?;
    let unique = format!("{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos()));
    let tmp = dir.join(format!(".tmp-{unique}"));
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut f = options.create_new(true).write(true).open(&tmp)?;
    let done = f.write_all(bytes).and_then(|()| f.sync_all()).and_then(|()| std::fs::rename(&tmp, target));
    if let Err(e) = done {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

pub const MAX_PINS: usize = 256;
const MAX_REQUESTS: usize = 8;

pub fn dir(home: &Path) -> PathBuf {
    home.join(".tally").join("conversation-pins")
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Pin {
    pub version: u32,
    pub provider: String,
    /// Canonical directory.
    pub cwd: String,
    pub conversation: String,
    pub account: String,
    /// sha256 hex of who the home was signed in as; absent when nothing could be read then.
    #[serde(default)]
    pub identity_uuid: Option<String>,
    #[serde(default)]
    pub identity_email: Option<String>,
    pub revision: u64,
    pub requests: Vec<String>,
    #[serde(default)]
    pub updated_ms: u64,
}

pub(super) fn canonical(cwd: &str) -> String {
    std::fs::canonicalize(cwd).ok().and_then(|p| p.to_str().map(String::from)).unwrap_or_else(|| cwd.to_string())
}

/// FNV-1a: a stable file-name component for a path of any length (the file itself holds the path
/// and `load` compares it, so a collision can only miss, never cross two directories).
fn fnv(text: &str) -> u64 {
    text.bytes().fold(0xcbf29ce484222325, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100000001b3))
}

pub(super) fn file(dir: &Path, provider: &str, cwd: &str, conversation: &str) -> Option<PathBuf> {
    (plain(provider) && plain(conversation)).then(|| dir.join(format!("{provider}-{:016x}-{conversation}.json", fnv(&canonical(cwd)))))
}

fn read(path: &Path) -> Option<Pin> {
    let p: Pin = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    (p.version == 1).then_some(p)
}

/// What the store says about one conversation: nothing kept, a pin, or a file that is there and
/// cannot be used (cannot be read, is not a pin of this version, or names another key). The third
/// is not "nothing": the caller says so instead of choosing an account as if there were no pin.
#[derive(Debug, PartialEq, Eq)]
pub enum Lookup {
    Absent,
    Found(Pin),
    Unreadable,
}

pub fn lookup(dir: &Path, provider: &str, cwd: &str, conversation: &str) -> Lookup {
    let Some(path) = file(dir, provider, cwd, conversation) else { return Lookup::Absent };
    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Lookup::Absent,
        Err(_) => return Lookup::Unreadable,
    };
    match serde_json::from_slice::<Pin>(&bytes) {
        Ok(p) if p.version == 1 && p.provider == provider && p.cwd == canonical(cwd) && p.conversation == conversation => Lookup::Found(p),
        _ => Lookup::Unreadable,
    }
}

pub fn load(dir: &Path, provider: &str, cwd: &str, conversation: &str) -> Option<Pin> {
    match lookup(dir, provider, cwd, conversation) {
        Lookup::Found(p) => Some(p),
        _ => None,
    }
}

pub(super) fn identity_of(state_file: Option<&Path>) -> Option<Identity> {
    let bytes = std::fs::read(state_file?).ok()?;
    login_claim::digest(&login_claim::identity_in_state_file(&bytes))
}

/// Make `account` the pin of the conversation, durably, and remember `request` as served by it.
/// Writing what the file already says (same account, same identity, request already listed) changes
/// nothing, so a retry does not move the revision.
pub fn save(dir: &Path, provider: &str, cwd: &str, conversation: &str, account: &str, state_file: Option<&Path>, request: &str) -> Result<Pin, Error> {
    save_over(dir, provider, cwd, conversation, account, state_file, request, load(dir, provider, cwd, conversation))
}

/// `save` over the pin `old` the caller already read.
#[allow(clippy::too_many_arguments)]
fn save_over(dir: &Path, provider: &str, cwd: &str, conversation: &str, account: &str, state_file: Option<&Path>, request: &str, old: Option<Pin>) -> Result<Pin, Error> {
    let path = file(dir, provider, cwd, conversation).ok_or_else(|| Error("conversation cannot be a pin key".into()))?;
    if account.is_empty() || request.is_empty() {
        return Err(Error("a pin needs an account and a request".into()));
    }
    let identity = identity_of(state_file);
    let (uuid, email) = identity.map_or((None, None), |i| (i.uuid, i.email));
    if let Some(old) = &old {
        if old.account == account && old.identity_uuid == uuid && old.identity_email == email && old.requests.iter().any(|r| r == request) {
            return Ok(old.clone());
        }
    }
    let mut requests = old.as_ref().map(|o| o.requests.clone()).unwrap_or_default();
    requests.retain(|r| r != request);
    requests.push(request.into());
    requests.drain(..requests.len().saturating_sub(MAX_REQUESTS));
    let next = Pin {
        version: 1,
        provider: provider.into(),
        cwd: canonical(cwd),
        conversation: conversation.into(),
        account: account.into(),
        identity_uuid: uuid,
        identity_email: email,
        revision: old.map_or(1, |o| o.revision + 1),
        requests,
        updated_ms: now_ms(),
    };
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
    prune(dir, &path);
    write_pin(&path, &next)?;
    Ok(next)
}

/// A pin as it is kept on disk: its JSON and a newline.
fn write_pin(path: &Path, pin: &Pin) -> Result<(), Error> {
    let mut bytes = serde_json::to_vec(pin).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(path, &bytes)
}

/// Room for one more: the least recently written other pins go first.
fn prune(dir: &Path, keep: &Path) {
    let mut all: Vec<(u64, PathBuf)> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p != keep && p.extension().is_some_and(|x| x == "json"))
        .filter_map(|p| read(&p).map(|e| (e.updated_ms, p)))
        .collect();
    all.sort();
    for (_, gone) in all.iter().take((all.len() + 1).saturating_sub(MAX_PINS)) {
        let _ = std::fs::remove_file(gone);
    }
}

/// Whether there was one to remove. A pin that cannot be removed is reported, never ignored.
pub fn clear(dir: &Path, provider: &str, cwd: &str, conversation: &str) -> Result<bool, Error> {
    let Some(path) = file(dir, provider, cwd, conversation) else { return Ok(false) };
    match std::fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}

/// Whether some pin in this directory already holds `request`.
pub fn has_request(dir: &Path, provider: &str, cwd: &str, request: &str) -> bool {
    let cwd = canonical(cwd);
    std::fs::read_dir(dir).into_iter().flatten().flatten().filter_map(|e| read(&e.path())).any(|p| p.provider == provider && p.cwd == cwd && p.requests.iter().any(|r| r == request))
}

/// What the snapshot and the disk say about the pinned account, read by the caller.
pub struct Listing<'a> {
    pub in_snapshot: bool,
    pub home_on_disk: bool,
    /// Listed with no launch home: the login is gone, the account is not.
    pub signed_out: bool,
    pub state_file: Option<&'a Path>,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Verdict {
    /// Still that account.
    Use,
    /// The account left the fleet and its home is gone: the pin is dropped.
    Gone,
    /// The home now says it is somebody else: the pin is dropped, never given to the new login.
    Displaced,
    /// Listed but logged out: the pin is kept and the launch refuses.
    SignedOut,
    /// Not in this snapshot though its home is on disk: kept, and the launch refuses.
    Unlisted,
}

/// What `listing` says about whoever `claim` was written for; deletes nothing.
pub(super) fn verdict_of(claim: &Identity, listing: &Listing) -> Verdict {
    if !listing.in_snapshot {
        if listing.home_on_disk { Verdict::Unlisted } else { Verdict::Gone }
    } else if listing.signed_out {
        Verdict::SignedOut
    } else {
        let now = identity_of(listing.state_file).unwrap_or_default();
        if login_claim::standing(claim, &now) == Standing::Displaced { Verdict::Displaced } else { Verdict::Use }
    }
}

/// Judge the pin against `listing`; a pin that can never apply again is deleted here.
pub fn judge(dir: &Path, pin: &Pin, listing: &Listing) -> Verdict {
    let claim = Identity { uuid: pin.identity_uuid.clone(), email: pin.identity_email.clone() };
    let verdict = verdict_of(&claim, listing);
    if matches!(verdict, Verdict::Gone | Verdict::Displaced) {
        let _ = clear(dir, &pin.provider, &pin.cwd, &pin.conversation);
    }
    verdict
}

/// What one pre-move write left behind: the pin that stood before it (`None` when there was none)
/// and which version this write published, `(revision, updated_ms)`. A later write by anybody
/// changes that pair, so it tells "still mine" from "somebody wrote after me".
#[derive(Debug, PartialEq, Eq, Clone)]
pub struct HandoffPinWrite {
    pub provider: String,
    pub cwd: String,
    pub conversation: String,
    pub previous: Option<Pin>,
    pub written_revision: u64,
    pub written_updated_ms: u64,
}

/// `save` for a write that may be taken back after the move: reads the pin it replaces first (a file
/// that is there and cannot be read is an error, never "no pin") and returns what `withdraw_if_not_carried`
/// needs. `Ok(None)` when the request was already served (nothing written, nothing to take back).
pub fn save_for_handoff(dir: &Path, provider: &str, cwd: &str, conversation: &str, account: &str, state_file: Option<&Path>, request: &str) -> Result<Option<HandoffPinWrite>, Error> {
    let previous = match lookup(dir, provider, cwd, conversation) {
        Lookup::Found(p) => Some(p),
        Lookup::Absent => None,
        Lookup::Unreadable => return Err(Error("the saved pin of this conversation cannot be read".into())),
    };
    let next = save_over(dir, provider, cwd, conversation, account, state_file, request, previous.clone())?;
    if previous.as_ref().is_some_and(|p| p.revision == next.revision) {
        return Ok(None);
    }
    Ok(Some(HandoffPinWrite { provider: provider.into(), cwd: cwd.into(), conversation: conversation.into(), previous, written_revision: next.revision, written_updated_ms: next.updated_ms }))
}

/// A pin is written for the conversation the window holds BEFORE a move; once the move has settled
/// which conversation it really carried, that write is taken back when it was another one (the
/// move forked, opened an empty window, or a `/clear` changed the id), so the original conversation is
/// not left pinned to an account it never went to. `after` unknown keeps it: no evidence either way.
/// Taking back means putting the whole earlier pin back (nothing when there was none), and only while
/// the file is still the version this write published: a pin somebody wrote since, or a file that is
/// gone, is left alone. Whether anything was changed.
pub fn withdraw_if_not_carried(dir: &Path, write: &HandoffPinWrite, after: Option<&str>, opened_other: bool) -> Result<bool, Error> {
    if !(opened_other || after.is_some_and(|a| a != write.conversation)) {
        return Ok(false);
    }
    let mine = match lookup(dir, &write.provider, &write.cwd, &write.conversation) {
        Lookup::Found(p) => p.revision == write.written_revision && p.updated_ms == write.written_updated_ms,
        Lookup::Absent => false,
        Lookup::Unreadable => return Err(Error("the saved pin of this conversation cannot be read".into())),
    };
    if !mine {
        return Ok(false);
    }
    let Some(previous) = &write.previous else { return clear(dir, &write.provider, &write.cwd, &write.conversation) };
    let path = file(dir, &write.provider, &write.cwd, &write.conversation).ok_or_else(|| Error("conversation cannot be a pin key".into()))?;
    write_pin(&path, previous)?;
    Ok(true)
}
