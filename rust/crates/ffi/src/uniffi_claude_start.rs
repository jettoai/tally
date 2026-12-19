//! UniFFI surface of the Claude SessionStart channel (rust/crates/terminal-host/src/claude_start).
//!
//! The hook's side: Swift reads stdin and the two environment words and hands them over; nothing is
//! decided here or there beyond the answer word, and the hook prints nothing whatever it is.
//!
//! The supervisor's side: one `FfiLaunchIdentity` per spawn. Swift hands it the kernel facts it already
//! has (the child's pid, the status line's sidecar as it is now, the plan it is about to run) and acts
//! on the answer; which conversation the window is in, whether a plan may still run and what is held
//! are decided in Rust only.
use std::sync::Arc;
use tally_terminal_host::claude_start::binding::Adoption;
use tally_terminal_host::claude_start::current::{self, Projection};
use tally_terminal_host::claude_start::intent::{Intent, Kind, Verdict, Voided};
use tally_terminal_host::claude_start::peer::Stamp;
use tally_terminal_host::claude_start::reporter::{run, Outcome};
use tally_terminal_host::claude_start::{LaunchIdentity, Prepare, Statusline};

/// Sends one SessionStart hook input to the supervisor's socket. Returns `accepted`, `rejected`,
/// `unreachable`, `not_session_start` or `bad_input`.
#[uniffi::export]
pub fn claude_session_hook_report(input: Vec<u8>, nonce: String, socket: String) -> String {
    match run(&input, &nonce, &socket) {
        Outcome::Accepted => "accepted",
        Outcome::Rejected => "rejected",
        Outcome::Unreachable => "unreachable",
        Outcome::NotSessionStart => "not_session_start",
        Outcome::BadInput => "bad_input",
    }
    .into()
}

#[derive(uniffi::Record)]
pub struct FfiEnvPair {
    pub name: String,
    pub value: String,
}

#[derive(uniffi::Record)]
pub struct FfiClaudePrepared {
    /// None when the channel could not be made: spawn with `args` (the originals) and expect no extra evidence.
    pub identity: Option<Arc<FfiLaunchIdentity>>,
    pub args: Vec<String>,
    pub env: Vec<FfiEnvPair>,
    /// Why the settings were left alone, when they were.
    pub skipped: Option<String>,
    pub error: Option<String>,
}

/// What the status line says about the window right now: its full id and transcript path.
#[derive(uniffi::Record)]
pub struct FfiStatusline {
    pub id: String,
    pub path: String,
}

#[derive(uniffi::Enum)]
pub enum FfiAdoption {
    NoChange,
    /// `transition`, `conflict`, `ambiguous`, `lost`, `replaced` or `unknown_source`.
    Hold { reason: String, revision: u64 },
    /// `evidence` is `session_start` or `statusline`.
    Bind { id: String, path: String, evidence: String, revision: u64 },
}

/// A plan: `kind` is `request`, `cap` or `fresh`.
#[derive(uniffi::Record)]
pub struct FfiIntent {
    pub kind: String,
    pub id: String,
    pub revision: u64,
    pub token: u64,
}

#[derive(uniffi::Enum)]
pub enum FfiVerdict {
    Apply,
    Wait,
    Replan,
    Cancel { reason: String },
}

/// What moving to another conversation took away: the requests asked in the old one (by the epoch of the
/// request judged; the caller removes a slot only while it still holds that epoch), and the wall seen there.
#[derive(uniffi::Record)]
pub struct FfiVoided {
    pub switch_epoch: Option<u64>,
    pub model_epoch: Option<u64>,
    pub cap: bool,
}

fn voided(v: Voided) -> FfiVoided {
    FfiVoided { switch_epoch: v.switch, model_epoch: v.model, cap: v.cap }
}

#[derive(uniffi::Record)]
pub struct FfiRecheck {
    pub verdict: FfiVerdict,
    pub adoption: FfiAdoption,
}

fn adoption(a: Adoption) -> FfiAdoption {
    match a {
        Adoption::NoChange => FfiAdoption::NoChange,
        Adoption::Hold { reason, revision } => FfiAdoption::Hold { reason: reason.word().into(), revision },
        Adoption::Bind { id, path, evidence, revision } => FfiAdoption::Bind { id, path, evidence: evidence.word().into(), revision },
    }
}

fn statusline(s: Option<FfiStatusline>) -> Option<Statusline> {
    s.map(|s| Statusline { id: s.id, path: s.path })
}

#[derive(uniffi::Object)]
pub struct FfiLaunchIdentity {
    inner: LaunchIdentity,
}

/// Opens this spawn's channel and rewrites the arguments for it. This process is the supervisor.
#[uniffi::export]
pub fn claude_launch_prepare(exe: String, base: String, cwd: String, config_home: String, max_between: u32, args: Vec<String>) -> FfiClaudePrepared {
    let failed = |why: String, args: Vec<String>| FfiClaudePrepared { identity: None, args, env: vec![], skipped: None, error: Some(why) };
    let Some(supervisor) = Stamp::of(std::process::id()) else { return failed("supervisor stamp unreadable".into(), args) };
    let p = Prepare { exe: &exe, supervisor, base: base.into(), max_between: max_between as usize, cwd: cwd.into(), config_home: config_home.into() };
    match LaunchIdentity::prepare(p, &args) {
        Ok((inner, spawn)) => FfiClaudePrepared {
            identity: Some(Arc::new(FfiLaunchIdentity { inner })),
            args: spawn.args,
            env: spawn.env.into_iter().map(|(name, value)| FfiEnvPair { name, value }).collect(),
            skipped: spawn.skipped.map(|s| format!("{s:?}")),
            error: None,
        },
        Err(e) => failed(format!("{e:?}"), args),
    }
}

