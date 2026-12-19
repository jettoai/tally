//! UniFFI surface of the per-window Codex state judge (rust/crates/claude-state, `codex`). One
//! `CodexWindow` per supervised Codex window: the supervisor hands it the relay's child output and
//! the bytes of the bound rollout as they arrive, asks for one verdict per tick. Nothing here decides.
use crate::uniffi_claudestate::{FfiBackground, FfiCard, FfiForeground};
use claude_state::codex as cx;
use std::sync::{Arc, Mutex, PoisonError};
use tally_session_send::tasks;

#[derive(uniffi::Record)]
pub struct FfiCodexObservation {
    pub child_pid: u32,
    pub child_start: Option<String>,
    pub fresh_launch: bool,
    pub rollout_caught_up: bool,
    pub permission_hook_pending: bool,
}

#[derive(uniffi::Record)]
pub struct FfiCodexApproval {
    pub ordinal: u32,
    pub since_ms: i64,
    pub open: bool,
}

#[derive(uniffi::Record)]
pub struct FfiCodexApprovals {
    pub edges: Vec<FfiCodexApproval>,
    pub standing: Option<FfiCodexApproval>,
    pub closed_ms: Option<i64>,
}

#[derive(uniffi::Record)]
pub struct FfiCodexVerdict {
    pub card: FfiCard,
    pub foreground: FfiForeground,
    pub background: FfiBackground,
    pub reason: Option<String>,
    pub reason_code: String,
    /// Subagents the rollout says are running; nil unless the rollout can stand behind the number.
    pub background_count: Option<u32>,
}

#[derive(uniffi::Record)]
pub struct FfiCodexOverride {
    pub key: String,
    pub value: String,
}

#[derive(uniffi::Enum)]
pub enum FfiCodexProfile {
    Absent,
    Named { name: String },
    /// The option is present but no name can be read off it.
    Invalid,
}

/// One launch argument vector as codex's parser reads it (claude-state `codex::launch_args`). Swift keeps
/// the launch policy and the argv assembly; every question about what the typed arguments SAY is this.
#[derive(uniffi::Record)]
pub struct FfiCodexLaunchArgs {
    pub first_positional: Option<String>,
    pub positionals: Vec<String>,
    pub positionals_before_delimiter: u32,
    pub delimited: bool,
    pub model_named: bool,
    pub model: Option<String>,
    pub overrides: Vec<FfiCodexOverride>,
    pub profile: FfiCodexProfile,
    pub working_dir: Option<String>,
    pub permission_typed: bool,
    pub image_or_remote: bool,
    pub unknown_option: bool,
}

/// The vector a self-update relaunch replays, nil when it cannot be replayed safely (claude-state
/// `codex::launch_args::restart_args`).
#[uniffi::export]
pub fn codex_restart_args(args: Vec<String>, thread: Option<String>) -> Option<Vec<String>> {
    cx::launch_args::restart_args(&args, thread.as_deref())
}

/// `codex_restart_args` for a relaunch onto an upgraded Codex: the update menu is switched off.
#[uniffi::export]
pub fn codex_restart_args_without_update_check(args: Vec<String>, thread: Option<String>) -> Option<Vec<String>> {
    cx::launch_args::restart_args_without_update_check(&args, thread.as_deref())
}

/// A replay vector that also names the model and effort the conversation is running on now, nil when
/// either cannot be written as one word (claude-state `codex::launch_args::replay_with_session_model`).
#[uniffi::export]
pub fn codex_replay_with_session_model(args: Vec<String>, model: Option<String>, effort: Option<String>) -> Option<Vec<String>> {
    cx::launch_args::replay_with_session_model(args, model.as_deref(), effort.as_deref())
}

/// One window's watch on the Codex executable it started from (claude-state `codex::image_watch`).
#[derive(uniffi::Object)]
pub struct CodexImageWatch {
    inner: Mutex<cx::image_watch::ImageWatch>,
}

/// The watch for the window about to be spawned from `entry`; nil when the executable is not in the
/// cask layout, which is never covered.
#[uniffi::export]
pub fn codex_image_watch(entry: String) -> Option<Arc<CodexImageWatch>> {
    cx::image_watch::ImageWatch::start(std::path::Path::new(&entry))
        .map(|watch| Arc::new(CodexImageWatch { inner: Mutex::new(watch) }))
}

#[uniffi::export]
pub fn codex_image_watch_restore(data: Vec<u8>) -> Option<Arc<CodexImageWatch>> {
    if data.len() > 16 * 1024 { return None; }
    let (version, inner): (u8, cx::image_watch::ImageWatch) = serde_json::from_slice(&data).ok()?;
    if version != 1 { return None; }
    Some(Arc::new(CodexImageWatch { inner: Mutex::new(inner) }))
}

