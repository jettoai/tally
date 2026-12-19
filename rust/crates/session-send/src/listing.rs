//! `tally session list`: every supervised window, its name, whether it can be sent to and how. The
//! order, the names, the reach column and all three renderings (text, JSON v1, the SessionStart hook
//! block) are decided here; the Swift side only gathers the roster and prints what comes back.
//!
//! Order: the caller's own window first, then the windows launched in the same directory, then the
//! rest by name. Names are `label::labels` over every row (sleeping ones included).
//!
//! `--all` adds the agents no Tally supervisor holds (`External`, from the agent census): after the
//! table, never in it, with no selector, because a send cannot reach them.

use crate::label::{self, Label};
use crate::{lineage, progress, seen, tasks};
use crate::resolve::{resolve, Candidate, Op, ResolveRefusal, Selector, SLEEPING};
use serde::Serialize;
use std::path::Path;

/// One roster row as the list sees it: the resolver's row plus what only the list shows.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ListRow {
    pub candidate: Candidate,
    pub worktree: Option<String>,
    /// `sessions[].sendCapabilities`: `type`, `native_message`.
    pub send_capabilities: Vec<String>,
    /// Why this window cannot be sent to now, in the send path's own words; None when it can or
    /// when nothing explains it (a sleeping window).
    pub refusal: Option<String>,
}

/// The capability of a Codex window with no conversation yet whose composer is open to one first prompt
/// (`monitoring::Monitor::first_prompt_ready`). The machine roster does not carry it.
pub const FIRST_PROMPT_CAP: &str = "type_first_prompt";

/// How a row can be reached.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reach {
    /// The selector a send takes: `--target <name>` or `--session <supervisor pid>`. Only ever one
    /// the send path's own resolver accepts (`reach_of`).
    Selector(String),
    /// Can take a send once it is restarted: the resolver says the window publishes no pinned-send
    /// claim (no sidecar, or one that does not say `exact`).
    Restart,
    /// Cannot be sent to; the refusal is note `n` (1-based) under the table.
    Note(usize),
    Asleep,
    /// Cannot be sent to and nothing published says why.
    Nothing,
}

#[derive(Clone, Debug)]
pub struct Shown<'a> {
    pub row: &'a ListRow,
    pub label: Label,
    pub reach: Reach,
    pub is_self: bool,
}

/// A name as one shell word: bare when it only holds characters no shell reads, else single-quoted.
/// `#` is not among them: bash reads a word that starts with it as a comment, and zsh with extendedglob
/// reads it as a glob operator anywhere in a word.
fn shell_word(name: &str) -> String {
    if name.chars().all(|c| c.is_ascii_alphanumeric() || "._/-".contains(c)) {
        name.to_string()
    } else {
        format!("'{}'", name.replace('\'', "'\\''"))
    }
}

/// The selector for row `i`, printed only when `resolve` (the one the send verbs go through, `Op::Send`)
/// takes that very selector to that very row. There is no second rule here for "can be sent to".
fn reach_of(cands: &[Candidate], i: usize, name: &str, state_dir: &Path) -> Reach {
    let c = &cands[i];
    let (selector, text) = match (&c.address, c.supervisor_pid) {
        (Some(_), _) => (Selector::Label(name), format!("--target {}", shell_word(name))),
        (None, Some(p)) => (Selector::Session(p), format!("--session {p}")),
        (None, None) => return Reach::Nothing,
    };
    match resolve(cands, selector, c.provider.as_deref(), Op::Send, state_dir) {
        Ok(w) if w.row() == i => Reach::Selector(text),
        Err(ResolveRefusal::Unsupported(r)) if r == i => Reach::Restart,
        _ => Reach::Nothing,
    }
}

/// Whether `c` is the window the caller runs directly in: the supervisor the process tree named.
fn is_self_row(c: &Candidate, self_supervisor: Option<u32>) -> bool {
    self_supervisor.is_some() && c.supervisor_pid == self_supervisor
}

/// How the list names one row, for a dry run that must say which window it is about: the same `label`,
/// `address` and `isSelf` `render_json` gives that row (`windows[]`), read off the same roster.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowView {
    pub label: String,
    pub address: Option<String>,
    pub is_self: bool,
}

pub fn window_view(cands: &[Candidate], row: usize, self_supervisor: Option<u32>) -> Option<WindowView> {
    let c = cands.get(row)?;
    Some(WindowView {
        label: label::labels(cands).swap_remove(row).shown,
        address: c.address.clone(),
        is_self: is_self_row(c, self_supervisor),
    })
}