#[uniffi::export]
impl FfiLaunchIdentity {
    /// The child exists. False when its kernel stamp cannot be read (nothing is then attributed to it).
    pub fn attach(&self, child_pid: u32) -> bool {
        Stamp::of(child_pid).map(|s| self.inner.attach(s)).is_some()
    }

    /// Takes what arrived and answers what changed: a conversation to bind, a hold that stands, or nothing.
    pub fn poll(&self, statusline_now: Option<FfiStatusline>) -> FfiAdoption {
        adoption(self.inner.poll(statusline(statusline_now).as_ref()))
    }

    /// The epochs of the switch and model requests on file: a request that just showed up is about the
    /// conversation the window is bound to right now.
    pub fn note_request(&self, switch_epoch: Option<u64>, model_epoch: Option<u64>) {
        self.inner.note_request(switch_epoch, model_epoch);
    }

    /// What a change of conversation took away since the last call (plan 6.1).
    pub fn take_voided(&self) -> FfiVoided {
        voided(self.inner.take_voided())
    }

    /// The window is about to be replaced by an empty one: every request asked in it goes with it.
    pub fn leave_conversation(&self) -> FfiVoided {
        voided(self.inner.leave_conversation())
    }

    /// The same look right before the child is stopped, and whether the plan may still run.
    pub fn recheck(&self, statusline_now: Option<FfiStatusline>, planned: FfiIntent, latest_token: u64, cap_active: bool, switch_epoch: Option<u64>, model_epoch: Option<u64>) -> FfiRecheck {
        let kind = match planned.kind.as_str() { "cap" => Kind::Cap, "fresh" => Kind::Fresh, _ => Kind::Request };
        let intent = Intent { kind, id: planned.id, revision: planned.revision, token: planned.token };
        let r = self.inner.recheck(statusline(statusline_now).as_ref(), &intent, latest_token, cap_active, [switch_epoch, model_epoch]);
        let verdict = match r.verdict {
            Verdict::Apply => FfiVerdict::Apply,
            Verdict::Wait => FfiVerdict::Wait,
            Verdict::Replan => FfiVerdict::Replan,
            Verdict::Cancel(reason) => FfiVerdict::Cancel { reason: reason.into() },
        };
        FfiRecheck { verdict, adoption: adoption(r.adoption) }
    }

    /// The window may be in a conversation nobody has confirmed: `FfiResumeFacts.identityBlocked`.
    pub fn blocked(&self) -> bool {
        self.inner.blocked()
    }

    /// Publishes the current answer (verified, or held) for other readers: `<supervisor pid>.claude-current-v1`
    /// in `dir`. False when the file could not be written.
    pub fn publish(&self, dir: String) -> bool {
        self.inner.publish(std::path::Path::new(&dir)).is_ok()
    }

    /// Stops serving, removes the socket and its folder, and takes any published record away.
    pub fn close(&self) {
        self.inner.close();
    }
}

/// What a supervisor published about its window (`claude-current-v1`), for readers outside it.
#[derive(uniffi::Enum)]
pub enum FfiCurrent {
    /// Nothing published, or not by this supervisor: the reader keeps its own way of knowing.
    Absent,
    /// The window is in doubt: use no older answer either.
    Held,
    Verified { id: String, path: String },
}

/// What supervisor `supervisor_pid` published in `dir`, if that process is still the one that wrote it.
#[uniffi::export]
pub fn claude_current_read(dir: String, supervisor_pid: u32) -> FfiCurrent {
    let Some(supervisor) = Stamp::of(supervisor_pid) else { return FfiCurrent::Absent };
    match current::read(std::path::Path::new(&dir), &supervisor) {
        Projection::Absent => FfiCurrent::Absent,
        Projection::Held { .. } => FfiCurrent::Held,
        Projection::Verified { id, path, .. } => FfiCurrent::Verified { id, path },
    }
}

/// Local state and the borrowed listener descriptor for a hot exec. The descriptor belongs
/// to the original identity until exec; a failed exec must call thawLive().
#[derive(uniffi::Record)]
pub struct FfiClaudeLiveSnapshot {
    pub bytes: Vec<u8>,
    pub fd: i32,
}

#[uniffi::export]
impl FfiLaunchIdentity {
    pub fn freeze_live(&self) -> Option<FfiClaudeLiveSnapshot> {
        self.inner.freeze_live().ok().map(|(bytes, fd)| FfiClaudeLiveSnapshot { bytes, fd })
    }
    pub fn thaw_live(&self) -> bool { self.inner.thaw_live() }
}

#[uniffi::export]
pub fn claude_launch_validate_live(bytes: Vec<u8>) -> bool {
    LaunchIdentity::validate_live(&bytes)
}

#[uniffi::export]
pub fn claude_launch_restore_live(bytes: Vec<u8>, fd: i32) -> Option<Arc<FfiLaunchIdentity>> {
    // SAFETY: the core duplicates the supplied descriptor and checks the supervisor stamp.
    unsafe { LaunchIdentity::restore_live(&bytes, fd) }.ok().map(|inner| Arc::new(FfiLaunchIdentity { inner }))
}
