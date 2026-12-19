//! `tally session machine send|result --json`: a line another Mac sends to one window of this one, with
//! a durable record so a retry types nothing twice and a dropped connection can ask what became of it.
//!
//! ORDER IS THE GUARANTEE. `send_begin` writes the request's record (exclusive, before anything is
//! queued) and only then hands back the pin; `send_finish` stores the document the exact send produced.
//! A record that was claimed and never finished reads as `written: unknown`: the line may or may not
//! have been typed, and nothing here ever types it a second time.
//!
//! The id is `<issued ms>-<uuid>`. A new id outside `ACCEPT_PAST_MS`/`ACCEPT_FUTURE_MS` of now is
//! refused; since that window is far inside `RETENTION_MS`, a record is never gone while its id could
//! still be accepted, so a swept id cannot be replayed.

use crate::request::Pin;
use crate::result::{ErrorKind, Refusal};
use crate::{machine, private_options, registry, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

pub const RETENTION_MS: i64 = 24 * 3600 * 1000;
pub const ACCEPT_PAST_MS: i64 = 3600 * 1000;
pub const ACCEPT_FUTURE_MS: i64 = 5 * 60 * 1000;
/// How long the pin of a sent line stays good: the exact send is `--no-queue`, so a line not typed by
/// then is withdrawn, never left to type after the caller has been told it failed.
pub const SEND_LIFE_MS: i64 = 15_000;
pub const PAYLOAD_MAX: usize = 8 * 1024;
const DIR: &str = "machine-requests";

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct Target {
    pub address: String,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub binding_id: String,
}

/// What a request is, apart from its id: two requests with one id are the same request only if this matches.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Meta {
    pub target: Target,
    pub content_sha256: String,
}

/// What a request asks of this Mac. A record written before launches existed has no such field: a send.
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
#[serde(rename_all = "lowercase")]
pub enum Action {
    #[default]
    Send,
    Launch,
}

