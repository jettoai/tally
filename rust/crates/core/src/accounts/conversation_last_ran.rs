//! The account a conversation last RAN on, kept so a relaunch of the SAME conversation starts there
//! without ranking the fleet first (jettoai/tally#29, package C1).
//!
//! `~/.tally/conversation-pins/last-ran/`, one private file per (provider, canonical directory, full
//! transcript id) -- the key of a pin, in a directory of its own so the pin count, `--auto` and the
//! pin prune never touch it. Unlike a pin it is not a choice the person made: it is a fact the
//! supervisor observed, written ONLY when the child it runs has reported (status line, checked
//! against that child's pid and start time) that it is writing this conversation. A spawn that
//! succeeded, a guessed transcript and a plan are not evidence and never write here.
//!
//! `generation` is the kernel start time (microseconds) of the child that reported, so it orders
//! children across supervisors and across restarts of one; a late report from an older child is
//! `Stale` and changes nothing.
//!
//! Who may take the conversation back is decided here, in one order: `--account`, the conversation's
//! own pin, a project or app pin, a cap, then this record, and only then the ranking, which is a
//! closure the caller supplies so a test can count how often it ran.

use super::conversation_pin::{canonical, clear, file, identity_of, now_ms, verdict_of, write_private_atomic, Error, Listing, Verdict};
use super::eligibility::Eligibility;
use super::login_claim::Identity;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const MAX_LAST_RAN: usize = 1024;

pub fn dir(pins: &Path) -> PathBuf {
    pins.join("last-ran")
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct LastRan {
    pub version: u32,
    pub provider: String,
    pub cwd: String,
    pub conversation: String,
    pub account: String,
    /// sha256 hex of who the home was signed in as then; absent when nothing could be read.
    #[serde(default)]
    pub identity_uuid: Option<String>,
    #[serde(default)]
    pub identity_email: Option<String>,
    pub generation: u64,
    pub started_ms: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Lookup {
    Absent,
    Found(LastRan),
    /// A file is there and cannot be used: said, never treated as nothing.
    Unreadable,
}

pub fn lookup(pins: &Path, provider: &str, cwd: &str, conversation: &str) -> Lookup {
    let Some(path) = file(&dir(pins), provider, cwd, conversation) else { return Lookup::Absent };
    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Lookup::Absent,
        Err(_) => return Lookup::Unreadable,
    };
    match serde_json::from_slice::<LastRan>(&bytes) {
        Ok(r) if r.version == 1 && r.provider == provider && r.cwd == canonical(cwd) && r.conversation == conversation => Lookup::Found(r),
        _ => Lookup::Unreadable,
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Recorded {
    Written,
    /// The record already said exactly this.
    Unchanged,
    /// A child that started later already reported: this one is the late one.
    Stale,
}

/// What a report of `generation` does to the record `old` (pure): the one rule both this store and the
/// hand-off snapshot follow, so a late report from an older child is `Stale` in both.
pub fn judge_report(old: Option<&LastRan>, account: &str, uuid: &Option<String>, email: &Option<String>, generation: u64) -> Recorded {
    match old {
        Some(o) if o.generation > generation => Recorded::Stale,
        Some(o) if o.generation == generation && o.account == account && o.identity_uuid == *uuid && o.identity_email == *email => Recorded::Unchanged,
        _ => Recorded::Written,
    }
}

/// Remember that the child of `generation` ran `conversation` on `account`.
pub fn record(pins: &Path, provider: &str, cwd: &str, conversation: &str, account: &str, state_file: Option<&Path>, generation: u64) -> Result<Recorded, Error> {
    let d = dir(pins);
    let path = file(&d, provider, cwd, conversation).ok_or_else(|| Error("conversation cannot be a key".into()))?;
    if account.is_empty() || generation == 0 {
        return Err(Error("a record needs an account and a child generation".into()));
    }
    let (uuid, email) = identity_of(state_file).map_or((None, None), |i| (i.uuid, i.email));
    let old = match lookup(pins, provider, cwd, conversation) {
        Lookup::Found(old) => Some(old),
        _ => None,
    };
    match judge_report(old.as_ref(), account, &uuid, &email, generation) {
        Recorded::Written => {}
        other => return Ok(other),
    }
    let next = LastRan {
        version: 1,
        provider: provider.into(),
        cwd: canonical(cwd),
        conversation: conversation.into(),
        account: account.into(),
        identity_uuid: uuid,
        identity_email: email,
        generation,
        started_ms: now_ms(),
    };
    std::fs::create_dir_all(&d)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(pins, std::fs::Permissions::from_mode(0o700))?;
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700))?;
    }
    prune(&d, &path);
    let mut bytes = serde_json::to_vec(&next).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&path, &bytes)?;
    Ok(Recorded::Written)
}

