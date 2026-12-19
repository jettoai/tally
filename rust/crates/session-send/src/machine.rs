//! `tally session machine list --json`: what another Mac reads off this one before it acts on a window.
//! JSON v1 (`listing::render_json`) names the windows; this adds what v1 lacks: the protocol and CLI
//! build, which Mac this is (`nodeId`), each window's generation (supervisor pid + start) and
//! `bindingId`, and what the CLI and each window's supervisor actually serve.
//!
//! A window keeps its generation across a child or conversation change, and `bindingId` changes with
//! it (`registry::publish`), so a caller can tell "the same window, now bound to something else".

use crate::listing::{self, json_window, JsonWindow, ListRow};
use crate::resolve::Candidate;
use crate::{new_uuid, private_options, registry, Error};
use serde::Serialize;
use std::path::Path;

pub const PROTOCOL: u32 = 1;

/// What this CLI answers to today. A flag is never set ahead of its command.
#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Capabilities {
    pub list: bool,
    pub send: bool,
    pub result: bool,
    pub attach: bool,
    pub launch: bool,
}

pub const CAPABILITIES: Capabilities = Capabilities { list: true, send: true, result: true, attach: true, launch: true };

/// This Mac and this CLI: the facts the roster is stamped with.
#[derive(Clone, Debug)]
pub struct LocalIdentity {
    pub node_id: String,
    /// `CFBundleShortVersionString` and `CFBundleVersion` of the app the CLI ships in; None outside a bundle.
    pub cli_version: Option<String>,
    pub cli_build: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct MachineWindow<'a> {
    #[serde(flatten)]
    v1: JsonWindow<'a>,
    /// With `supervisorPid` (in v1), the window's generation.
    supervisor_start: Option<&'a str>,
    /// Null unless the sidecar agrees with the row on binding and child (`bound`).
    binding_id: Option<String>,
    /// What this window's supervisor serves, read from the same sidecar: `exact_send` (pinned requests),
    /// `interrupt`. Empty whenever `binding_id` is null.
    supports: Vec<&'static str>,
}

#[derive(Serialize)]
struct Cli<'a> {
    version: Option<&'a str>,
    build: Option<&'a str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct MachineRoster<'a> {
    protocol: u32,
    cli: Cli<'a>,
    node_id: &'a str,
    capabilities: Capabilities,
    #[serde(rename = "self")]
    me: Option<&'a str>,
    windows: Vec<MachineWindow<'a>>,
}

/// The sidecar record of the window, only while it still describes the very child and binding the row
/// names. The two files are written at different moments, so a row can pair a new child with the old
/// binding (or the reverse); a window that does not agree with itself declares neither.
fn bound(c: &Candidate, state_dir: &Path) -> Option<registry::Record> {
    let (pid, start, binding) = (c.supervisor_pid?, c.supervisor_start.as_deref()?, c.binding_id.as_deref()?);
    registry::read(state_dir, pid, start).filter(|r| r.binding_id == binding && r.child_pid == c.pid)
}

fn supports(r: &registry::Record) -> Vec<&'static str> {
    [(r.exact, "exact_send"), (r.interrupt, "interrupt")].into_iter().filter_map(|(on, n)| on.then_some(n)).collect()
}

/// The roster as JSON, windows in `tally session list` order.
pub fn render_json(rows: &[ListRow], self_supervisor: Option<u32>, state_dir: &Path, who: &LocalIdentity) -> String {
    // A first prompt is a local, explicit-target act: another Mac's pinned send never takes it, so it is not offered.
    let rows: Vec<ListRow> = rows
        .iter()
        .cloned()
        .map(|mut r| {
            r.send_capabilities.retain(|c| c != listing::FIRST_PROMPT_CAP);
            r
        })
        .collect();
    let shown = listing::view(&rows, self_supervisor, state_dir);
    let windows = shown
        .iter()
        .map(|s| {
            let c = &s.row.candidate;
            let bound = bound(c, state_dir);
            MachineWindow {
                v1: json_window(s, state_dir),
                supervisor_start: c.supervisor_start.as_deref(),
                binding_id: bound.as_ref().map(|r| r.binding_id.clone()),
                supports: bound.as_ref().map(supports).unwrap_or_default(),
            }
        })
        .collect();
    let roster = MachineRoster {
        protocol: PROTOCOL,
        cli: Cli { version: who.cli_version.as_deref(), build: who.cli_build.as_deref() },
        node_id: &who.node_id,
        capabilities: CAPABILITIES,
        me: shown.iter().find(|s| s.is_self).map(|s| s.label.shown.as_str()),
        windows,
    };
    serde_json::to_string(&roster).unwrap_or_else(|_| "{}".into())
}

const NODE_ID_FILE: &str = "node-id";

/// 8-4-4-4-12 hexadecimal groups: the shape of every id this crate makes (`new_uuid`).
pub(crate) fn uuid_shape(id: &str) -> bool {
    let groups: Vec<&str> = id.split('-').collect();
    groups.len() == 5 && [8, 4, 4, 4, 12].iter().zip(&groups).all(|(n, g)| g.len() == *n && g.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn read_node_id(path: &Path) -> Result<Option<String>, Error> {
    match std::fs::read_to_string(path) {
        Ok(text) => {
            let id = text.trim();
            // Never rebuilt when wrong: a new id would orphan every record another Mac keeps for this one.
            if uuid_shape(id) { Ok(Some(id.to_string())) } else { Err(Error::Io(format!("{} does not hold a node id", path.display()))) }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// This Mac user's `nodeId`: read back when `<dir>/node-id` exists, made once otherwise. The id is
/// written whole to an owner-only temp file and hard-linked into place, which fails when the name
/// is taken: of two first readers at once exactly one link wins and both return that value. A file
/// that exists and is not an id is an error, never replaced (a new id would orphan every record
/// another Mac holds for this one).
pub fn node_id(dir: &Path) -> Result<String, Error> {
    let path = dir.join(NODE_ID_FILE);
    if let Some(id) = read_node_id(&path)? {
        return Ok(id);
    }
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(".tmp-{}", new_uuid()));
    let wrote = (|| {
        use std::io::Write;
        let mut f = private_options().create_new(true).write(true).open(&tmp)?;
        f.write_all(format!("{}\n", new_uuid()).as_bytes())?;
        f.sync_all()
    })();
    let linked = wrote.and_then(|()| std::fs::hard_link(&tmp, &path));
    let _ = std::fs::remove_file(&tmp);
    match linked {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    read_node_id(&path)?.ok_or_else(|| Error::Io("the node id file vanished".into()))
}