/// What a launch record keeps beside the digest in `meta`: the window's own tmux server, written before
/// that server is started, so a request that lost its connection can find the window by it.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct LaunchInfo {
    pub provider: String,
    pub cwd: String,
    pub socket: Option<String>,
    pub session: Option<String>,
    /// True once the start of that server returned Ok: before this, a server that is not answering may
    /// simply not be up yet. A record from before this field existed reads false, so it is never judged
    /// `not_started` from a server that is not answering.
    #[serde(default)]
    pub server_started: bool,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub version: u32,
    pub request_id: String,
    pub node_id: String,
    pub created_ms: i64,
    #[serde(default)]
    pub action: Action,
    pub meta: Meta,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launch: Option<LaunchInfo>,
    /// The result document, once the send ended. None while in flight, or after a crash.
    pub result: Option<String>,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Begin {
    Claimed,
    /// The same request was registered before.
    Existing(Entry),
    /// The id is taken by a request that differs in target or content.
    Conflict,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Reject {
    BadId,
    OutsideWindow,
    /// The record could not be written or read: nothing is sent without one.
    Store(String),
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Lookup {
    Found(Entry),
    Missing,
    /// The record belongs to another node id.
    OtherNode,
}

/// The issue time an id carries, or None when it is not `<13 digits>-<uuid>`. The shape also keeps an id
/// safe to use as a file name.
pub fn parse_id(id: &str) -> Option<i64> {
    let (ms, rest) = id.split_once('-')?;
    (ms.len() == 13 && ms.bytes().all(|b| b.is_ascii_digit()) && machine::uuid_shape(rest)).then(|| ms.parse().ok()).flatten()
}

fn path_of(counter_dir: &Path, id: &str) -> PathBuf {
    counter_dir.join(DIR).join(format!("{id}.json"))
}

fn read_entry(path: &Path) -> Result<Option<Entry>, Error> {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map(Some).map_err(|e| Error::Io(format!("{}: {e}", path.display()))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn compare(entry: Entry, action: Action, meta: &Meta) -> Begin {
    if entry.action == action && &entry.meta == meta { Begin::Existing(entry) } else { Begin::Conflict }
}

fn sweep(dir: &Path, now_ms: i64) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let path = e.path();
        if path.extension().is_some_and(|x| x == "json") && read_entry(&path).ok().flatten().is_some_and(|r| now_ms - r.created_ms > RETENTION_MS) {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// Register request `id` before anything is queued. Of any number of callers registering one id at
/// once, exactly one gets `Claimed`: the record is written whole to a temp file and hard-linked to its
/// name, which fails for every later link.
pub fn begin_request(counter_dir: &Path, node_id: &str, id: &str, meta: &Meta, now_ms: i64) -> Result<Begin, Reject> {
    begin_action(counter_dir, node_id, id, Action::Send, meta, None, now_ms)
}

/// `begin_request` for any action: send and launch share one id space, so an id used for one is a
/// conflict for the other.
pub fn begin_action(counter_dir: &Path, node_id: &str, id: &str, action: Action, meta: &Meta, launch: Option<LaunchInfo>, now_ms: i64) -> Result<Begin, Reject> {
    let issued = parse_id(id).ok_or(Reject::BadId)?;
    let store = |e: &dyn std::fmt::Display| Reject::Store(e.to_string());
    let path = path_of(counter_dir, id);
    match read_entry(&path) {
        Ok(Some(entry)) if now_ms - entry.created_ms <= RETENTION_MS => return Ok(compare(entry, action, meta)),
        Ok(_) => {}
        Err(e) => return Err(store(&format!("{e:?}"))),
    }
    if now_ms - issued > ACCEPT_PAST_MS || issued - now_ms > ACCEPT_FUTURE_MS {
        return Err(Reject::OutsideWindow);
    }
    let dir = counter_dir.join(DIR);
    std::fs::create_dir_all(&dir).map_err(|e| store(&e))?;
    sweep(&dir, now_ms);
    let entry = Entry { version: 1, request_id: id.into(), node_id: node_id.into(), created_ms: now_ms, action, meta: meta.clone(), launch, result: None };
    let tmp = dir.join(format!(".tmp-{}", crate::new_uuid()));
    let wrote = (|| {
        use std::io::Write;
        let mut f = private_options().create_new(true).write(true).open(&tmp)?;
        f.write_all(&serde_json::to_vec(&entry).map_err(std::io::Error::other)?)?;
        f.sync_all()
    })();
    let linked = wrote.and_then(|()| std::fs::hard_link(&tmp, &path));
    let _ = std::fs::remove_file(&tmp);
    match linked {
        Ok(()) => Ok(Begin::Claimed),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => match read_entry(&path) {
            Ok(Some(entry)) => Ok(compare(entry, action, meta)),
            _ => Err(store(&"the record of this request cannot be read")),
        },
        Err(e) => Err(store(&e)),
    }
}

/// Rewrite the record of `id` through `change`, holding an exclusive lock on the request directory, so
/// two writers (a launch finishing, a lookup judging it) never overwrite each other's change. Callers
/// on other machines never share this directory; the lock is advisory between processes of this one.
fn update(counter_dir: &Path, id: &str, change: impl FnOnce(&mut Entry)) -> Result<(), Error> {
    let path = path_of(counter_dir, id);
    let lock = std::fs::File::open(counter_dir.join(DIR))?;
    lock.lock()?;
    let mut entry = read_entry(&path)?.ok_or_else(|| Error::Io("the record of this request is gone".into()))?;
    change(&mut entry);
    write_private_atomic(&path, &serde_json::to_vec(&entry).map_err(|e| Error::Io(e.to_string()))?, true)
}

/// Store the document a claimed request ended with.
pub fn record_result(counter_dir: &Path, id: &str, document: &str) -> Result<(), Error> {
    update(counter_dir, id, |e| e.result = Some(document.into()))
}

/// `record_result` for a launch: a document already stored is kept and returned, never replaced.
pub fn record_result_once(counter_dir: &Path, id: &str, document: &str) -> Result<Option<String>, Error> {
    let mut kept = None;
    update(counter_dir, id, |e| match &e.result {
        Some(r) => kept = Some(r.clone()),
        None => e.result = Some(document.into()),
    })?;
    Ok(kept)
}

/// Write down the tmux server a launch is about to start, before it is started.
pub fn record_launch_host(counter_dir: &Path, id: &str, socket: &str, session: &str) -> Result<(), Error> {
    update(counter_dir, id, |e| {
        if let Some(l) = e.launch.as_mut() {
            l.socket = Some(socket.into());
            l.session = Some(session.into());
        }
    })
}

/// Write down that the server's start returned Ok.
pub fn record_launch_server_started(counter_dir: &Path, id: &str) -> Result<(), Error> {
    update(counter_dir, id, |e| {
        if let Some(l) = e.launch.as_mut() {
            l.server_started = true;
        }
    })
}

/// The record of `id` as `node_id` holds it, while it is within `RETENTION_MS`.
pub fn lookup_result(counter_dir: &Path, node_id: &str, id: &str, now_ms: i64) -> Result<Lookup, Error> {
    if parse_id(id).is_none() {
        return Ok(Lookup::Missing);
    }
    Ok(match read_entry(&path_of(counter_dir, id))? {
        Some(e) if now_ms - e.created_ms > RETENTION_MS => Lookup::Missing,
        Some(e) if e.node_id != node_id => Lookup::OtherNode,
        Some(e) => Lookup::Found(e),
        None => Lookup::Missing,
    })
}

/// The window a request was addressed to, as the caller read it off `machine list`.
pub fn pin_for_send(state_dir: &Path, expected: &Target, request_id: &str, now_ms: i64) -> Result<Pin, Refusal> {
    let moved = |what| Refusal::new(ErrorKind::StaleTarget, 4, crate::request::Stale::Moved(what).message());
    let r = registry::read(state_dir, expected.supervisor_pid, &expected.supervisor_start)
        .ok_or_else(|| Refusal::new(ErrorKind::StaleTarget, 4, crate::request::Stale::WindowGone.message()))?;
    if r.address != expected.address {
        return Err(moved("address"));
    }
    if r.binding_id != expected.binding_id {
        return Err(moved("binding"));
    }
    if !r.exact {
        return Err(Refusal::new(ErrorKind::UnsupportedTransport, 7, "this window's supervisor cannot check a pinned line, so nothing was sent"));
    }
    let mut pin = Pin::of(&r, now_ms, SEND_LIFE_MS);
    pin.request_id = request_id.into();
    Ok(pin)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendRequest {
    node_id: String,
    request_id: String,
    line: String,
    #[serde(flatten)]
    target: Target,
}

pub struct Ctx<'a> {
    pub counter_dir: &'a Path,
    pub state_dir: &'a Path,
    pub max_line_bytes: usize,
}

pub enum Step {
    /// The final document: the send ended here (refused, or already known).
    Reply(String),
    /// Type `line` through the exact send with `pin`, then call `send_finish` with its document.
    Deliver { pin: Pin, line: String },
}

fn document(kind: &str, message: &str, written: &str, state: &str) -> Value {
    let receipt = if written == "nothing" { "none" } else { "unconfirmed" };
    json!({
        "schemaVersion": 1,
        "transport": {"kind": "type", "state": state, "written": written},
        "receipt": {"state": receipt, "evidence": null},
        "error": {"kind": kind, "message": message, "candidates": []},
    })
}

fn refused(kind: &str, message: &str) -> Value {
    document(kind, message, "nothing", "not_sent")
}

/// Stamp a document, a send's or a launch's, with the request it answers.
pub(crate) fn stamp(mut doc: Value, id: Option<&str>, node_id: &str, duplicate: bool) -> String {
    if let Some(o) = doc.as_object_mut() {
        o.insert("requestId".into(), id.map_or(Value::Null, Value::from));
        o.insert("nodeId".into(), node_id.into());
        o.insert("duplicate".into(), duplicate.into());
    }
    doc.to_string()
}

/// `stamp` for a send, with what the caller reads first: `written` at the top.
fn finalize(mut doc: Value, id: Option<&str>, node_id: &str, duplicate: bool) -> String {
    let written = doc.pointer("/transport/written").and_then(Value::as_str).unwrap_or("unknown").to_string();
    if let Some(o) = doc.as_object_mut() {
        o.insert("written".into(), written.into());
    }
    stamp(doc, id, node_id, duplicate)
}

/// `document` as the reply when its record could not be rewritten: the answer stands, and says so.
pub(crate) fn unrecorded(document: &str, e: &Error) -> String {
    let mut v: Value = serde_json::from_str(document).unwrap_or(Value::Null);
    v["recorded"] = false.into();
    v["recordError"] = format!("{e:?}").into();
    v.to_string()
}

/// The stdin JSON of a request; `action` is only what a refusal calls it.
pub(crate) fn parse_request<T: serde::de::DeserializeOwned>(payload: &str, action: &str) -> Result<T, String> {
    if payload.len() > PAYLOAD_MAX {
        return Err(format!("the request is over {PAYLOAD_MAX} bytes"));
    }
    serde_json::from_str(payload).map_err(|e| format!("the request is not a {action} request: {e}"))
}

/// The digest a record keeps of the line: SHA-256, lowercase hex.
pub fn content_digest(line: &str) -> String {
    Sha256::digest(line.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

/// What an earlier registration of the same request says now.
fn existing(entry: &Entry, node_id: &str) -> String {
    let doc = entry.result.as_deref().and_then(|r| serde_json::from_str(r).ok()).unwrap_or_else(|| {
        document("outcome_unknown", "this request was registered and no result was stored; it may or may not have been typed", "unknown", "unconfirmed")
    });
    finalize(doc, Some(&entry.request_id), node_id, true)
}

/// Phase one of a send: everything up to, and including, registering the request.
pub fn send_begin(ctx: &Ctx, payload: &str, now_ms: i64) -> Result<Step, Error> {
    let node_id = machine::node_id(ctx.counter_dir)?;
    let reply = |doc: Value, id: Option<&str>| -> Result<Step, Error> { Ok(Step::Reply(finalize(doc, id, &node_id, false))) };
    let req: SendRequest = match parse_request(payload, "send") {
        Ok(r) => r,
        Err(why) => return reply(refused("bad_request", &why), None),
    };
    let id = Some(req.request_id.as_str());
    if req.node_id != node_id {
        return reply(refused("node_mismatch", "this request is for another Mac; nothing was sent"), id);
    }
    if req.line.is_empty() || req.line.chars().any(char::is_control) {
        return reply(refused("bad_request", "the line must be one nonempty line without control characters"), id);
    }
    if let Some(why) = crate::preflight::length_problem(&req.line, ctx.max_line_bytes) {
        return reply(refused("bad_request", &why), id);
    }
    let meta = Meta { target: req.target.clone(), content_sha256: content_digest(&req.line) };
    match begin_request(ctx.counter_dir, &node_id, &req.request_id, &meta, now_ms) {
        Err(Reject::BadId) => reply(refused("bad_request", "the request id is not <issued ms>-<uuid>"), id),
        Err(Reject::OutsideWindow) => reply(refused("request_expired", "the request id was issued too long ago, or in the future; nothing was sent"), id),
        Err(Reject::Store(why)) => reply(refused("record_unavailable", &format!("the request record cannot be kept ({why}); nothing was sent")), id),
        Ok(Begin::Conflict) => reply(refused("request_conflict", "this id was used for a different target or line; nothing was sent"), id),
        Ok(Begin::Existing(entry)) => Ok(Step::Reply(existing(&entry, &node_id))),
        Ok(Begin::Claimed) => match pin_for_send(ctx.state_dir, &req.target, &req.request_id, now_ms) {
            Ok(pin) => Ok(Step::Deliver { pin, line: req.line }),
            Err(r) => {
                let doc = finalize(refused(r.kind.as_str(), &r.message), id, &node_id, false);
                let _ = record_result(ctx.counter_dir, &req.request_id, &doc);
                Ok(Step::Reply(doc))
            }
        },
    }
}

/// Phase two: keep the document the exact send printed (empty or unreadable means its outcome is
/// unknown) under the request, and return it. A record that cannot be rewritten is said in the reply.
pub fn send_finish(ctx: &Ctx, payload: &str, delivered: &str) -> Result<String, Error> {
    let node_id = machine::node_id(ctx.counter_dir)?;
    let req: SendRequest = parse_request(payload, "send").map_err(Error::Io)?;
    let doc = serde_json::from_str::<Value>(delivered)
        .ok()
        .filter(|d| d.pointer("/transport/written").is_some())
        .unwrap_or_else(|| document("outcome_unknown", "the send ended without a result document", "unknown", "unconfirmed"));
    let text = finalize(doc, Some(&req.request_id), &node_id, false);
    Ok(match record_result(ctx.counter_dir, &req.request_id, &text) {
        Ok(()) => text,
        Err(e) => unrecorded(&text, &e),
    })
}

/// `tally session machine result --request <id>`: what the record says. A request with no record is
/// `not_found` with `written: unknown`, never `nothing`: a record that is missing proves nothing was sent
/// only to a reader who knows the request never arrived.
pub fn result_reply(counter_dir: &Path, request_id: &str, node_id: Option<&str>, now_ms: i64) -> Result<String, Error> {
    let local = machine::node_id(counter_dir)?;
    let id = Some(request_id);
    let say = |kind: &str, message: &str| finalize(document(kind, message, "unknown", "unconfirmed"), id, &local, false);
    if node_id.is_some_and(|n| n != local) {
        return Ok(say("node_mismatch", "this request was made for another Mac"));
    }
    Ok(match lookup_result(counter_dir, &local, request_id, now_ms)? {
        Lookup::Found(entry) => existing(&entry, &local),
        Lookup::OtherNode => say("node_mismatch", "this request belongs to another node id"),
        Lookup::Missing => say("not_found", "no record of this request (never received, or kept longer than 24 hours ago)"),
    })
}
