//! Claude Code reports its own conversation: one SessionStart command hook, injected into ONE spawn,
//! tells the supervisor the full id and the transcript path through a private socket. This is the
//! evidence a window has when no status line is installed. The settings rewrite, the channel, the
//! kernel checks on the sender and the file checks come first (`settings`, `channel`, `peer`,
//! `transcript`); `LaunchIdentity` then turns what arrives, together with the status line's own report,
//! into one answer (`binding`), asks again before anything planned is done (`intent`) and publishes the
//! verified result (`current`).
//!
//! One `LaunchIdentity` per spawn: a new nonce and socket every time, so a late report of an older
//! child cannot be read as the current one's.

pub mod binding;
pub mod channel;
pub mod current;
pub mod intent;
pub mod json_insert;
pub mod peer;
pub mod reporter;
pub mod settings;
pub mod transcript;

use crate::Error;
use binding::{Adoption, Binding, Claim, Report, Source};
use channel::{Channel, Config, Packet};
use intent::{judge, Asked, Intent, Verdict, Voided, World};
use peer::{standing, Stamp, Standing};
use std::path::{Path, PathBuf};
use serde::{Serialize, Deserialize};
use std::sync::Mutex;
use transcript::{check, file_state, id_ok, path_ok};

pub const NONCE_ENV: &str = "TALLY_CLAUDE_LAUNCH_NONCE";
pub const SOCKET_ENV: &str = "TALLY_CLAUDE_HOOK_SOCKET";

/// What a spawn needs from `prepare`.
pub struct Spawn {
    /// The arguments to start Claude Code with (the originals when nothing was injected).
    pub args: Vec<String>,
    /// Environment to add to the child.
    pub env: Vec<(String, String)>,
    /// Why the settings were left alone, when they were.
    pub skipped: Option<settings::Skip>,
}

/// A report that came from this spawn's own child.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub seq: u64,
    pub packet: Packet,
    /// `[reporter, ..., child, supervisor]` as the kernel showed it (for evidence lines).
    pub chain: Vec<Stamp>,
}

/// What the status line says about the window: its full id and transcript path, as the sidecar holds them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Statusline {
    pub id: String,
    pub path: String,
}

/// The answer of `recheck`: whether the plan may still be done, and what the identity is after looking again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Recheck {
    pub verdict: Verdict,
    pub adoption: Adoption,
}

pub struct LaunchIdentity {
    supervisor: Stamp,
    /// None once closed.
    channel: Mutex<Option<Channel>>,
    socket: PathBuf,
    child: Mutex<Option<Stamp>>,
    /// Reports taken from the channel that wait for the child to be known.
    held: Mutex<Vec<channel::Received>>,
    max_between: usize,
    foreign: Mutex<u64>,
    cwd: PathBuf,
    config_home: PathBuf,
    binding: Mutex<Binding>,
    lost_seen: Mutex<u64>,
    /// What the requests on file were asked about, the last conversation bound, and what a change of conversation took away since `take_voided`.
    asked: Mutex<Asked>,
    last_bound: Mutex<Option<String>>,
    voided: Mutex<Voided>,
    /// Where `publish` last wrote, so `close` can take it away.
    published: Mutex<Option<PathBuf>>,
}

#[derive(Serialize, Deserialize)]
struct LiveSnapshot {
    format: u32,
    supervisor: Stamp,
    channel: channel::ChannelSnapshot,
    socket: PathBuf,
    child: Option<Stamp>,
    held: Vec<channel::Received>,
    max_between: usize,
    foreign: u64,
    cwd: PathBuf,
    config_home: PathBuf,
    binding: Binding,
    lost_seen: u64,
    asked: Asked,
    last_bound: Option<String>,
    voided: Voided,
    published: Option<PathBuf>,
}

pub struct Prepare<'a> {
    /// This tally's own executable, which is both what the hook runs and the only reporter accepted.
    pub exe: &'a str,
    pub supervisor: Stamp,
    /// Where the socket folder goes.
    pub base: PathBuf,
    /// The most processes allowed between the reporter and the child (measured, not guessed).
    pub max_between: usize,
    /// The folder this spawn starts Claude in: the cwd a report must carry.
    pub cwd: PathBuf,
    /// The account's config home this spawn runs under: the transcript must live below it.
    pub config_home: PathBuf,
}