/// Room for one more: the oldest other records go first.
fn prune(d: &Path, keep: &Path) {
    let mut all: Vec<(u64, PathBuf)> = std::fs::read_dir(d)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p != keep && p.extension().is_some_and(|x| x == "json"))
        .filter_map(|p| serde_json::from_slice::<LastRan>(&std::fs::read(&p).ok()?).ok().map(|r| (r.started_ms, p)))
        .collect();
    all.sort();
    for (_, gone) in all.iter().take((all.len() + 1).saturating_sub(MAX_LAST_RAN)) {
        let _ = std::fs::remove_file(gone);
    }
}

/// Drop the record (an unmanaged launch that ran the conversation somewhere unobserved makes it a
/// guess). Whether there was one.
pub fn forget(pins: &Path, provider: &str, cwd: &str, conversation: &str) -> Result<bool, Error> {
    clear(&dir(pins), provider, cwd, conversation)
}

/// The layer above this one that already decided the launch, highest first. The caller says which,
/// because it holds what each of them needs (an account name, a pin, a profile, a cap reading).
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Higher {
    None,
    AccountFlag,
    ConversationPin,
    ProjectPin,
    Cap,
}

/// What the snapshot and the disk say about the recorded account, read by the caller.
pub struct Account<'a> {
    pub listing: Listing<'a>,
    pub eligibility: Eligibility,
    /// Out of room for this launch (quarantined, spent, under its owner's reserve).
    pub capped: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Why {
    Revoked(Eligibility),
    /// Not in this snapshot though its home is on disk.
    Unlisted,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Choice {
    /// A layer above decided: nothing here was read.
    Higher(Higher),
    /// Start on this account, no ranking.
    Account(String),
    /// The conversation's account cannot take it now: the launch stops and says why.
    Refused { account: String, why: Why },
    /// The account left or its home is now somebody else's: the record was removed, rank.
    Dropped(String),
    /// The account is out of room: the cap decides, rank.
    Capped(String),
    /// Nothing kept for this conversation (or not a known resume): rank.
    Unknown,
}

/// The whole order below `--account`. `facts` is asked once, and only when a record names an account.
pub fn choose<'a>(pins: &Path, provider: &str, cwd: &str, conversation: Option<&str>, higher: Higher, facts: impl FnOnce(&str) -> Account<'a>) -> Choice {
    if higher != Higher::None {
        return Choice::Higher(higher);
    }
    let Some(conversation) = conversation else { return Choice::Unknown };
    let Lookup::Found(r) = lookup(pins, provider, cwd, conversation) else { return Choice::Unknown };
    let a = facts(&r.account);
    if matches!(a.eligibility, Eligibility::Removing | Eligibility::Disabled | Eligibility::SignedOut | Eligibility::NoSubscription) {
        return Choice::Refused { account: r.account, why: Why::Revoked(a.eligibility) };
    }
    let claim = Identity { uuid: r.identity_uuid.clone(), email: r.identity_email.clone() };
    match verdict_of(&claim, &a.listing) {
        Verdict::Gone | Verdict::Displaced => {
            let _ = forget(pins, provider, cwd, conversation);
            Choice::Dropped(r.account)
        }
        Verdict::Unlisted => Choice::Refused { account: r.account, why: Why::Unlisted },
        Verdict::SignedOut => Choice::Refused { account: r.account, why: Why::Revoked(Eligibility::SignedOut) },
        Verdict::Use if a.eligibility != Eligibility::Eligible => Choice::Refused { account: r.account, why: Why::Revoked(a.eligibility) },
        Verdict::Use if a.capped => Choice::Capped(r.account),
        Verdict::Use => Choice::Account(r.account),
    }
}

/// `choose`, then the ranking only when nothing above decided or allowed it: `Err` carries a refusal,
/// `Ok(None)` is "rank found nobody". `rank` runs at most once and never when a layer settled it.
pub fn resume_account<'a>(pins: &Path, provider: &str, cwd: &str, conversation: Option<&str>, higher: Higher, facts: impl FnOnce(&str) -> Account<'a>, rank: impl FnOnce() -> Option<String>) -> Result<Resumed, Choice> {
    match choose(pins, provider, cwd, conversation, higher, facts) {
        Choice::Higher(h) => Ok(Resumed::Higher(h)),
        Choice::Account(id) => Ok(Resumed::LastRan(id)),
        c @ Choice::Refused { .. } => Err(c),
        Choice::Dropped(_) | Choice::Capped(_) | Choice::Unknown => Ok(Resumed::Ranked(rank())),
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Resumed {
    Higher(Higher),
    LastRan(String),
    Ranked(Option<String>),
}
