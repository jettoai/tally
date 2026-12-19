//! `tally session machine launch --json`: another Mac asks this one to open a supervised Claude window
//! that outlives the ssh connection asking (a private tmux server holds it), once per request id.
//!
//! ORDER IS THE GUARANTEE. Fields, node id and checkout are checked first (nothing is recorded, nothing
//! started). Then the request is registered, exclusively, with its cwd and provider. Only then does the
//! caller's preflight run, the tmux server's socket get written into the record, and tmux get started: a
//! retry that finds a record never starts a second window.
//!
//! WHICH WINDOW IS THE NEW ONE. Only the host binding a supervisor publishes for the socket made for this
//! launch (`Host::supervisor_of`). The roster, times and cwd are not evidence: someone else may open a
//! window at the same moment.
//!
//! States: `started` (address published), `pending` (server alive, or not answering: only a server that
//! is plainly gone counts as gone, never one that could not be asked; `result` asks again),
//! `not_started` (refused, or the launching call itself saw its server end without a window),
//! `outcome_unknown` (a record exists and says nothing about a server, or names a server that is not
//! there when a later lookup asks: from then on nobody can tell never opened from opened and ended, so a
//! lookup never stores `not_started`). A stored `started` or `not_started` is never re-judged or
//! replaced: the first one kept under the directory lock wins, and a late writer's reply is the kept
//! document.

use crate::machine_send::{self as ms, stamp, Action, Begin, Entry, LaunchInfo, Lookup, Meta, Reject, Target};
use crate::{machine, registry, Error};
use serde_json::{json, Value};
use std::path::Path;
use std::time::{Duration, Instant};

pub const WAIT_MS: u64 = 12_000;
pub const POLL_MS: u64 = 250;
pub const PROVIDER: &str = "claude";

/// The tmux server a launch will start.
pub struct Planned {
    pub socket: String,
    pub session: String,
    pub argv: Vec<String>,
}

/// What launching needs from the machine: the terminal-host crate in a shipped build, a stand-in in tests.
pub trait Host {
    fn plan(&self, cwd: &str) -> Result<Planned, String>;
    fn start(&self, argv: &[String]) -> Result<(), String>;
    /// Some(true) up, Some(false) plainly gone, None when it could not be told (treated as still there).
    fn server_alive(&self, socket: &str) -> Option<bool>;
    /// The supervisor (pid, start) whose published host binding names `socket`.
    fn supervisor_of(&self, socket: &str) -> Option<(u32, String)>;
}

pub struct Ctx<'a> {
    pub counter_dir: &'a Path,
    pub state_dir: &'a Path,
    pub wait_ms: u64,
    pub poll_ms: u64,
}

pub enum Step {
    /// The final document.
    Reply(String),
    /// Registered: the caller runs its launch preflight in `cwd`, then calls `launch_run`.
    Preflight { cwd: String },
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    node_id: String,
    request_id: String,
    provider: String,
    cwd: String,
}

struct Window {
    address: String,
    pid: u32,
    start: String,
    binding: String,
}

fn doc(state: &str, error: Option<(&str, &str)>, w: Option<&Window>) -> Value {
    json!({
        "schemaVersion": 1,
        "state": state,
        "provider": PROVIDER,
        "address": w.map(|w| &w.address),
        "supervisorPid": w.map(|w| w.pid),
        "supervisorStart": w.map(|w| &w.start),
        "bindingId": w.map(|w| &w.binding),
        "error": error.map(|(kind, message)| json!({"kind": kind, "message": message})),
    })
}

/// A refusal that is not kept under the request.
fn refused(kind: &str, message: &str, id: Option<&str>, node_id: &str) -> String {
    stamp(doc("not_started", Some((kind, message)), None), id, node_id, false)
}

/// Keep the final document under the request. A document already kept wins and is the reply: a stored
/// answer is never replaced. A record that cannot be rewritten is said in the reply.
fn finish(ctx: &Ctx, id: &str, node_id: &str, doc: Value, duplicate: bool) -> String {
    let text = stamp(doc, Some(id), node_id, duplicate);
    match ms::record_result_once(ctx.counter_dir, id, &text) {
        Ok(None) => text,
        Ok(Some(kept)) => stamp(serde_json::from_str(&kept).unwrap_or(Value::Null), Some(id), node_id, true),
        Err(e) => ms::unrecorded(&text, &e),
    }
}

enum Seen {
    Window(Window),
    Waiting,
    Gone,
}