impl LaunchIdentity {
    pub fn prepare(p: Prepare, args: &[String]) -> Result<(LaunchIdentity, Spawn), Error> {
        let nonce = crate::random_hex(32)?;
        let channel = Channel::open(Config { nonce: nonce.clone(), supervisor: p.supervisor.clone(), reporter_exe: PathBuf::from(p.exe), base: p.base })?;
        let (args, skipped) = match settings::inject(args, &settings::hook_command(p.exe)) {
            settings::Injection::Injected(a) => (a, None),
            settings::Injection::Skipped(s) => (args.to_vec(), Some(s)),
        };
        let socket = channel.path.clone();
        let env = vec![(NONCE_ENV.to_string(), nonce), (SOCKET_ENV.to_string(), socket.display().to_string())];
        let me = LaunchIdentity {
            supervisor: p.supervisor,
            channel: Mutex::new(Some(channel)),
            socket,
            child: Mutex::new(None),
            held: Mutex::new(vec![]),
            max_between: p.max_between,
            foreign: Mutex::new(0),
            cwd: p.cwd,
            config_home: p.config_home,
            binding: Mutex::new(Binding::new()),
            lost_seen: Mutex::new(0),
            asked: Mutex::new(Asked::default()),
            last_bound: Mutex::new(None),
            voided: Mutex::new(Voided::default()),
            published: Mutex::new(None),
        };
        Ok((me, Spawn { args, env, skipped }))
    }

    /// Pause after the active request finishes, retaining the listener and the queued reports.
    /// The caller must resume on any failed exec. The raw fd remains owned by this object.
    pub fn freeze_live(&self) -> Result<(Vec<u8>, i32), Error> {
        let mut channel = self.channel.lock().unwrap();
        let ch = channel.as_mut().ok_or_else(|| Error("launch channel closed".into()))?;
        let snapshot = ch.freeze()?;
        let fd = ch.fd();
        let snapshot = LiveSnapshot { format: 1, supervisor: self.supervisor.clone(), channel: snapshot,
            socket: self.socket.clone(), child: self.child.lock().unwrap().clone(), held: self.held.lock().unwrap().clone(),
            max_between: self.max_between, foreign: *self.foreign.lock().unwrap(), cwd: self.cwd.clone(),
            config_home: self.config_home.clone(), binding: std::mem::take(&mut *self.binding.lock().unwrap()),
            lost_seen: *self.lost_seen.lock().unwrap(), asked: std::mem::take(&mut *self.asked.lock().unwrap()),
            last_bound: self.last_bound.lock().unwrap().clone(), voided: *self.voided.lock().unwrap(),
            published: self.published.lock().unwrap().clone() };
        let bytes = serde_json::to_vec(&snapshot).map_err(|e| Error(e.to_string()));
        // Keep the old process fully usable when validation or exec fails.
        *self.binding.lock().unwrap() = snapshot.binding;
        *self.asked.lock().unwrap() = snapshot.asked;
        match bytes { Ok(bytes) => Ok((bytes, fd)), Err(e) => { let _ = ch.resume(true); Err(e) } }
    }
    pub fn thaw_live(&self) -> bool {
        self.channel.lock().unwrap().as_mut().is_some_and(|c| c.resume(true).is_ok())
    }
    pub fn validate_live(bytes: &[u8]) -> bool {
        serde_json::from_slice::<LiveSnapshot>(bytes).is_ok_and(|s| {
            s.format == 1 && s.child.is_some() && s.channel.matches(&s.socket, &s.supervisor)
        })
    }
    /// The caller verifies the descriptor and ownership before using this trusted local snapshot.
    pub unsafe fn restore_live(bytes: &[u8], fd: i32) -> Result<Self, Error> {
        let s: LiveSnapshot = serde_json::from_slice(bytes).map_err(|e| Error(e.to_string()))?;
        if s.format != 1 || !s.channel.matches(&s.socket, &s.supervisor)
            || !s.child.as_ref().is_some_and(|c| {
                Stamp::of(c.pid).as_ref() == Some(c) || crate::proc_tty::pending_child_exit(c.pid)
            })
            || Stamp::of(std::process::id()) != Some(s.supervisor.clone()) {
            return Err(Error("invalid live launch identity".into()));
        }
        let channel = channel::Channel::restore(s.channel, fd)?;
        Ok(Self { supervisor: s.supervisor, channel: Mutex::new(Some(channel)), socket: s.socket,
            child: Mutex::new(s.child), held: Mutex::new(s.held), max_between: s.max_between,
            foreign: Mutex::new(s.foreign), cwd: s.cwd, config_home: s.config_home, binding: Mutex::new(s.binding),
            lost_seen: Mutex::new(s.lost_seen), asked: Mutex::new(s.asked), last_bound: Mutex::new(s.last_bound),
            voided: Mutex::new(s.voided), published: Mutex::new(s.published) })
    }