#[uniffi::export]
impl CodexImageWatch {
    pub fn live_snapshot(&self) -> Option<Vec<u8>> {
        serde_json::to_vec(&(1u8, &*self.inner.lock().ok()?)).ok()
    }
    /// One sample of the entry the window was launched through.
    pub fn observe(&self) {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).observe();
    }

    /// The replacement two samples in a row agreed on, as a stable `dev:ino` token; nil while waiting.
    pub fn replaced(&self) -> Option<String> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).replaced().map(|id| id.to_string())
    }

    /// Spends this window's one attempt at the confirmed replacement; nil (nothing spent) without one.
    pub fn attempt(&self) -> Option<String> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).attempt().map(|id| id.to_string())
    }
}

/// The release rule for replacing a window's supervisor image (claude-state `codex::judge`).
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn codex_self_update_quiet(
    idle_ready: bool, first_idle: bool, osc_at_boundary: bool, gate_open: bool, bound: bool,
    fresh_composer: bool, saw_human_input: bool, idle_for: f64, keyboard_quiet_for: f64, bar: f64,
) -> bool {
    cx::self_update_quiet(idle_ready, first_idle, osc_at_boundary, gate_open, bound, fresh_composer,
        saw_human_input, idle_for, keyboard_quiet_for, bar)
}

#[uniffi::export]
pub fn codex_launch_args(args: Vec<String>) -> FfiCodexLaunchArgs {
    let a = cx::launch_args::parse(&args);
    FfiCodexLaunchArgs {
        first_positional: a.first_positional,
        positionals: a.positionals,
        positionals_before_delimiter: a.positionals_before_delimiter as u32,
        delimited: a.delimited,
        model_named: a.model_named,
        model: a.model,
        overrides: a.overrides.into_iter().map(|(key, value)| FfiCodexOverride { key, value }).collect(),
        profile: match a.profile {
            cx::launch_args::Profile::Absent => FfiCodexProfile::Absent,
            cx::launch_args::Profile::Named(name) => FfiCodexProfile::Named { name },
            cx::launch_args::Profile::Invalid => FfiCodexProfile::Invalid,
        },
        working_dir: a.working_dir,
        permission_typed: a.permission_typed,
        image_or_remote: a.image_or_remote,
        unknown_option: a.unknown_option,
    }
}

#[derive(uniffi::Enum)]
pub enum FfiCodexKeymap {
    Default,
    Customized,
    /// A source cannot be read or parsed: the caller refuses exactly as for `Customized`.
    Unknown,
}

/// Whether Esc may still be Codex's interrupt key for a child started with `argv` (claude-state
/// `codex::launch_facts`). Swift supplies the places to look; every read and judgement is Rust's.
#[uniffi::export]
pub fn codex_keymap_state(argv: Vec<String>, home: String, directories: Vec<String>, system_files: Vec<String>, managed_markers: Vec<String>) -> FfiCodexKeymap {
    use std::path::PathBuf;
    let paths = |v: Vec<String>| v.into_iter().map(PathBuf::from).collect::<Vec<_>>();
    let (directories, system_files, managed_markers) = (paths(directories), paths(system_files), paths(managed_markers));
    match cx::launch_facts::keymap(&cx::launch_facts::KeymapInput {
        argv: &argv,
        home: std::path::Path::new(&home),
        directories: &directories,
        system_files: &system_files,
        managed_markers: &managed_markers,
    }) {
        cx::launch_facts::Keymap::Default => FfiCodexKeymap::Default,
        cx::launch_facts::Keymap::Customized => FfiCodexKeymap::Customized,
        cx::launch_facts::Keymap::Unknown => FfiCodexKeymap::Unknown,
    }
}

/// The version a live executable image printed for `--version`, nil when the output is not exactly
/// `codex-cli <version>` (claude-state `codex::launch_facts::RunningExecutableVersion`).
#[uniffi::export]
pub fn codex_running_version(output: String) -> Option<String> {
    cx::launch_facts::RunningExecutableVersion::parse(&output).map(|v| v.as_str().to_string())
}

/// Whether a version taken from `codex_running_version` is the audited 0.174.x build.
#[uniffi::export]
pub fn codex_running_version_permits_interrupt(version: String) -> bool {
    cx::launch_facts::RunningExecutableVersion::parse(&format!("codex-cli {version}")).is_some_and(|v| v.permits_interrupt())
}