fn seen(ctx: &Ctx, host: &dyn Host, socket: &str) -> Seen {
    let window = host
        .supervisor_of(socket)
        .and_then(|(pid, start)| registry::read(ctx.state_dir, pid, &start).map(|r| Window { address: r.address, pid, start, binding: r.binding_id }));
    match window {
        Some(w) => Seen::Window(w),
        None if host.server_alive(socket) == Some(false) => Seen::Gone,
        None => Seen::Waiting,
    }
}

fn gone(why: &str) -> Value {
    doc("not_started", Some(("launch_failed", why)), None)
}

const CONFLICT: &str = "this id was used for a different request; nothing was started";
const ENDED: &str = "the window's tmux server ended before its supervisor published an address";

/// What the record of a launch says now, without waiting: a stored answer as it was, otherwise one look
/// at the window's server.
fn query(ctx: &Ctx, host: &dyn Host, e: &Entry, node_id: &str) -> String {
    let id = e.request_id.as_str();
    if let Some(stored) = e.result.as_deref().and_then(|r| serde_json::from_str(r).ok()) {
        return stamp(stored, Some(id), node_id, true);
    }
    let unknown = |why: &str| stamp(doc("outcome_unknown", Some(("outcome_unknown", why)), None), Some(id), node_id, true);
    let Some((launch, socket)) = e.launch.as_ref().and_then(|l| Some((l, l.socket.as_deref()?))) else {
        return unknown("this launch was registered and no window was recorded; it may or may not have started one");
    };
    match seen(ctx, host, socket) {
        Seen::Window(w) => finish(ctx, id, node_id, doc("started", None, Some(&w)), true),
        // Nothing is stored: a lookup cannot tell a window that never opened from one that opened and
        // ended, and before the start returned the server may still be coming up in the launching caller.
        Seen::Gone if launch.server_started => unknown("no window of this request is running now; it may have opened and ended, or never opened"),
        Seen::Gone => unknown("the window's server was registered and has not answered yet; it may still be starting"),
        Seen::Waiting => stamp(doc("pending", None, None), Some(id), node_id, true),
    }
}

/// The reason `cwd` cannot be launched in, as (error kind, message), or None.
fn checkout_problem(cwd: &str) -> Option<(&'static str, String)> {
    if !cwd.starts_with('/') || cwd.chars().any(char::is_control) {
        return Some(("bad_request", "cwd must be an absolute path without control characters".into()));
    }
    let Ok(real) = std::fs::canonicalize(cwd) else { return Some(("checkout_not_found", format!("{cwd} does not exist"))) };
    if !real.is_dir() {
        return Some(("checkout_not_found", format!("{cwd} is not a directory")));
    }
    // `.git` is a directory in a checkout and a file in a linked worktree.
    if real.ancestors().any(|d| d.join(".git").exists()) {
        return None;
    }
    Some(("not_a_checkout", format!("{cwd} is not inside a Git checkout")))
}

fn meta_of(req: &Request) -> Meta {
    Meta { target: Target::default(), content_sha256: ms::content_digest(&format!("launch\n{}\n{}", req.provider, req.cwd)) }
}

/// Phase one: validate, register. `Preflight` means this caller holds the request and must go on.
pub fn launch_begin(ctx: &Ctx, host: &dyn Host, payload: &str, now_ms: i64) -> Result<Step, Error> {
    let node_id = machine::node_id(ctx.counter_dir)?;
    let refuse = |kind: &str, message: &str, id: Option<&str>| Ok(Step::Reply(refused(kind, message, id, &node_id)));
    let req: Request = match ms::parse_request(payload, "launch") {
        Ok(r) => r,
        Err(why) => return refuse("bad_request", &why, None),
    };
    let id = Some(req.request_id.as_str());
    if req.node_id != node_id {
        return refuse("node_mismatch", "this request is for another Mac; nothing was started", id);
    }
    if req.provider != PROVIDER {
        return refuse("unsupported_provider", "only claude can be launched this way", id);
    }
    // A request on record is answered from its record: a folder out of sight now must not turn the
    // answer of a window that is open into "not started". The same id with other content is still a conflict.
    let recorded = matches!(ms::lookup_result(ctx.counter_dir, &node_id, &req.request_id, now_ms), Ok(Lookup::Found(_)));
    if let Some((kind, why)) = checkout_problem(&req.cwd).filter(|_| !recorded) {
        return refuse(kind, &why, id);
    }
    let info = LaunchInfo { provider: req.provider.clone(), cwd: req.cwd.clone(), socket: None, session: None, server_started: false };
    match ms::begin_action(ctx.counter_dir, &node_id, &req.request_id, Action::Launch, &meta_of(&req), Some(info), now_ms) {
        Err(Reject::BadId) => refuse("bad_request", "the request id is not <issued ms>-<uuid>", id),
        Err(Reject::OutsideWindow) => refuse("request_expired", "the request id was issued too long ago, or in the future; nothing was started", id),
        Err(Reject::Store(why)) => refuse("record_unavailable", &format!("the request record cannot be kept ({why}); nothing was started"), id),
        Ok(Begin::Conflict) => refuse("request_conflict", CONFLICT, id),
        Ok(Begin::Existing(e)) => Ok(Step::Reply(query(ctx, host, &e, &node_id))),
        Ok(Begin::Claimed) => Ok(Step::Preflight { cwd: req.cwd }),
    }
}