    /// The child exists: reports that arrived before this moment are judged from now on.
    pub fn attach(&self, child: Stamp) {
        *self.child.lock().unwrap() = Some(child);
    }

    /// The reports that stand below this spawn's child, oldest first. Before `attach` nothing is
    /// returned and nothing is dropped. A report from anywhere else is counted and discarded.
    pub fn reports(&self) -> Vec<Candidate> {
        let mut held = self.held.lock().unwrap();
        held.extend(self.channel.lock().unwrap().as_ref().map(Channel::take).unwrap_or_default());
        let Some(child) = self.child.lock().unwrap().clone() else { return vec![] };
        let (mut good, mut bad) = (vec![], 0);
        for r in held.drain(..) {
            if standing(&r.chain, &self.supervisor, &child, self.max_between) == Standing::Below && r.packet.event == "SessionStart" {
                good.push(Candidate { seq: r.seq, packet: r.packet, chain: r.chain });
            } else {
                bad += 1;
            }
        }
        *self.foreign.lock().unwrap() += bad;
        good
    }

    /// Reports from processes that do not stand below the child, since the start.
    pub fn foreign(&self) -> u64 {
        *self.foreign.lock().unwrap()
    }

    pub fn lost(&self) -> u64 {
        self.channel.lock().unwrap().as_ref().map_or(0, Channel::lost)
    }

