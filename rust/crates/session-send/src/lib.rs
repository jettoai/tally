//! One short address per supervised window, one resolver every send verb shares, and one versioned
//! result for a send.
//!
//! The Swift CLI (TallyCLI/SessionSendBridge.swift) hands this crate what it read off the roster and
//! acts on what comes back; nothing here touches a terminal, a socket or a process.
//!
//! - `address`: `t` plus base36, allocated from a persistent counter under a lock, never reused.
//! - `control`: which window `switch`, `model`, a Codex hand-off and `interrupt` act on, and the refusals when none.
//! - `registry`: the per-window sidecar (`<pid>.send-address-v1.json`) a supervisor publishes.
//! - `request`: the binding a send is pinned to, re-checked before every write, and the exclusive slot.
//! - `resolve`: which window a `--target` or a `--project` names, refusing ambiguity instead of picking.
//! - `label`: a window's name, `<checkout>/<provider>` with `#<address>` when shared, and its grammar.
//! - `refusal`: why a selector named no window, in the words every verb prints (transport-aware).
//! - `listing`: `tally session list`, its order, reach column and text, JSON and hook renderings.
//! - `machine`: `tally session machine list`, the roster another Mac reads (protocol, node id, window generation, binding, abilities).
//! - `machine_attach`: `tally session machine attach`, which window another Mac may come back to (node id, address, supervisor pid and start all match).
//! - `machine_send`: `tally session machine send|result`, a line sent from another Mac with a durable per-request record (dedupe, lookup after a dropped connection).
//! - `machine_launch`: `tally session machine launch`, a supervised Claude window opened for another Mac in its own tmux server, once per request id.
//! - `store`: the three request slots of a window (enqueue, claim, begin_write, report).
//! - `permit`: the clock and the `WritePermit` whose `write` gates every syscall of a request.
//! - `result`: the `--json` document (transport, receipt, completion) and the exit code of each error.
//! - `interrupt`: `tally interrupt`, one Esc into a Claude window and the transcript evidence that the turn stopped.
//! - `wait`: `--wait`, which follows the provider's own record until the turn the line started ends.
//! - `notify`: which wait events deserve a macOS notification, once each, and when it is taken back.
//! - `panel`: the merged Sessions page: inbox groups, one row per checkout path, stable seats, search, the footer ring tone.
//! - `monitoring`: which supervisors are monitored Codex registrations, what each can be sent, and why not.
//! - `native`: the refusals of one native message (`tally message`): the address, the body, the frame, the peer, the write.
//! - `codex_route`: whether a Codex window can be reached by `codex queue` (a thread, never a terminal), the root rule every Codex binding passes, and the receipt read back from the rollout.
//! - `preflight`: the refusals a line meets before it is queued (length, Codex prompt rules).
//! - `phase`: where a `--wait` that timed out was standing (queued, sent, running, blocked on a dialog).
//! - `grammar`: the command line of `type`, `send`, `session send`, `message` and `session model`: flags, exclusions, the `--target` sentence.
//! - `gemini`: the send to a Gemini window in a herdr pane: one line typed into an idle window (the judgement is `agent_census::gemini_screen::send`).
//! - `wait_run`: a `--wait`'s slot (one per window), whose record it may follow, and the order a typed wait ends in.

pub mod address;
pub mod approval;
pub mod automation;
mod automation_cycle;
pub mod codex_route;
pub mod control;
pub mod gemini;
pub mod grammar;
pub mod guarded_clear;
pub mod interrupt;
pub mod interrupt_gate;
pub mod label;
pub mod lineage;
pub mod line_end;
pub mod listing;
pub mod machine;
pub mod machine_attach;
pub mod machine_launch;
pub mod machine_send;
pub mod monitoring;
pub mod native;
pub mod notify;
pub mod panel;
pub mod panel_table;
pub mod permit;
pub mod phase;
pub mod preflight;
pub mod progress;
pub mod refusal;
pub mod registry;
pub mod reopen;
pub mod request;
pub mod resolve;
pub mod result;
pub mod seen;
pub mod store;
pub mod tasks;
pub mod wait;
pub mod wait_event;
pub mod wait_run;

/// Failures of the file protocols. Resolution never fails: it answers with an `Outcome`.
#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Io(String),
    /// The counter file holds something that is not a number: refuse to hand out addresses.
    CorruptCounter,
    /// Every u64 address is spent.
    Exhausted,
    /// A live sidecar of another window already holds the address that was about to be allocated.
    Duplicate(String),
    /// Another live request already holds the slot a request was about to be published into.
    Busy,
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e.to_string())
    }
}

/// A random v4 UUID in text form, from the kernel; no clock or counter is mixed in so two ids made
/// in the same millisecond cannot meet.
pub(crate) fn new_uuid() -> String {
    use std::io::Read;
    let mut b = [0u8; 16];
    if std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).is_err() {
        // Unreachable on macOS; a time-derived id is still unique enough to fail closed on a collision check.
        let n = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        b = n.to_le_bytes();
    }
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

/// Open options for a file only its owner may read or write (the mode is a no-op off Unix).
pub(crate) fn private_options() -> std::fs::OpenOptions {
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options
}

/// Temp file beside `target`, rename over it, owner-only permissions. `durable` also fsyncs first: the
/// counter needs it (a number handed out must never be handed out again after a crash), a sidecar does
/// not (losing it costs the window one new address, and a supervisor writes it on the state-change path).
pub(crate) fn write_private_atomic(target: &std::path::Path, bytes: &[u8], durable: bool) -> Result<(), Error> {
    use std::io::Write;
    let dir = target.parent().ok_or_else(|| Error::Io("no parent directory".into()))?;
    let tmp = dir.join(format!(".tmp-{}", new_uuid()));
    let mut f = private_options().create_new(true).write(true).open(&tmp)?;
    let done = f
        .write_all(bytes)
        .and_then(|()| if durable { f.sync_all() } else { Ok(()) })
        .and_then(|()| std::fs::rename(&tmp, target));
    if let Err(e) = done {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

#[derive(serde::Serialize, serde::Deserialize)]
struct OwnerHeader {
    owner: String,
}

/// A two-line sidecar: `{"owner":..}` (the supervisor's kernel start time), then `body`.
pub(crate) fn owned_sidecar_bytes(owner: &str, body: &impl serde::Serialize) -> serde_json::Result<Vec<u8>> {
    let mut bytes = serde_json::to_vec(&OwnerHeader { owner: owner.to_string() })?;
    bytes.push(b'\n');
    serde_json::to_writer(&mut bytes, body)?;
    bytes.push(b'\n');
    Ok(bytes)
}

/// The body of a sidecar `owned_sidecar_bytes` wrote; None when absent, unreadable or another owner's.
pub(crate) fn read_owned_sidecar<B: serde::de::DeserializeOwned>(file: &std::path::Path, owner: &str) -> Option<B> {
    let text = std::fs::read_to_string(file).ok()?;
    let mut lines = text.lines();
    let header: OwnerHeader = serde_json::from_str(lines.next()?).ok()?;
    let body: B = serde_json::from_str(lines.next()?).ok()?;
    (header.owner == owner).then_some(body)
}