/// A window of `provider` ended or reopens as `reopen`: removes its turn ledger unless Rust keeps it
/// (session-send `progress::clear_on_exit`; the pid and start carry over a provider reopen).
#[uniffi::export]
pub fn progress_clear_on_exit(state_dir: String, supervisor_pid: u32, reopen: Option<String>, provider: String) {
    tally_session_send::progress::clear_on_exit(std::path::Path::new(&state_dir), supervisor_pid, reopen.as_deref(), &provider);
}

/// Whether a clear of a Codex window's state files keeps its turn ledger (session-send `progress`).
#[uniffi::export]
pub fn codex_progress_retained(image_start: bool, handoff: bool, update: bool, reopen: Option<String>) -> bool {
    tally_session_send::progress::retain_on_clear(image_start, handoff, update, reopen.as_deref(), "codex")
}

/// The window's own ledger and the proofs the turn ends are released against.
#[derive(uniffi::Record)]
pub struct FfiCodexTurnCommit {
    pub child_pid: u32,
    pub child_start: Option<String>,
    pub state_dir: String,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub conversation_id: String,
    /// The bound rollout passed the observer's checks and has not been invalidated.
    pub verified: bool,
    pub caught_up: bool,
}

#[derive(uniffi::Object)]
pub struct CodexWindow {
    inner: Mutex<cx::Window>,
    /// Ended turns released by the judge and not yet in the ledger (a failed write is tried again).
    held: Mutex<Vec<claude_state::NativeTurnEnd>>,
    /// The newest verdict; its subagent list is what `background-v1` is written from.
    last: Mutex<Option<cx::Verdict>>,
}

fn stamp(child_pid: u32, child_start: Option<String>) -> cx::ChildStamp {
    cx::ChildStamp { pid: child_pid, start: child_start }
}

/// Restore only snapshots of the current version. No child or terminal is touched.
#[uniffi::export]
pub fn codex_window_restore_live(data: Vec<u8>) -> Option<Arc<CodexWindow>> {
    if data.len() > 8 * 1024 * 1024 { return None; }
    let (version, inner): (u8, cx::Window) = serde_json::from_slice(&data).ok()?;
    if version != 1 { return None; }
    Some(Arc::new(CodexWindow { inner: Mutex::new(inner), held: Mutex::default(), last: Mutex::default() }))
}

#[uniffi::export]
impl CodexWindow {
    /// Snapshot only after turn ends have been committed. Failure means the caller must defer.
    pub fn live_snapshot(&self) -> Option<Vec<u8>> {
        let inner = self.inner.lock().ok()?;
        let held = self.held.lock().ok()?;
        if !held.is_empty() || !inner.snapshot_ready() { return None; }
        serde_json::to_vec(&(1u8, &*inner)).ok()
    }

    /// `launched_at`: epoch seconds this launch began; older rollout turn records are not this process's.
    #[uniffi::constructor]
    pub fn new(launched_at: f64) -> Arc<Self> {
        Arc::new(Self { inner: Mutex::new(cx::Window::new(launched_at)), held: Mutex::default(), last: Mutex::default() })
    }