    pub fn refusals(&self) -> Vec<&'static str> {
        self.channel.lock().unwrap().as_ref().map(Channel::refusals).unwrap_or_default()
    }

    pub fn socket(&self) -> &Path {
        &self.socket
    }

    /// Takes everything that arrived, looks at the files again and answers what changed: a new
    /// conversation to bind, a hold that stands, or nothing. `statusline` is the sidecar's report as it
    /// is right now (None when there is none); the same one again is not news.
    pub fn poll(&self, statusline: Option<&Statusline>) -> Adoption {
        let mut b = self.binding.lock().unwrap();
        for c in self.reports() {
            let p = &c.packet;
            let k = check(&p.session_id, &p.transcript_path, &p.cwd, &self.cwd, &self.config_home);
            b.start(Report { seq: c.seq, source: Source::parse(&p.source), claim: Claim::new(&p.session_id, &p.transcript_path, &k.file), valid: k.accepts() });
        }
        let lost = self.lost();
        let mut seen = self.lost_seen.lock().unwrap();
        if lost > *seen {
            *seen = lost;
            b.lost();
        }
        let sl = statusline.filter(|s| id_ok(&s.id) && path_ok(&s.id, &s.path, &self.config_home));
        b.statusline(sl.map(|s| Claim::new(&s.id, &s.path, &file_state(&s.id, &s.path, &self.config_home))));
        b.observe(&|c| file_state(&c.id, &c.path, &self.config_home));
        let adoption = b.settle();
        if let Adoption::Bind { id, .. } = &adoption {
            let left = self.last_bound.lock().unwrap().replace(id.clone());
            let now = self.asked.lock().unwrap().bound_to(left.as_deref(), id);
            let mut all = self.voided.lock().unwrap();
            *all = all.merge(now);
        }
        adoption
    }

    /// The epochs of the switch and model requests on file, taken once per look: the conversation the window is
    /// in right now is what a request that just showed up is about (nothing while the window is in doubt).
    pub fn note_request(&self, switch: Option<u64>, model: Option<u64>) {
        let bound = self.binding.lock().unwrap().bound().map(|x| x.id.clone());
        self.asked.lock().unwrap().note([switch, model], bound.as_deref());
    }

    /// What a change of conversation took away since the last call: the requests (by epoch) that were asked in
    /// the old one, and the wall seen there (plan 6.1). The caller removes what it keeps, a request only while
    /// its slot still holds that epoch.
    pub fn take_voided(&self) -> Voided {
        std::mem::take(&mut *self.voided.lock().unwrap())
    }

    /// The window is about to be replaced by an empty one: every request asked so far (about a conversation or
    /// waiting in doubt) goes with the window it was asked in. Answers like `take_voided`, pending takes included.
    pub fn leave_conversation(&self) -> Voided {
        let now = self.asked.lock().unwrap().leave();
        let mut all = self.voided.lock().unwrap();
        std::mem::take(&mut *all).merge(now)
    }

    /// The same look as `poll`, right before the child would be stopped, and whether the plan made
    /// earlier may still be done. Nothing is stopped on a `Wait`, `Replan` or `Cancel`. `requests` are the
    /// epochs on file now (switch, model): noted after the look, like on every tick, so a request written since
    /// the last look is about the conversation the window is in once the reports that arrived are taken in.
    pub fn recheck(&self, statusline: Option<&Statusline>, planned: &Intent, latest_token: u64, cap_active: bool, requests: [Option<u64>; 2]) -> Recheck {
        let adoption = self.poll(statusline);
        self.note_request(requests[0], requests[1]);
        let b = self.binding.lock().unwrap();
        let world = World { bound: b.bound().map(|x| x.id.as_str()), blocked: b.blocked(), revision: b.revision(), latest_token, cap_active };
        Recheck { verdict: judge(planned, &world), adoption }
    }

    /// The window may be in a conversation nobody has confirmed: nothing may be carried (`identity::Facts`).
    pub fn blocked(&self) -> bool {
        self.binding.lock().unwrap().blocked()
    }

    pub fn revision(&self) -> u64 {
        self.binding.lock().unwrap().revision()
    }

    /// Publishes the current answer for other readers (`current`): verified, or held.
    pub fn publish(&self, dir: &Path) -> std::io::Result<()> {
        let Some(child) = self.child.lock().unwrap().clone() else { return Ok(()) };
        let b = self.binding.lock().unwrap();
        *self.published.lock().unwrap() = Some(dir.to_path_buf());
        current::publish(dir, &self.supervisor, &child, b.revision(), b.bound().map(|x| (x.id.as_str(), x.path.as_str())))
    }

    /// Stops serving, removes the socket and its folder, and takes any published record away.
    pub fn close(&self) {
        if let Some(mut ch) = self.channel.lock().unwrap().take() {
            ch.close();
        }
        if let Some(dir) = self.published.lock().unwrap().take() {
            current::revoke(&dir, self.supervisor.pid);
        }
    }
}

#[cfg(test)]
mod live_identity_tests {
    use super::*;
    #[test]
    fn freeze_snapshot_thaw_and_listener_survive() {
        let Some(stamp) = Stamp::of(std::process::id()) else { return };
        let root = std::env::temp_dir().join(format!("tally-live-identity-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let exe = std::env::current_exe().unwrap();
        let p = Prepare { exe: exe.to_str().unwrap(), supervisor: stamp.clone(), base: root.clone(),
            max_between: 4, cwd: root.clone(), config_home: root.clone() };
        let (identity, _) = LaunchIdentity::prepare(p, &[]).unwrap();
        identity.attach(stamp);
        identity.note_request(Some(17), Some(19));
        let (bytes, fd) = identity.freeze_live().unwrap();
        assert!(LaunchIdentity::validate_live(&bytes));
        assert!(!LaunchIdentity::validate_live(b"broken"));
        assert!(fd >= 0 && identity.socket().exists());
        assert!(identity.thaw_live());
        assert_eq!(identity.leave_conversation().switch, Some(17));
        identity.close();
        std::fs::remove_dir(root).unwrap();
    }
}