/// Phase two, after `Preflight`: `refusal` is the caller's launch preflight (its own sentence), None when
/// it passed. Plans the server, writes it into the record, starts it, and waits for the window.
pub fn launch_run(ctx: &Ctx, host: &dyn Host, payload: &str, refusal: Option<&str>, now_ms: i64) -> Result<String, Error> {
    let node_id = machine::node_id(ctx.counter_dir)?;
    let req: Request = ms::parse_request(payload, "launch").map_err(Error::Io)?;
    let id = req.request_id.as_str();
    let entry = match ms::lookup_result(ctx.counter_dir, &node_id, id, now_ms)? {
        Lookup::Found(e) => e,
        _ => return Err(Error::Io("the record of this request is gone".into())),
    };
    if entry.action != Action::Launch || entry.meta != meta_of(&req) {
        return Ok(refused("request_conflict", CONFLICT, Some(id), &node_id));
    }
    // Only the caller that registered the request gets here with an empty record; anyone else reads it.
    if entry.result.is_some() || entry.launch.as_ref().is_some_and(|l| l.socket.is_some()) {
        return Ok(query(ctx, host, &entry, &node_id));
    }
    if let Some(why) = refusal {
        return Ok(finish(ctx, id, &node_id, doc("not_started", Some(("launch_refused", why)), None), false));
    }
    let planned = match host.plan(&req.cwd) {
        Ok(p) => p,
        Err(why) => return Ok(finish(ctx, id, &node_id, gone(&format!("the window could not be planned: {why}")), false)),
    };
    if let Err(e) = ms::record_launch_host(ctx.counter_dir, id, &planned.socket, &planned.session) {
        let why = format!("the request record cannot be kept ({e:?}); nothing was started");
        return Ok(refused("record_unavailable", &why, Some(id), &node_id));
    }
    let started = host.start(&planned.argv);
    if started.is_ok() {
        let _ = ms::record_launch_server_started(ctx.counter_dir, id);
    }
    let deadline = Instant::now() + Duration::from_millis(ctx.wait_ms);
    loop {
        match seen(ctx, host, &planned.socket) {
            Seen::Window(w) => return Ok(finish(ctx, id, &node_id, doc("started", None, Some(&w)), false)),
            Seen::Gone => {
                let why = started.err().map_or(ENDED.to_string(), |e| format!("tmux did not start the window: {e}"));
                return Ok(finish(ctx, id, &node_id, gone(&why), false));
            }
            Seen::Waiting if Instant::now() >= deadline => return Ok(stamp(doc("pending", None, None), Some(id), &node_id, false)),
            Seen::Waiting => std::thread::sleep(Duration::from_millis(ctx.poll_ms)),
        }
    }
}

/// `tally session machine result` for either kind of request: a launch record is judged again against
/// its window, a send record is read as `machine_send::result_reply` reads it.
pub fn result_reply(ctx: &Ctx, host: &dyn Host, request_id: &str, node_id: Option<&str>, now_ms: i64) -> Result<String, Error> {
    let local = machine::node_id(ctx.counter_dir)?;
    if node_id.is_none_or(|n| n == local) {
        if let Lookup::Found(e) = ms::lookup_result(ctx.counter_dir, &local, request_id, now_ms)? {
            if e.action == Action::Launch {
                return Ok(query(ctx, host, &e, &local));
            }
        }
    }
    ms::result_reply(ctx.counter_dir, request_id, node_id, now_ms)
}