    /// The prompt Tally typed at launch, when it did: the turn it opens is not the person's.
    pub fn set_initialization(&self, prompt: Option<String>) {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).set_initialization(prompt);
    }

    /// Records this window's newly ended root turns in its ledger; true when nothing is left waiting
    /// (written, or nothing to write), false when a write failed and the ends stay for the next tick.
    pub fn commit_turn_ends(&self, input: FfiCodexTurnCommit) -> bool {
        let ends = self.inner.lock().unwrap_or_else(PoisonError::into_inner)
            .turn_ends(&stamp(input.child_pid, input.child_start), &input.conversation_id, input.verified, input.caught_up);
        let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        held.extend(ends);
        let dir = std::path::Path::new(&input.state_dir);
        let written = held.is_empty() || tally_session_send::progress::commit_codex(dir, input.supervisor_pid, &input.supervisor_start, &held).is_ok();
        if written {
            held.clear();
        }
        // The window's background list rides the same tick; a failed write is offered again next tick.
        let listed = self.last.lock().unwrap_or_else(PoisonError::into_inner).as_ref().map(|v| codex_rows(v, &input.conversation_id));
        written && listed.is_none_or(|rows| tasks::publish(dir, input.supervisor_pid, &input.supervisor_start, rows).is_ok())
    }

    /// `observed_ms` is the epoch milliseconds the bytes arrived (an approval dialog's first-heard time).
    pub fn feed_output(&self, child_pid: u32, child_start: Option<String>, bytes: Vec<u8>, observed_ms: i64) {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).feed_output_at(&stamp(child_pid, child_start), &bytes, observed_ms);
    }

    /// The approval dialogs opened and closed since the last call, the one standing and when the last closed.
    pub fn take_approvals(&self) -> FfiCodexApprovals {
        let a = self.inner.lock().unwrap_or_else(PoisonError::into_inner).take_approvals();
        let one = |a: cx::Approval| FfiCodexApproval { ordinal: a.ordinal, since_ms: a.since_ms, open: a.open };
        FfiCodexApprovals { edges: a.edges.into_iter().map(one).collect(), standing: a.standing.map(one), closed_ms: a.closed_ms }
    }

    pub fn feed_rollout(&self, child_pid: u32, child_start: Option<String>, bytes: Vec<u8>) {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).feed_rollout(&stamp(child_pid, child_start), &bytes);
    }

    pub fn reset_rollout(&self, child_pid: u32, child_start: Option<String>) {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).reset_rollout(&stamp(child_pid, child_start));
    }

    pub fn fresh_idle(&self, fresh_launch: bool) -> bool {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).fresh_idle(fresh_launch)
    }

    pub fn osc_at_boundary(&self) -> bool {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).osc_at_boundary()
    }

    pub fn observe(&self, input: FfiCodexObservation) -> FfiCodexVerdict {
        let verdict = self.inner.lock().unwrap_or_else(PoisonError::into_inner).observe(&cx::Observation {
            child: stamp(input.child_pid, input.child_start),
            fresh_launch: input.fresh_launch,
            rollout_caught_up: input.rollout_caught_up,
            permission_hook_pending: input.permission_hook_pending,
        });
        let out = FfiCodexVerdict {
            card: verdict.card.into(),
            foreground: verdict.foreground.into(),
            background: verdict.background.into(),
            reason: verdict.reason.map(str::to_string),
            reason_code: verdict.reason_code.to_string(),
            background_count: verdict.background_count,
        };
        *self.last.lock().unwrap_or_else(PoisonError::into_inner) = Some(verdict);
        out
    }
}