/// The rows in list order, each with its name and reach. `state_dir` is where the sidecars live
/// (`~/.tally/supervisor-state`): the resolver reads them.
pub fn view<'a>(rows: &'a [ListRow], self_supervisor: Option<u32>, state_dir: &Path) -> Vec<Shown<'a>> {
    let cands: Vec<Candidate> = rows.iter().map(|r| r.candidate.clone()).collect();
    let labels = label::labels(&cands);
    let is_self = |r: &ListRow| is_self_row(&r.candidate, self_supervisor);
    let self_dir = rows.iter().find(|r| is_self(r)).and_then(|r| r.candidate.directory.clone());
    let mut order: Vec<usize> = (0..rows.len()).collect();
    order.sort_by_key(|&i| {
        let r = &rows[i];
        let near = self_dir.is_some() && r.candidate.directory == self_dir;
        (!is_self(r), !near, labels[i].shown.clone(), r.candidate.supervisor_pid)
    });
    let mut notes = 0;
    order
        .into_iter()
        .map(|i| {
            let r = &rows[i];
            let reach = if !r.send_capabilities.is_empty() {
                reach_of(&cands, i, &labels[i].shown, state_dir)
            } else if r.refusal.is_some() {
                notes += 1;
                Reach::Note(notes)
            } else if r.candidate.state.as_deref() == Some(SLEEPING) {
                Reach::Asleep
            } else {
                Reach::Nothing
            };
            Shown { row: r, label: labels[i].clone(), reach, is_self: is_self(r) }
        })
        .collect()
}

fn reach_text(s: &Shown) -> String {
    match &s.reach {
        Reach::Selector(sel) => sel.clone(),
        Reach::Restart => "restart it to make it addressable".into(),
        Reach::Note(n) => format!("see note {n}"),
        Reach::Asleep => "asleep: press Enter in it to resume".into(),
        Reach::Nothing => "-".into(),
    }
}

fn send_column(caps: &[String]) -> String {
    if caps.is_empty() {
        return "-".into();
    }
    caps.iter().map(|c| if c == "native_message" { "message" } else { c.as_str() }).collect::<Vec<_>>().join(",")
}

/// A coding agent this machine runs that no Tally supervisor holds (`tally session list --all`).
/// Serialized as-is (camelCase) under `external[]`, after its `name`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct External {
    pub pid: u32,
    pub provider: String,
    /// `interactive`, `headless`, `service` or `desktop_app`.
    pub kind: String,
    /// `tally`, `inside_tally_window` or `external`.
    pub launcher: String,
    /// The address of the window an `inside_tally_window` agent runs in.
    pub parent: Option<String>,
    pub directory: Option<String>,
    pub state: String,
    pub state_source: String,
    /// With `state_source` `screen_manifest`: the screen rule that decided `state` (absent when
    /// none matched) and the manifest version that was read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rule_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rule_version: Option<String>,
    /// ISO 8601 UTC, ends in `Z`.
    pub process_start: String,
    pub terminal: Option<String>,
    pub terminal_host: String,
    pub send_refusal: Option<String>,
}

impl External {
    /// `<checkout>/<provider>`; never `#<address>`, and not part of the supervised rows' naming.
    fn name(&self) -> String {
        let dir = self.directory.as_deref().and_then(label::checkout_name).unwrap_or("?");
        format!("{dir}/{}", self.provider)
    }
}

/// The external rows to show: not launched by Tally, and not a process a supervised row already names
/// (a child whose generation could not be read looks `inside_tally_window`, so the launcher alone is
/// not enough). Interactive first, then by name and pid.
fn externals_shown<'a>(external: &'a [External], rows: &[ListRow]) -> Vec<&'a External> {
    let mut shown: Vec<&External> = external
        .iter()
        .filter(|e| e.launcher != "tally" && !rows.iter().any(|r| r.candidate.pid == Some(e.pid)))
        .collect();
    shown.sort_by_cached_key(|e| (e.kind != "interactive", e.name(), e.pid));
    shown
}

fn external_text(shown: &[&External]) -> String {
    let (interactive, other): (Vec<&&External>, Vec<&&External>) = shown.iter().partition(|e| e.kind == "interactive");
    // A Gemini idle in a herdr pane with an empty box says so on its row (`send_refusal` null).
    let any_sendable = shown.iter().any(|e| e.send_refusal.is_none());
    let mut out = String::from(if any_sendable { "not started by Tally (cannot be sent to, except the rows that say how):\n" } else { "not started by Tally (cannot be sent to):\n" });
    for e in &interactive {
        out += &format!(
            "  {}  pid {}  {} ({})  started {}  {}\n",
            e.name(),
            e.pid,
            e.state,
            e.state_source,
            e.process_start,
            e.terminal_host
        );
        if e.send_refusal.is_none() {
            out += &format!("    send: tally send {} --target {} \"<line>\"\n", e.provider, e.name());
        }
    }
    if !other.is_empty() {
        out += &format!(
            "  and {} more with no terminal (headless, service or desktop app): tally session list --all --json\n",
            other.len()
        );
    }
    if shown.is_empty() {
        out += "  none\n";
    }
    out
}