/// The rows a verdict stands behind: the running subagents when the rollout named them, `[]` when it
/// says there are none, None (unknown) otherwise.
fn codex_rows(v: &cx::Verdict, conversation_id: &str) -> Option<Vec<tasks::TaskRow>> {
    match v.background {
        claude_state::Background::None => Some(vec![]),
        claude_state::Background::Present if v.background_count.is_some() => Some(
            v.background_tasks
                .iter()
                .map(|a| tasks::TaskRow {
                    id: a.thread_id.clone(),
                    kind: "codex_agent".into(),
                    started_at: a.started_at.clone(),
                    parent: None,
                    parent_turn: a.origin_turn.as_ref().map(|t| tasks::ParentTurn { conversation_id: conversation_id.into(), turn_id: t.clone(), seq: None }),
                })
                .collect(),
        ),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn live_snapshot_carries_partial_report_and_open_approval() {
        let w = CodexWindow::new(0.0);
        let message = b"\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\";
        let cut = message.len() / 2;
        w.feed_output(7, Some("1".into()), message[..cut].to_vec(), 3);
        let restored = codex_window_restore_live(w.live_snapshot().unwrap()).unwrap();
        restored.feed_output(7, Some("1".into()), message[cut..].to_vec(), 3);
        assert_eq!(restored.observe(input(true)).card, FfiCard::Permission);
        let again = codex_window_restore_live(restored.live_snapshot().unwrap()).unwrap();
        assert_eq!(again.observe(input(true)).card, FfiCard::Permission);
        assert!(codex_window_restore_live(b"[2,{}]".to_vec()).is_none());
    }

    #[test]
    fn live_snapshot_refuses_uncommitted_turns() {
        let w = CodexWindow::new(0.0);
        w.held.lock().unwrap().push(claude_state::NativeTurnEnd {
            conversation_id: "conversation".into(),
            turn_id: "turn".into(),
            at: "2026-12-19T00:00:00Z".into(),
            outcome: "completed".into(),
        });
        assert!(w.live_snapshot().is_none());
        assert!(codex_window_restore_live(vec![0; 8 * 1024 * 1024 + 1]).is_none());
    }

    fn input(fresh: bool) -> FfiCodexObservation {
        FfiCodexObservation { child_pid: 7, child_start: Some("1".into()), fresh_launch: fresh, rollout_caught_up: false, permission_hook_pending: false }
    }

    /// The Swift side's whole path in one test: bytes in as the relay chunks them, a verdict out.
    #[test]
    fn output_bytes_chunked_anywhere_reach_the_verdict() {
        let w = CodexWindow::new(0.0);
        let trust = b"\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\".to_vec();
        for cut in 0..=trust.len() {
            let w = CodexWindow::new(0.0);
            w.feed_output(7, Some("1".into()), trust[..cut].to_vec(), 0);
            w.feed_output(7, Some("1".into()), trust[cut..].to_vec(), 0);
            assert_eq!(w.observe(input(true)).card, FfiCard::Permission, "cut {cut}");
        }
        assert_eq!(w.observe(input(true)).card, FfiCard::Unknown);
        w.feed_output(7, Some("1".into()), b"\x1b]7501;state=idle:app=codex\x1b\\".to_vec(), 0);
        let v = w.observe(input(true));
        assert_eq!((v.card, v.foreground, v.background, v.reason), (FfiCard::IdleReady, FfiForeground::Idle, FfiBackground::Absent, None));
        assert_eq!(w.observe(input(false)).card, FfiCard::Unknown, "a resume does not take the first idle");
    }

    fn turn(n: u32) -> Vec<u8> {
        let rec = |t: &str, ty: &str| format!(r#"{{"timestamp":"2026-12-12T10:0{n}:{t}.000Z","type":"event_msg","payload":{{"type":"{ty}","turn_id":"T{n}"}}}}{}"#, "\n");
        (rec("00", "task_started") + &rec("05", "task_complete")).into_bytes()
    }

    fn commit(w: &CodexWindow, dir: &std::path::Path, verified: bool) -> bool {
        w.commit_turn_ends(FfiCodexTurnCommit {
            child_pid: 7, child_start: Some("1".into()), state_dir: dir.to_string_lossy().into(), supervisor_pid: 4242,
            supervisor_start: "S".into(), conversation_id: "c".into(), verified, caught_up: true,
        })
    }

    fn listed(dir: &std::path::Path) -> Value {
        use crate::uniffi_sessionlist::{session_list_render, FfiListFormat, FfiListRow};
        use crate::uniffi_sessionsend::FfiSendCandidate;
        let candidate = FfiSendCandidate {
            address: Some("t".into()), pid: Some(7), supervisor_pid: Some(4242), directory: None, provider: Some("codex".into()),
            state: Some("idle".into()), supervisor_start: Some("S".into()), binding_id: None,
        };
        let row = FfiListRow { candidate, worktree: None, send_capabilities: vec![], refusal: None };
        let json = session_list_render(vec![row], None, dir.to_string_lossy().into(), FfiListFormat::Json, None);
        serde_json::from_str::<Value>(&json).unwrap()["windows"][0].clone()
    }

    use serde_json::{json, Value};

    /// The supervisor's whole path with nobody calling `--wait`: rollout bytes in, one commit per tick,
    /// and `session list --json` reads 1, 2, 3 back; a window with nothing verified says null.
    #[test]
    fn a_codex_window_counts_turns_nobody_waited_for() {
        let dir = std::env::temp_dir().join(format!("tally-ffi-codex-turns-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let w = CodexWindow::new(1_796_648_400.0);
        w.feed_rollout(7, Some("1".into()), turn(1));
        assert!(commit(&w, &dir, false), "nothing verified: nothing to write");
        assert_eq!(listed(&dir)["turnsCompleted"], Value::Null);
        for n in 1..=3u32 {
            if n > 1 {
                w.feed_rollout(7, Some("1".into()), turn(n));
            }
            assert!(commit(&w, &dir, true));
            let row = listed(&dir);
            assert_eq!((row["turnsCompleted"].clone(), row["lastTurn"]["turnId"].clone(), row["lastTurn"]["source"].clone()), (json!(n), json!(format!("T{n}")), json!("codex_rollout")));
        }
        // A ledger that cannot be written keeps the ends and tries again on the next tick.
        w.feed_rollout(7, Some("1".into()), turn(4));
        let file = tally_session_send::progress::path(&dir, 4242);
        let good = std::fs::read(&file).unwrap();
        std::fs::remove_file(&file).unwrap();
        std::fs::create_dir(&file).unwrap();
        assert!(!commit(&w, &dir, true), "the write failed");
        std::fs::remove_dir(&file).unwrap();
        std::fs::write(&file, &good).unwrap();
        assert!(commit(&w, &dir, true));
        assert_eq!(listed(&dir)["turnsCompleted"], json!(4), "the held end was written on the retry");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_ledger_is_kept_across_a_continuing_window_only() {
        assert!(codex_progress_retained(false, true, false, None) && codex_progress_retained(false, false, false, Some("codex".into())));
        assert!(!codex_progress_retained(false, false, false, None) && !codex_progress_retained(false, false, false, Some("claude".into())));
    }
}