/// The table `tally session list` prints, with the notes under it; with `external` (`--all`), the
/// agents Tally does not supervise after it.
pub fn render_text(rows: &[ListRow], self_supervisor: Option<u32>, state_dir: &Path, external: Option<&[External]>) -> String {
    let mut out = table_text(rows, self_supervisor, state_dir);
    if let Some(external) = external {
        out += &external_text(&externals_shown(external, rows));
    }
    out
}

fn table_text(rows: &[ListRow], self_supervisor: Option<u32>, state_dir: &Path) -> String {
    let shown = view(rows, self_supervisor, state_dir);
    if shown.is_empty() {
        return "No window is supervised by Tally on this machine.\n".into();
    }
    let cells: Vec<[String; 5]> = shown
        .iter()
        .map(|s| {
            let c = &s.row.candidate;
            [
                s.label.shown.clone(),
                c.address.clone().unwrap_or_else(|| "-".into()),
                c.state.clone().unwrap_or_else(|| "-".into()),
                send_column(&s.row.send_capabilities),
                reach_text(s),
            ]
        })
        .collect();
    let head = ["NAME", "ADDR", "STATE", "SEND", "REACH"];
    let width: Vec<usize> =
        (0..4).map(|k| cells.iter().map(|r| r[k].chars().count()).chain([head[k].len()]).max().unwrap_or(0)).collect();
    let line = |mark: &str, r: [&str; 5]| {
        let mut out = format!("{mark:<5}");
        for k in 0..4 {
            out += &format!("{:<w$}  ", r[k], w = width[k]);
        }
        out + r[4] + "\n"
    };
    let mut out = line("", head);
    for (s, r) in shown.iter().zip(&cells) {
        out += &line(if s.is_self { "you" } else { "" }, r.each_ref().map(String::as_str));
    }
    for s in &shown {
        if let (Reach::Note(n), Some(why)) = (&s.reach, &s.row.refusal) {
            out += &format!("note {n}  {}: {why}\n", s.label.shown);
        }
    }
    out
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct JsonWindow<'a> {
    label: &'a str,
    base: &'a str,
    address: Option<&'a str>,
    provider: Option<&'a str>,
    directory: Option<&'a str>,
    worktree: Option<&'a str>,
    state: Option<&'a str>,
    pid: Option<u32>,
    supervisor_pid: Option<u32>,
    send_via: &'a [String],
    /// The selector a send takes; null when the window cannot be sent to now.
    reach: Option<String>,
    refusal: Option<&'a str>,
    is_self: bool,
    /// `claude_native` or `codex_native` (the provider's own state record), `none` without one.
    state_source: &'static str,
    /// How many turns this window has seen end since Tally began keeping count (the first one is 1,
    /// whatever came before), and the latest; a Codex turn counts when its own rollout says it ended.
    /// null for a window with no ended turn and a ledger that cannot be read back; never 0.
    turns_completed: Option<u32>,
    last_turn: Option<progress::Entry>,
    /// Turn count a person last looked at / a `--wait` last handed over (`seen.rs`); null with `turnsCompleted`.
    seen_turn: Option<u32>,
    consumed_turn: Option<u32>,
    /// A turn ended that was neither looked at nor taken, and the window is idle or asleep.
    done_unseen: bool,
    /// The address of the supervised window this one was started from; null when none or not known.
    parent: Option<String>,
    /// The newest background tasks (at most `tasks::MAX_ROWS`), `[]` when known to be none; null when
    /// the window's judge cannot say. `backgroundTasksTotal` is how many there are in all.
    background_tasks: Option<Vec<tasks::TaskRow>>,
    background_tasks_total: Option<u32>,
}

#[derive(Serialize)]
struct JsonList<'a> {
    version: u32,
    #[serde(rename = "self")]
    me: Option<&'a str>,
    windows: Vec<JsonWindow<'a>>,
    /// Only with `--all`, `[]` when the census found none: the key's absence says it was not taken.
    #[serde(skip_serializing_if = "Option::is_none")]
    external: Option<Vec<JsonExternal<'a>>>,
}

#[derive(Serialize)]
struct JsonExternal<'a> {
    name: String,
    #[serde(flatten)]
    agent: &'a External,
}

/// One window as JSON v1 gives it (`windows[]`); the machine roster (`machine.rs`) embeds the same object.
pub(crate) fn json_window<'a>(s: &'a Shown, state_dir: &Path) -> JsonWindow<'a> {
    let c = &s.row.candidate;
    let ledger = seen::Ledger::read(state_dir, c.provider.as_deref(), c.supervisor_pid, c.supervisor_start.as_deref());
    let (parent, listed) = match (c.provider.as_deref(), c.supervisor_pid, c.supervisor_start.as_deref()) {
        (Some("claude" | "codex"), Some(pid), Some(start)) => (lineage::read_parent(state_dir, pid, start), tasks::read(state_dir, pid, start).flatten()),
        _ => (None, None),
    };
    let background_tasks_total = listed.as_ref().map(|l| l.total);
    let done_unseen = ledger.done_unseen(c.state.as_deref());
    let turns_completed = ledger.progress.as_ref().map(|p| p.turns_completed);
    JsonWindow {
        parent,
        background_tasks: listed.map(|l| l.rows),
        background_tasks_total,
        seen_turn: ledger.seen,
        consumed_turn: ledger.consumed,
        done_unseen,
        state_source: match (c.state.as_deref(), c.provider.as_deref()) {
            (None, _) => "none",
            (_, Some("codex")) => "codex_native",
            _ => "claude_native",
        },
        turns_completed,
        last_turn: ledger.progress.map(|p| p.last_turn),
        label: &s.label.shown,
        base: &s.label.base,
        address: c.address.as_deref(),
        provider: c.provider.as_deref(),
        directory: c.directory.as_deref(),
        worktree: s.row.worktree.as_deref(),
        state: c.state.as_deref(),
        pid: c.pid,
        supervisor_pid: c.supervisor_pid,
        send_via: &s.row.send_capabilities,
        reach: match &s.reach {
            Reach::Selector(sel) => Some(sel.clone()),
            _ => None,
        },
        refusal: s.row.refusal.as_deref(),
        is_self: s.is_self,
    }
}

/// JSON v1. The `external` array only with `external` (`--all`), possibly empty; its absence says
/// the census was not taken.
pub fn render_json(rows: &[ListRow], self_supervisor: Option<u32>, state_dir: &Path, external: Option<&[External]>) -> String {
    let shown = view(rows, self_supervisor, state_dir);
    let windows: Vec<JsonWindow> = shown.iter().map(|s| json_window(s, state_dir)).collect();
    let me = shown.iter().find(|s| s.is_self).map(|s| s.label.shown.as_str());
    let external = external.map(|all| {
        externals_shown(all, rows)
            .into_iter()
            .map(|e| JsonExternal { name: e.name(), agent: e })
            .collect()
    });
    serde_json::to_string(&JsonList { version: 1, me, windows, external }).unwrap_or_else(|_| "{}".into())
}

pub const HOOK_MAX: usize = 20;

/// The block SessionStart injects: who this window is, the naming rule, and at most `HOOK_MAX`
/// other windows with the command that reaches each.
pub fn render_hook(rows: &[ListRow], self_supervisor: Option<u32>, state_dir: &Path) -> String {
    let shown = view(rows, self_supervisor, state_dir);
    let mut out = match shown.iter().find(|s| s.is_self) {
        Some(me) => format!(
            "Tally windows on this machine (you are {}, {}).",
            me.label.shown,
            me.row.candidate.address.as_deref().map_or("no address".into(), |a| format!("address {a}"))
        ),
        None => "This window is not supervised by Tally and cannot be addressed.".into(),
    };
    out += " Names are <checkout>/<provider>;\nsend with `tally message <provider> --target <name>` (a native message, any \
            length) or `tally type <provider> --target <name>` (one line of at most 200 bytes, then Return).\n";
    let others: Vec<&Shown> = shown.iter().filter(|s| !s.is_self).collect();
    for s in others.iter().take(HOOK_MAX) {
        let c = &s.row.candidate;
        let addr = c.address.as_deref().unwrap_or("no address");
        let state = c.state.as_deref().unwrap_or("unknown");
        let how = match &s.reach {
            Reach::Selector(sel) => {
                let provider = c.provider.as_deref().unwrap_or("claude");
                if s.row.send_capabilities.iter().any(|x| x == "native_message") {
                    format!("tally message {provider} {sel}")
                } else {
                    format!("tally type {provider} {sel} (one line, 200 bytes at most; for long text write a file and send its path)")
                }
            }
            Reach::Note(_) => "cannot be sent to now; `tally session list` says why".into(),
            Reach::Restart => "cannot be sent to until it is restarted".into(),
            Reach::Asleep => "asleep; press Enter in it to resume".into(),
            Reach::Nothing => "cannot be sent to now".into(),
        };
        out += &format!("- {} ({addr}) {state}: {how}\n", s.label.shown);
    }
    if others.len() > HOOK_MAX {
        out += &format!("(and {} more: tally session list)\n", others.len() - HOOK_MAX);
    }
    out
}
